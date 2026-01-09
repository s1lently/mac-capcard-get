// fastcap.m - Low-latency macOS capture card interface for Python
// Uses AVFoundation for direct hardware access

#define PY_SSIZE_T_CLEAN
#import <Python.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#define NPY_NO_DEPRECATED_API NPY_1_7_API_VERSION
#import <numpy/arrayobject.h>

// ============================================================================
// FastCapture - Objective-C capture wrapper
// ============================================================================

@interface FastCapture : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>

@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureVideoDataOutput *videoOutput;
@property (nonatomic, strong) dispatch_queue_t captureQueue;

// Frame buffer (double-buffered for thread safety)
@property (nonatomic, assign) uint8_t *frameBuffer;
@property (nonatomic, assign) uint8_t *readBuffer;
@property (nonatomic, assign) size_t bufferSize;
@property (nonatomic, assign) size_t width;
@property (nonatomic, assign) size_t height;
@property (nonatomic, assign) BOOL hasNewFrame;
@property (nonatomic, strong) NSLock *frameLock;
@property (nonatomic, strong) NSCondition *frameCondition;

// Debug counters
@property (nonatomic, assign) uint64_t callbackCount;
@property (nonatomic, assign) uint64_t dropCount;
@property (nonatomic, assign) CFAbsoluteTime startTime;
@property (nonatomic, assign) size_t actualWidth;
@property (nonatomic, assign) size_t actualHeight;
@property (nonatomic, assign) int targetFps;

- (instancetype)initWithDeviceUID:(NSString *)deviceUID
                            width:(int)width
                           height:(int)height
                              fps:(int)fps
                            error:(NSError **)error;
- (void)start;
- (void)stop;
- (BOOL)copyFrameToBuffer:(uint8_t *)buffer blocking:(BOOL)blocking;
- (NSDictionary *)getStats;

@end

@implementation FastCapture

