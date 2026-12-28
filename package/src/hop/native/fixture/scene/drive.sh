#!/usr/bin/env bash
# Only the private display and bundles created by check.sh may receive input.
set -euo pipefail
[[ "${XAUTHORITY:-}" == "$PWD/Xauthority" && "${DISPLAY:-}" =~ ^:[0-9]+$ && -s "$XAUTHORITY" ]] ||
  { echo "Requires the isolated Xvfb display from check.sh" >&2; exit 1; }
export LC_ALL=C
xset q >/dev/null
if XAUTHORITY=/dev/null xset q >/dev/null 2>&1; then
  echo "Refusing to inject input on a display accepting anonymous clients" >&2
  exit 1
fi
echo "Private Xvfb $DISPLAY accepted its cookie and rejected an anonymous client"

export GDK_BACKEND=x11 GDK_SCALE=1 GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1 LIBGL_ALWAYS_SOFTWARE=1
export VK_DRIVER_FILES="$(find /usr/share/vulkan/icd.d -name 'lvp_icd*.json' -print -quit)"
test -s "$VK_DRIVER_FILES"
unset HOP_FORCE_CPU
openbox --sm-disable >openbox.log 2>&1 &
wm=$!
finish() {
  status=$?
  trap - EXIT
  set +e
  if [[ "${held:-0}" == 1 ]]; then xdotool keyup w; fi
  if [[ "${repeat:-}" == on ]]; then xset r on; fi
  if [[ -n "${original_focus:-}" ]]; then
    if xdotool windowfocus "$original_focus" && [[ "$(xdotool getwindowfocus -f)" == "$original_focus" ]]; then
      echo "Restored keyboard focus to $original_focus"
    else
      echo "Could not restore keyboard focus to $original_focus" >&2
      status=1
    fi
  fi
  if ((status)); then
    xprop -root _NET_CLIENT_LIST _NET_ACTIVE_WINDOW
    xwininfo -root -tree | head -60
    xdotool getwindowfocus -f
    tail -n 60 ./*.log || true
  fi
  for pid in "${app_pid:-}" "${peer_pid:-}" "$wm"; do
    [[ -n "$pid" ]] || continue
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
  exit "$status"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

# Let Openbox claim the screen before mapping clients. During its initial
# scan a newly created xmessage could exist in the X tree yet remain unmapped.
timeout 10 bash -c 'until xprop -root _NET_SUPPORTING_WM_CHECK | grep -q "window id # 0x"; do sleep .1; done'
original_focus=$(xdotool getwindowfocus -f)
echo "Initial keyboard focus $original_focus"
repeat=$(xset q | awk '/auto repeat:/{print $3;exit}')
xset r off
xdotool mousemove 2 2

wait_title() {
  local deadline=$((SECONDS+15)) id title state
  while (( SECONDS < deadline )); do
    if [[ -n "${app_pid:-}" ]] && ! kill -0 "$app_pid" 2>/dev/null; then
      echo "Launcher exited before $1" >&2
      return 1
    fi
    for id in $(xprop -root _NET_CLIENT_LIST | grep -oE '0x[0-9A-Fa-f]+' || true); do
      id=$((id))
      [[ -z "${2:-}" || "$id" == "$2" ]] || continue
      title=$(xdotool getwindowname "$id" 2>/dev/null || true)
      if [[ "$title" == Failed* ]]; then
        echo "$title" >&2
        return 1
      fi
      [[ "$title" == "$1" ]] || continue
      state=$(xwininfo -id "$id" -stats | awk '/Map State:/{print $3}')
      if [[ "$state" == IsViewable ]]; then
        echo "Confirmed $title ($id, $state)" >&2
        echo "$id"
        return 0
      fi
    done
    sleep 0.08
  done
  echo "No visible window named $1" >&2
  return 1
}

activate() {
  timeout 5 xdotool windowactivate --sync "$1"
  test "$(xdotool getactivewindow)" = "$1"
  echo "Active $1, keyboard focus $(xdotool getwindowfocus -f)"
}

xmessage -title 'Scene peer' -geometry 130x70+15+15 'Focus peer' >peer.log 2>&1 &
peer_pid=$!
peer=$(wait_title 'Scene peer')
for mode in releaseSmall releaseFast; do
  echo "Running $mode with Vulkan on $DISPLAY"
  (
    cd "$mode/Scene/bin"
    export LD_LIBRARY_PATH="$PWD${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    exec timeout -k 2 55 ./launcher
  ) >"$mode.log" 2>&1 &
  app_pid=$!
  view=$(wait_title 'Scene ready')
  activate "$view"
  xdotool mousemove --window "$view" 160 100 click 1
  held=1
  xdotool keydown w
  wait_title 'Scene press' "$view"
  xdotool keyup w
  held=0
  wait_title 'Scene release' "$view"
  held=1
  xdotool keydown w
  wait_title 'Scene blur armed' "$view"
  # Keep W physically held. The application must clear it on deactivation.
  activate "$peer"
  test "$(xdotool getwindowfocus -f)" = "$peer"
  wait_title 'Scene blur cleared' "$view"
  xdotool keyup w
  held=0
  wait "$app_pid"
  app_pid=
  cat "$mode.log"
  grep -q 'Thunder programmable Vulkan:' "$mode.log"
  echo "PASS $mode startup, idle, explicit wake, key press/release, held-key blur and quit"
done
