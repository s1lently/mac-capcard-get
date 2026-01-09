#!/usr/bin/env python3
"""Minimal example - 120fps capture from USB capture card on macOS"""

import fastcap
import time

# List devices
devices = fastcap.list_devices()
for d in devices:
    print(f"{d['name']}: {d['uid']}")

# Open capture (auto-select first USB device if uid not specified)
cap = fastcap.Capture(width=1920, height=1080, fps=120)

# Capture loop
count = 0
start = time.time()

while time.time() - start < 3:
    frame = cap.read()  # numpy array (H, W, 3) BGR
    count += 1

print(f"FPS: {count / (time.time() - start):.1f}")
cap.release()