- (instancetype)initWithDeviceUID:(NSString *)deviceUID
                            width:(int)width
                           height:(int)height
                              fps:(int)fps
                            error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    _frameLock = [[NSLock alloc] init];
    _frameCondition = [[NSCondition alloc] init];
    _hasNewFrame = NO;

    // Create capture session
    _session = [[AVCaptureSession alloc] init];
    [_session beginConfiguration];

    // Find device
    AVCaptureDevice *device = nil;
    if (deviceUID && deviceUID.length > 0) {
        device = [AVCaptureDevice deviceWithUniqueID:deviceUID];
    }

    // If no device specified or not found, try to find first external capture device
    if (!device) {
        NSArray *devices = [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo];
        for (AVCaptureDevice *d in devices) {
            // Prefer external devices (capture cards)
            if (d.position == AVCaptureDevicePositionUnspecified) {
                device = d;
                break;
            }
        }
        // Fallback to any video device
        if (!device && devices.count > 0) {
            device = devices[0];
        }
    }

    if (!device) {
        if (error) {
            *error = [NSError errorWithDomain:@"FastCapture"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"No capture device found"}];
        }
        return nil;
    }

    NSLog(@"FastCapture: Using device: %@ (UID: %@)", device.localizedName, device.uniqueID);

    // Configure device for requested frame rate
    NSError *configError = nil;
    if ([device lockForConfiguration:&configError]) {
        // Find best format and frame rate range matching requested resolution and fps
        AVCaptureDeviceFormat *bestFormat = nil;
        AVFrameRateRange *bestRange = nil;
        Float64 bestFrameRateDiff = INFINITY;

        for (AVCaptureDeviceFormat *format in device.formats) {
            CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);

            // Check if format matches requested resolution exactly
            if (dims.width == width && dims.height == height) {
                for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
                    // Find range that supports our fps (or closest higher)
                    if (range.maxFrameRate >= fps) {
                        Float64 diff = range.maxFrameRate - fps;
                        if (diff < bestFrameRateDiff) {
                            bestFormat = format;
                            bestRange = range;
                            bestFrameRateDiff = diff;
                        }
                    }
                }
            }
        }

        // Fallback: find any format >= requested resolution
        if (!bestFormat) {
            for (AVCaptureDeviceFormat *format in device.formats) {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                if (dims.width >= width && dims.height >= height) {
                    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
                        if (range.maxFrameRate >= fps) {
                            Float64 diff = range.maxFrameRate - fps;
                            if (diff < bestFrameRateDiff) {
                                bestFormat = format;
                                bestRange = range;
                                bestFrameRateDiff = diff;
                            }
                        }
                    }
                }
            }
        }

        if (bestFormat && bestRange) {
            device.activeFormat = bestFormat;
            device.activeVideoMinFrameDuration = bestRange.minFrameDuration;
            device.activeVideoMaxFrameDuration = bestRange.minFrameDuration;
        }

        [device unlockForConfiguration];
    } else {
        NSLog(@"FastCapture: Warning - could not lock device for configuration: %@", configError);
    }

    // Create input
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:error];
    if (!input) {
        return nil;
    }

    if ([_session canAddInput:input]) {
        [_session addInput:input];
    } else {
        if (error) {
            *error = [NSError errorWithDomain:@"FastCapture"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"Cannot add input to session"}];
        }
        return nil;
    }

    // Create output
    _videoOutput = [[AVCaptureVideoDataOutput alloc] init];
    _videoOutput.alwaysDiscardsLateVideoFrames = YES;

    // Use native UYVY format for maximum frame rate
    // We convert to BGR in the callback
    _videoOutput.videoSettings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_422YpCbCr8)  // '2vuy'
    };

    // High priority queue for capture callback
    _captureQueue = dispatch_queue_create("com.fastcap.capture", DISPATCH_QUEUE_SERIAL);
    dispatch_set_target_queue(_captureQueue, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));

    [_videoOutput setSampleBufferDelegate:self queue:_captureQueue];

    if ([_session canAddOutput:_videoOutput]) {
        [_session addOutput:_videoOutput];
    } else {
        if (error) {
            *error = [NSError errorWithDomain:@"FastCapture"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"Cannot add output to session"}];
        }
        return nil;
    }

    // Allocate frame buffers (BGR, 3 bytes per pixel)
    _width = width;
    _height = height;
    _bufferSize = width * height * 3;
    _frameBuffer = (uint8_t *)malloc(_bufferSize);
    _readBuffer = (uint8_t *)malloc(_bufferSize);

    if (!_frameBuffer || !_readBuffer) {
        if (error) {
            *error = [NSError errorWithDomain:@"FastCapture"
                                         code:4
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to allocate frame buffer"}];
        }
        return nil;
    }

    memset(_frameBuffer, 0, _bufferSize);
    memset(_readBuffer, 0, _bufferSize);

    _targetFps = fps;

    [_session commitConfiguration];

    return self;
}

- (void)dealloc {
    [self stop];
    if (_frameBuffer) {
        free(_frameBuffer);
        _frameBuffer = NULL;
    }
    if (_readBuffer) {
        free(_readBuffer);
        _readBuffer = NULL;
    }
}

- (void)startWithFps:(int)fps {
    if (!_session.isRunning) {
        _callbackCount = 0;
        _dropCount = 0;
        _startTime = CFAbsoluteTimeGetCurrent();
        [_session startRunning];

        // Configure format and frame rate AFTER session starts (critical!)
        AVCaptureDeviceInput *input = (AVCaptureDeviceInput *)_session.inputs.firstObject;
        if (input) {
            AVCaptureDevice *device = input.device;

            NSError *error = nil;
            if ([device lockForConfiguration:&error]) {
                // Find the best format that supports our target fps
                AVCaptureDeviceFormat *bestFormat = nil;
                AVFrameRateRange *bestRange = nil;

                for (AVCaptureDeviceFormat *format in device.formats) {
                    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                    if (dims.width == _width && dims.height == _height) {
                        for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
                            if (range.maxFrameRate >= fps) {
                                if (!bestRange || range.maxFrameRate < bestRange.maxFrameRate) {
                                    bestFormat = format;
                                    bestRange = range;
                                }
                            }
                        }
                    }
                }

                if (bestFormat && bestRange) {
                    device.activeFormat = bestFormat;
                    device.activeVideoMinFrameDuration = bestRange.minFrameDuration;
                    device.activeVideoMaxFrameDuration = bestRange.minFrameDuration;
                }
                [device unlockForConfiguration];
            }
        }
    }
}

- (void)start {
    [self startWithFps:_targetFps];
}

- (void)stop {
    if (_session.isRunning) {
        [_session stopRunning];
        NSLog(@"FastCapture: Session stopped");
    }
    // Wake up any blocked readers
    [_frameCondition lock];
    [_frameCondition broadcast];
    [_frameCondition unlock];
}

