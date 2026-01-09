# mac-capcard-get

macOS 上 USB 采集卡的低延迟 Python 接口，实现 **120fps + <10ms 延迟**。

## 为什么需要这个？

在 macOS 上用 Python 读取 USB 采集卡（如 Cam Link 4K、AVerMedia 等）给 YOLO 做实时推理，需要高帧率和低延迟。但现有方案都有严重限制。

## 现有方案的局限性

| 方案 | 帧率 | 延迟 | 问题 |
|------|------|------|------|
| OBS Studio | 120fps ✅ | <10ms ✅ | 无法直接给 Python 用 |
| `cv2.VideoCapture()` | ~40fps ❌ | 中等 | 内部格式转换开销大 |
| FFmpeg 管道 | ~60fps | ~1秒 ❌ | 管道缓冲 + 解码延迟 |
| PyObjC + AVFoundation | ~12fps ❌ | 高 | Python bridge 开销太大，像素格式处理易出错 |

**结论**：Python 层的 bridge overhead 无法满足需求，必须写 C 扩展直接调用 AVFoundation。

## 调试历程与关键发现

### 第一阶段：基础实现 → 25fps

初始实现参考 OBS 源码，使用 `AVCaptureSession` + `AVCaptureVideoDataOutput`。但只能达到 25fps。

**关键发现 #1**：请求 BGRA 格式时，macOS 的格式转换非常慢

```objc
// 这样写会触发慢速的系统格式转换
_videoOutput.videoSettings = @{
    (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
};
```

### 第二阶段：使用原生格式 → 还是25fps

改用采集卡原生的 UYVY (2vuy) 格式，自己做 YUV→BGR 转换。但帧率没变。

**关键发现 #2**：设备配置在 session 启动前设置会被重置

通过添加调试日志发现：
```
启动前: Active format 1920x1080, actual fps: 120.0
启动后: Available frame rates: 60, 50, 30, 25 fps  ← 格式被改了！
```

session 启动时，AVFoundation 会根据 output 的 videoSettings 重新选择格式，导致我们之前设置的 120fps 格式被替换。

### 第三阶段：session 启动后再配置 → 60fps

把帧率配置移到 session 启动之后：

```objc
[_session startRunning];

// 关键：在 session 启动后重新配置
[device lockForConfiguration:&error];
device.activeFormat = bestFormat;  // 重新设置支持120fps的格式
device.activeVideoMinFrameDuration = bestRange.minFrameDuration;
device.activeVideoMaxFrameDuration = bestRange.minFrameDuration;
[device unlockForConfiguration];
```

**关键发现 #3**：帧率设置必须使用精确的 CMTime

不能简单用 `CMTimeMake(1, 120)`，必须使用 `AVFrameRateRange.minFrameDuration` 中的精确值：

```objc
// 错误：不精确的帧率
CMTime frameDuration = CMTimeMake(1, 120);  // 会抛出异常

// 正确：使用 AVFrameRateRange 的精确值
device.activeVideoMinFrameDuration = bestRange.minFrameDuration;
// 实际值类似: 1000000/120000480
```

### 第四阶段：最终优化 → 120fps ✅

所有关键点组合：

1. **使用原生 UYVY 格式**（避免系统格式转换）
2. **session 启动后配置帧率**（避免被重置）
3. **使用精确的 CMTime**（避免异常）
4. **自己做 YUV→BGR 转换**（比系统转换快）

最终结果：**115-120fps，延迟 <10ms**

## 安装

```bash
# 需要 Xcode 命令行工具
xcode-select --install

# 编译
python setup.py build_ext --inplace
```

## 使用

```python
import fastcap

# 列出设备
devices = fastcap.list_devices()
# [{"name": "USB3 Video", "uid": "0x...", "formats": [...]}]

# 打开采集卡
cap = fastcap.Capture(
    device_uid="0x...",  # 可选，不填自动选第一个
    width=1920,
    height=1080,
    fps=120
)

# 阻塞读取
frame = cap.read()  # numpy array (1080, 1920, 3) BGR

# 非阻塞读取
frame = cap.read_nowait()  # 无新帧返回 None

# 统计信息
stats = cap.stats()
# {"callback_fps": 119.5, "drop_count": 0, ...}

cap.release()
```

## 性能

测试设备：M1 Mac + USB3 采集卡

| 分辨率 | 目标帧率 | 实际帧率 | 延迟 |
|--------|----------|----------|------|
| 1920x1080 | 120fps | 115-120fps | 8ms |
| 1280x720 | 240fps | 待测 | - |

## 技术细节

### 为什么 OBS 可以 120fps？

OBS 源码 (`plugins/mac-avcapture/`) 使用：
- `AVCaptureSession` + `AVCaptureVideoDataOutput`
- 回调中 `CMSampleBuffer` → `CVPixelBuffer` → 原生格式
- GPU 零拷贝（IOSurface）

本项目复刻了相同的 AVFoundation 配置方式。

### UYVY 到 BGR 转换

采集卡原生输出 UYVY (4:2:2)，每 4 字节表示 2 个像素：

```
U0 Y0 V0 Y1 → 像素0(Y0,U0,V0) 像素1(Y1,U0,V0)
```

转换公式 (BT.601)：
```
R = Y + 1.402 * V
G = Y - 0.344 * U - 0.714 * V
B = Y + 1.772 * U
```

## 已知问题

1. 首次运行需要授权摄像头权限
2. 依赖编译后的 .so 文件，不同 Python 版本需要重新编译
3. 仅支持 macOS (使用 AVFoundation)

## License

MIT
