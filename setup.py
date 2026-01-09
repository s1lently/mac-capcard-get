from setuptools import setup, Extension
import numpy as np
import sys

# Check platform
if sys.platform != 'darwin':
    raise RuntimeError("fastcap only supports macOS")

ext = Extension(
    'fastcap',
    sources=['fastcap.m'],
    language='objc',
    extra_compile_args=[
        '-fobjc-arc',           # Automatic Reference Counting
        '-Wno-unused-function',
        '-Wno-nullability-completeness',
    ],
    extra_link_args=[
        '-framework', 'AVFoundation',
        '-framework', 'CoreMedia',
        '-framework', 'CoreVideo',
        '-framework', 'Foundation',
    ],
    include_dirs=[np.get_include()],
)

setup(
    name='fastcap',
    version='1.0.0',
    description='Low-latency macOS capture card interface using AVFoundation',
    ext_modules=[ext],
    python_requires='>=3.8',
    install_requires=['numpy'],
)