// AVCaptureVideoDataOutputSampleBufferDelegate
- (void)captureOutput:(AVCaptureOutput *)output
        didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
        fromConnection:(AVCaptureConnection *)connection {

    _callbackCount++;

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    uint8_t *baseAddress = (uint8_t *)CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t srcWidth = CVPixelBufferGetWidth(pixelBuffer);
    size_t srcHeight = CVPixelBufferGetHeight(pixelBuffer);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);

    // Get pixel format
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);

    // Track actual dimensions
    if (_callbackCount == 1) {
        _actualWidth = srcWidth;
        _actualHeight = srcHeight;
    }

    size_t copyWidth = (srcWidth < _width) ? srcWidth : _width;
    size_t copyHeight = (srcHeight < _height) ? srcHeight : _height;

    [_frameLock lock];

    if (pixelFormat == kCVPixelFormatType_422YpCbCr8) {
        // UYVY (2vuy) to BGR conversion
        // UYVY format: U0 Y0 V0 Y1 (4 bytes for 2 pixels)
        uint8_t *dst = _frameBuffer;
        for (size_t y = 0; y < copyHeight; y++) {
            uint8_t *src = baseAddress + y * bytesPerRow;
            uint8_t *dstRow = dst + y * _width * 3;

            for (size_t x = 0; x < copyWidth; x += 2) {
                int u  = src[0] - 128;
                int y0 = src[1];
                int v  = src[2] - 128;
                int y1 = src[3];

                // YUV to RGB conversion (BT.601)
                // R = Y + 1.402 * V
                // G = Y - 0.344 * U - 0.714 * V
                // B = Y + 1.772 * U

                // Pixel 0
                int r0 = y0 + ((v * 359) >> 8);
                int g0 = y0 - ((u * 88 + v * 183) >> 8);
                int b0 = y0 + ((u * 454) >> 8);

                // Pixel 1
                int r1 = y1 + ((v * 359) >> 8);
                int g1 = y1 - ((u * 88 + v * 183) >> 8);
                int b1 = y1 + ((u * 454) >> 8);

                // Clamp and store as BGR
                dstRow[0] = (b0 < 0) ? 0 : (b0 > 255) ? 255 : b0;
                dstRow[1] = (g0 < 0) ? 0 : (g0 > 255) ? 255 : g0;
                dstRow[2] = (r0 < 0) ? 0 : (r0 > 255) ? 255 : r0;
                dstRow[3] = (b1 < 0) ? 0 : (b1 > 255) ? 255 : b1;
                dstRow[4] = (g1 < 0) ? 0 : (g1 > 255) ? 255 : g1;
                dstRow[5] = (r1 < 0) ? 0 : (r1 > 255) ? 255 : r1;

                src += 4;
                dstRow += 6;
            }
        }
    } else {
        // Assume BGRA format
        uint8_t *dst = _frameBuffer;
        for (size_t y = 0; y < copyHeight; y++) {
            uint8_t *src = baseAddress + y * bytesPerRow;
            uint8_t *dstRow = dst + y * _width * 3;
            for (size_t x = 0; x < copyWidth; x++) {
                dstRow[0] = src[0];   // B
                dstRow[1] = src[1];   // G
                dstRow[2] = src[2];   // R
                src += 4;
                dstRow += 3;
            }
        }
    }

    _hasNewFrame = YES;
    [_frameLock unlock];

    // Signal waiting readers
    [_frameCondition lock];
    [_frameCondition signal];
    [_frameCondition unlock];

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
}

- (void)captureOutput:(AVCaptureOutput *)output
        didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
        fromConnection:(AVCaptureConnection *)connection {
    _dropCount++;
}

- (NSDictionary *)getStats {
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - _startTime;
    double callbackFps = elapsed > 0 ? _callbackCount / elapsed : 0;
    return @{
        @"callback_count": @(_callbackCount),
        @"drop_count": @(_dropCount),
        @"elapsed": @(elapsed),
        @"callback_fps": @(callbackFps)
    };
}

