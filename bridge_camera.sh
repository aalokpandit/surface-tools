#!/bin/bash

# Suppress GStreamer and Libcamera logs
export GST_DEBUG=0
export LIBCAMERA_LOG_LEVELS=4

GST_PID=""

stop_stream() {
    if [ -n "$GST_PID" ] && kill -0 "$GST_PID" 2>/dev/null; then
        kill -TERM "$GST_PID" 2>/dev/null || true
        for _ in {1..10}; do
            kill -0 "$GST_PID" 2>/dev/null || break
            sleep 0.2
        done
        kill -9 "$GST_PID" 2>/dev/null || true
        wait "$GST_PID" 2>/dev/null || true
    fi
    GST_PID=""
}

cleanup() {
    trap - SIGINT SIGTERM EXIT
    echo ""
    echo "Stopping camera stream..."
    stop_stream
    echo "Bridge closed. Bye!"
    exit 0
}
trap cleanup SIGINT SIGTERM EXIT

# 1. Initialize the virtual device once
echo "Initializing Surface Bridge..."
sudo modprobe dw9719 2>/dev/null || true
if ! lsmod | grep -qw "^v4l2loopback" || [ ! -e /dev/video42 ]; then
    sudo modprobe -r v4l2loopback 2>/dev/null || true
    sleep 0.5
    sudo modprobe v4l2loopback devices=1 video_nr=42 card_label="Surface Bridge" exclusive_caps=0
    sleep 0.5
fi
v4l2-ctl -d /dev/video42 --set-fmt-video=width=1280,height=720,pixelformat=YUYV 2>/dev/null || true

# Start in Front Camera mode by default
CAM_MODE="FRONT"

while true; do
    clear
    echo "------------------------------------------------"
    echo "  SURFACE BRIDGE ACTIVE: /dev/video42"
    echo "  CURRENT MODE: $CAM_MODE"
    echo "------------------------------------------------"
    echo "  [s] Switch Camera (Front <-> Rear)"
    echo "  [q] Quit and Close Bridge"
    echo "------------------------------------------------"

    if [ "$CAM_MODE" = "FRONT" ]; then
        gst-launch-1.0 -q libcamerasrc camera-name='\\_SB_.PCI0.I2C2.CAMF' ! \
            video/x-raw,width=1280,height=720 ! queue ! videoconvert ! \
            video/x-raw,format=YUY2 ! identity drop-allocation=1 ! queue ! v4l2sink device=/dev/video42 &
    else
        # Request 1920x1080 with still-capture role so libcamera selects ov8865's
        # full 3264x2448 CIO2 mode (the 1632x1224 binned mode triggers a CIO2 payload
        # mismatch and stalls with a green screen), then downscale to 1280x720 YUY2.
        gst-launch-1.0 -q libcamerasrc camera-name='\\_SB_.PCI0.I2C3.CAMR' src::stream-role=still-capture ! \
            video/x-raw,width=1920,height=1080 ! queue ! videoscale ! videoconvert ! \
            video/x-raw,width=1280,height=720,format=YUY2 ! identity drop-allocation=1 ! queue ! v4l2sink device=/dev/video42 &
    fi

    GST_PID=$!

    # Wait for a valid command (ignore other keys so duplicate pipelines are never spawned)
    while true; do
        read -r -n 1 -s user_input
        if [ "$user_input" = "s" ]; then
            echo "Switching..."
            stop_stream
            if [ "$CAM_MODE" = "FRONT" ]; then CAM_MODE="REAR"; else CAM_MODE="FRONT"; fi
            sleep 0.8
            break
        elif [ "$user_input" = "q" ]; then
            cleanup
        fi
    done
done
