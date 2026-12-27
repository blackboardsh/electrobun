#!/usr/bin/env bash
# Diagnostic branch only. Invoke inside a fresh Xvfb and DBus session.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${XAUTHORITY:-}" == */xvfb-run.*/Xauthority ]] ||
  { echo "Requires the isolated CI Xvfb display" >&2; exit 1; }
cd .scene-ci
mkdir -p published/files app/bin app/Resources
tar -xzf published/electrobun-core-linux-x64.tar.gz -C published/files
wrapper=$(find published/files -type f -name libNativeWrapper.so -print -quit)
test -s "$wrapper"
cp "$wrapper" "$(dirname "$wrapper")/libasar.so" core/lib/libElectrobunCore.so kit/hop kit/hop-fast app/bin/
export LD_LIBRARY_PATH="$PWD/app/bin${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
ldd app/bin/libNativeWrapper.so | grep -v '=> /' || true
# Compile one constant-color fragment with the same translator as the native
# triangle, then encode its one-output, no-binding TVK1 package.
echo '@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(0.25,0.65,0.75,1.0); }' > shade.wgsl
naga shade.wgsl shade.spv
python - <<'PY'
import base64
from pathlib import Path
spv = Path('shade.spv').read_bytes()
assert spv.startswith(b'\x03\x02\x23\x07')
packet = b'TVK1\x01\x00\x00\x00' + spv
Path('shader.ts').write_text('export const shader = "' + base64.b64encode(packet).decode() + '"\n')
PY
cat > scene.ts <<'AS'
import { window, size, setTitle, setTimeout, quit, requestSceneFrame, waitForSceneInput } from "electrobun"
import { Pass, Key, keyDown } from "electrobun/thunder"
import { shader } from "./shader"

let calls = 0, saved = 0, stage = 0
export function start(): void {
  window("Scene boot")
  size(360, 240)
}
export function sample(): void {
  saved = calls
  if (setTimeout("verify", 400) <= 0) unreachable()
}
export function verify(): void {
  // No guest tick while idle. No sleep from a timer or wake on a stale ID.
  if (calls != saved || waitForSceneInput() || requestSceneFrame(99)) {
    setTitle("Failed idle or ownership")
    return
  }
  stage = 1
  if (!requestSceneFrame()) setTitle("Failed explicit resume")
}
export function finish(): void { quit() }
export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, down:i32): void {
  calls++
  if (calls < 3) return // A silent startup tick must keep going.
  if (calls == 3) {
    Pass.program(0, shader)
    if (setTimeout("sample", 900) <= 0) unreachable()
  }
  const held = keyDown(Key.W)
  Pass.draw(0)
  Pass.present()
  if (!waitForSceneInput()) {
    setTitle("Failed yield")
    return
  }
  if (stage == 1) {
    stage = 2
    setTitle("Scene ready")
  } else if (stage == 2 && held) {
    stage = 3
    setTitle("Scene press")
  } else if (stage == 3 && !held) {
    stage = 4
    setTitle("Scene release")
  } else if (stage == 4 && held) {
    stage = 5
    setTitle("Scene blur armed")
  } else if (stage == 5 && !held) {
    stage = 6
    setTitle("Scene blur cleared")
    if (setTimeout("finish", 1200) <= 0) unreachable()
  }
}
AS
echo '<gpuview id="scene"></gpuview>' > app/Resources/view.html
echo 'gpuview { position:absolute; top:0; left:0; width:100%; height:100% }' > app/Resources/style.css
node kit/hop-compiler.mjs scene.ts app/Resources/main.wasm
node kit/spark-aot/compile.mjs --target linux-x64 --wasm app/Resources/main.wasm --out app/bin/spark-guest.so

export GDK_BACKEND=x11 GDK_SCALE=1 GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1 LIBGL_ALWAYS_SOFTWARE=1
export VK_DRIVER_FILES="$(find /usr/share/vulkan/icd.d -name 'lvp_icd*.json' -print -quit)"
test -s "$VK_DRIVER_FILES"
unset HOP_FORCE_CPU
xset r off
xdotool mousemove 2 2
openbox --sm-disable >openbox.log 2>&1 &
wm=$!
finish() {
  status=$?
  trap - EXIT
  if ((status)); then
    xwininfo -root -tree || true
    tail -n 60 ./*.log || true
  fi
  for pid in "${app_pid:-}" "${peer_pid:-}" "$wm"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  done
  exit "$status"
}
trap finish EXIT
wait_title() {
  echo "Waiting for $1" >&2
  local until=$((SECONDS+15)) id
  while (( SECONDS < until )); do
    id=$(xwininfo -root -tree | awk -v t="\"$1\"" 'index($0,t) && !id {id=$1} END {print id}')
    if [[ -n "$id" ]] && xwininfo -id "$id" | grep -q 'Map State: IsViewable'; then
      printf '%d\n' "$id"
      return 0
    fi
    sleep 0.08
  done
  echo "No visible window named $1" >&2
  return 1
}
xmessage -title 'Scene peer' -geometry 130x70+15+15 'Focus peer' >peer.log 2>&1 &
peer_pid=$!
peer=$(wait_title 'Scene peer')
for host in hop hop-fast; do
  echo "Running $host with Vulkan on $DISPLAY"
  timeout -k 2 55 ./app/bin/"$host" >"$host.log" 2>&1 &
  app_pid=$!
  view=$(wait_title 'Scene ready')
  timeout 5 xdotool windowactivate --sync "$view"
  xdotool mousemove --window "$view" 160 100 click 1
  xdotool keydown w
  wait_title 'Scene press'
  xdotool keyup w
  wait_title 'Scene release'
  xdotool keydown w
  wait_title 'Scene blur armed'
  # Keep W physically held. The application must clear it on deactivation.
  timeout 5 xdotool windowactivate --sync "$peer"
  wait_title 'Scene blur cleared'
  xdotool keyup w
  wait "$app_pid"
  app_pid=
  cat "$host.log"
  grep -q 'Thunder programmable Vulkan:' "$host.log"
  echo "PASS $host: startup, idle, explicit wake, key press/release, held-key blur and quit"
done