- (BOOL)copyFrameToBuffer:(uint8_t *)buffer blocking:(BOOL)blocking {
    if (blocking) {
        [_frameCondition lock];
        while (!_hasNewFrame && _session.isRunning) {
            [_frameCondition wait];
        }
        [_frameCondition unlock];
    }

    [_frameLock lock];
    BOOL hasFrame = _hasNewFrame;
    if (hasFrame) {
        memcpy(buffer, _frameBuffer, _bufferSize);
        _hasNewFrame = NO;
    }
    [_frameLock unlock];

    return hasFrame;
}

@end

// ============================================================================
// Python C Extension
// ============================================================================

// Capture object type
typedef struct {
    PyObject_HEAD
    FastCapture *capture;
    npy_intp dims[3];
} CaptureObject;

static void Capture_dealloc(CaptureObject *self) {
    if (self->capture) {
        [self->capture stop];
        self->capture = nil;
    }
    Py_TYPE(self)->tp_free((PyObject *)self);
}

static PyObject *Capture_new(PyTypeObject *type, PyObject *args, PyObject *kwds) {
    CaptureObject *self = (CaptureObject *)type->tp_alloc(type, 0);
    if (self) {
        self->capture = nil;
    }
    return (PyObject *)self;
}

static int Capture_init(CaptureObject *self, PyObject *args, PyObject *kwds) {
    static char *kwlist[] = {"device_uid", "width", "height", "fps", NULL};

    const char *device_uid = NULL;
    int width = 1920;
    int height = 1080;
    int fps = 120;

    if (!PyArg_ParseTupleAndKeywords(args, kwds, "|siii", kwlist,
                                     &device_uid, &width, &height, &fps)) {
        return -1;
    }

    @autoreleasepool {
        NSString *uid = device_uid ? [NSString stringWithUTF8String:device_uid] : nil;
        NSError *error = nil;

        self->capture = [[FastCapture alloc] initWithDeviceUID:uid
                                                         width:width
                                                        height:height
                                                           fps:fps
                                                         error:&error];

        if (!self->capture) {
            PyErr_SetString(PyExc_RuntimeError,
                           error ? [[error localizedDescription] UTF8String] : "Failed to create capture");
            return -1;
        }

        self->dims[0] = height;
        self->dims[1] = width;
        self->dims[2] = 3;

        [self->capture start];
    }

    return 0;
}

static PyObject *Capture_read(CaptureObject *self, PyObject *args) {
    if (!self->capture) {
        PyErr_SetString(PyExc_RuntimeError, "Capture not initialized");
        return NULL;
    }

    @autoreleasepool {
        // Create numpy array
        PyObject *array = PyArray_SimpleNew(3, self->dims, NPY_UINT8);
        if (!array) {
            return NULL;
        }

        uint8_t *data = (uint8_t *)PyArray_DATA((PyArrayObject *)array);

        // Allow other threads while waiting for frame
        Py_BEGIN_ALLOW_THREADS
        [self->capture copyFrameToBuffer:data blocking:YES];
        Py_END_ALLOW_THREADS

        return array;
    }
}

static PyObject *Capture_read_nowait(CaptureObject *self, PyObject *args) {
    if (!self->capture) {
        PyErr_SetString(PyExc_RuntimeError, "Capture not initialized");
        return NULL;
    }

    @autoreleasepool {
        // Create numpy array
        PyObject *array = PyArray_SimpleNew(3, self->dims, NPY_UINT8);
        if (!array) {
            return NULL;
        }

        uint8_t *data = (uint8_t *)PyArray_DATA((PyArrayObject *)array);

        BOOL hasFrame = [self->capture copyFrameToBuffer:data blocking:NO];

        if (!hasFrame) {
            Py_DECREF(array);
            Py_RETURN_NONE;
        }

        return array;
    }
}

static PyObject *Capture_release(CaptureObject *self, PyObject *args) {
    if (self->capture) {
        [self->capture stop];
        self->capture = nil;
    }
    Py_RETURN_NONE;
}

static PyObject *Capture_stats(CaptureObject *self, PyObject *args) {
    if (!self->capture) {
        PyErr_SetString(PyExc_RuntimeError, "Capture not initialized");
        return NULL;
    }

    @autoreleasepool {
        NSDictionary *stats = [self->capture getStats];
        PyObject *dict = PyDict_New();
        PyDict_SetItemString(dict, "callback_count", PyLong_FromLongLong([[stats objectForKey:@"callback_count"] longLongValue]));
        PyDict_SetItemString(dict, "drop_count", PyLong_FromLongLong([[stats objectForKey:@"drop_count"] longLongValue]));
        PyDict_SetItemString(dict, "elapsed", PyFloat_FromDouble([[stats objectForKey:@"elapsed"] doubleValue]));
        PyDict_SetItemString(dict, "callback_fps", PyFloat_FromDouble([[stats objectForKey:@"callback_fps"] doubleValue]));
        return dict;
    }
}

