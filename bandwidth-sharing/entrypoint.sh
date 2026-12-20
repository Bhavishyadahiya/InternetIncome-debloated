#!/bin/sh
set -eu

DATA_DIR="${XDG_DATA_HOME:-/data}/com.bandwidth-app.desktop"
mkdir -p "$DATA_DIR"

if [ -n "${BANDWIDTH_SHARING_EMAIL:-}" ] && [ -n "${BANDWIDTH_SHARING_PASSWORD:-}" ]; then
    python3 /auth.py
fi

# Start virtual X11 display required by the iced/winit event loop
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99
Xvfb :99 -screen 0 800x600x24 -nolisten tcp >/dev/null 2>&1 &
XVFB_PID=$!

cleanup() {
    kill "$XVFB_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

i=0
while [ ! -S /tmp/.X11-unix/X99 ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
done

export DISPLAY=:99

if command -v dbus-run-session >/dev/null 2>&1; then
    exec dbus-run-session -- /opt/bandwidth-sharing/bandwidth-sharing --hidden
else
    exec /opt/bandwidth-sharing/bandwidth-sharing --hidden
fi
