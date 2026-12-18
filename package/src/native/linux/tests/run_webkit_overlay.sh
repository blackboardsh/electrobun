set -eu
export NO_AT_BRIDGE=1
export OUTER_DISPLAY="$DISPLAY"
export XDG_RUNTIME_DIR=$(mktemp -d)
trap 'jobs -p | xargs -r kill' EXIT
xcompmgr -n &
comp=$!
sleep .4
result=0
GDK_BACKEND=x11 /tmp/overlay || result=1
NATIVE_HOST=1 GDK_BACKEND=x11 /tmp/overlay || result=1
kill "$comp"
wait "$comp" || true
weston --no-config --socket=wayland-test --shell=kiosk-shell.so --backend=x11-backend.so --width=800 --height=600 --xwayland --renderer=pixman --idle-time=0 >/tmp/weston.log 2>&1 &
sleep 1
cat /tmp/weston.log
export WAYLAND_DISPLAY=wayland-test
GDK_BACKEND=wayland /tmp/overlay || result=1
xd=$(sed -n 's/.*xserver listening on display \(:[0-9]*\).*/\1/p' /tmp/weston.log|tail -1)
test -n "$xd" && DISPLAY="$xd" GDK_BACKEND=x11 /tmp/overlay || result=1
tail -8 /tmp/weston.log
exit "$result"