static PyMethodDef Capture_methods[] = {
    {"read", (PyCFunction)Capture_read, METH_NOARGS,
     "Read a frame (blocking). Returns numpy array (H, W, 3) in BGR format."},
    {"read_nowait", (PyCFunction)Capture_read_nowait, METH_NOARGS,
     "Read a frame (non-blocking). Returns numpy array or None if no new frame."},
    {"release", (PyCFunction)Capture_release, METH_NOARGS,
     "Release the capture device."},
    {"stats", (PyCFunction)Capture_stats, METH_NOARGS,
     "Get capture statistics (callback_count, drop_count, callback_fps)."},
    {NULL}
};

static PyTypeObject CaptureType = {
    PyVarObject_HEAD_INIT(NULL, 0)
    .tp_name = "fastcap.Capture",
    .tp_doc = "Low-latency video capture from macOS capture devices",
    .tp_basicsize = sizeof(CaptureObject),
    .tp_itemsize = 0,
    .tp_flags = Py_TPFLAGS_DEFAULT | Py_TPFLAGS_BASETYPE,
    .tp_new = Capture_new,
    .tp_init = (initproc)Capture_init,
    .tp_dealloc = (destructor)Capture_dealloc,
    .tp_methods = Capture_methods,
};

// Module-level function: list_devices
static PyObject *fastcap_list_devices(PyObject *self, PyObject *args) {
    @autoreleasepool {
        PyObject *list = PyList_New(0);
        if (!list) return NULL;

        NSArray *devices = [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo];

        for (AVCaptureDevice *device in devices) {
            PyObject *dict = PyDict_New();
            if (!dict) {
                Py_DECREF(list);
                return NULL;
            }

            PyObject *name = PyUnicode_FromString([device.localizedName UTF8String]);
            PyObject *uid = PyUnicode_FromString([device.uniqueID UTF8String]);

            // Get supported frame rates
            PyObject *formats = PyList_New(0);
            for (AVCaptureDeviceFormat *format in device.formats) {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);

                for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
                    PyObject *formatDict = PyDict_New();
                    PyDict_SetItemString(formatDict, "width", PyLong_FromLong(dims.width));
                    PyDict_SetItemString(formatDict, "height", PyLong_FromLong(dims.height));
                    PyDict_SetItemString(formatDict, "min_fps", PyFloat_FromDouble(range.minFrameRate));
                    PyDict_SetItemString(formatDict, "max_fps", PyFloat_FromDouble(range.maxFrameRate));
                    PyList_Append(formats, formatDict);
                    Py_DECREF(formatDict);
                }
            }

            PyDict_SetItemString(dict, "name", name);
            PyDict_SetItemString(dict, "uid", uid);
            PyDict_SetItemString(dict, "formats", formats);

            Py_DECREF(name);
            Py_DECREF(uid);
            Py_DECREF(formats);

            PyList_Append(list, dict);
            Py_DECREF(dict);
        }

        return list;
    }
}

static PyMethodDef fastcap_methods[] = {
    {"list_devices", fastcap_list_devices, METH_NOARGS,
     "List available capture devices. Returns list of dicts with 'name', 'uid', and 'formats'."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef fastcap_module = {
    PyModuleDef_HEAD_INIT,
    "fastcap",
    "Low-latency macOS capture card interface using AVFoundation",
    -1,
    fastcap_methods
};

PyMODINIT_FUNC PyInit_fastcap(void) {
    import_array();  // Initialize numpy

    PyObject *m = PyModule_Create(&fastcap_module);
    if (!m) return NULL;

    if (PyType_Ready(&CaptureType) < 0) {
        Py_DECREF(m);
        return NULL;
    }

    Py_INCREF(&CaptureType);
    if (PyModule_AddObject(m, "Capture", (PyObject *)&CaptureType) < 0) {
        Py_DECREF(&CaptureType);
        Py_DECREF(m);
        return NULL;
    }

    return m;
}
