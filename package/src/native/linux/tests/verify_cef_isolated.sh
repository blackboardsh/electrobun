#!/usr/bin/env bash
# CEF child processes exercise an unsandboxed test browser. Give them only
# public fixture inputs and their own network, display, temp files and PID space.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# Synthetic process trees and protocol checks need no CEF process or display.
(cd "$here" && python3 -B -m unittest -q test_cef_output_retention)
package=$(cd "$here/../../../.." && pwd)
vendor=$(realpath "${CEF_ROOT:-$package/vendors/cef}")
dist=$(realpath "${1:-$package/dist}")
scratch=$(mktemp -d)
cleanup() {
  if [[ -s "$scratch/cid" ]]; then
    docker rm -f "$(cat "$scratch/cid")" >/dev/null 2>&1 || true
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT

# The image never contains the repository, vendor binaries or app state.
image=$(docker build -q - < "$here/cef_runtime.Dockerfile")
mkdir "$scratch/probes"
cp "$here/run_cef_output.sh" "$scratch/probes/"
for mode in resources standalone wrapper; do
  root="$vendor"
  if [[ "$mode" == wrapper ]]; then root="$dist"; fi
  bash "$here/build_cef_output.sh" "$mode" "$scratch/probes" "$root"
done

user="$(id -u):$(id -g)"
if [[ "$EUID" == 0 ]]; then user=65534:65534; fi
timeout --kill-after=5s 190s docker run --init --cidfile "$scratch/cid" \
  --network none --cap-drop ALL --security-opt no-new-privileges --read-only \
  --tmpfs /tmp:exec,size=256m --shm-size 256m --user "$user" \
  --mount "type=bind,src=$scratch/probes,dst=/probes,readonly" \
  --mount "type=bind,src=$vendor/Resources,dst=/vendor/Resources,readonly" \
  --mount "type=bind,src=$vendor/Release,dst=/vendor/Release,readonly" \
  --mount "type=bind,src=$dist,dst=/kit,readonly" \
  "$image" bash -eu -o pipefail -c '
    test "$(id -u)" != 0
    test -d /sys/class/net/lo
    # Some runner kernels add dormant tunnel devices to every namespace.
    # They must be down (IFF_UP clear). Reject every other network device.
    for nic in /sys/class/net/*; do
      case "${nic##*/}" in
        lo) ;;
        tunl0|ip6tnl0)
          flags=$(cat "$nic/flags")
          (( (flags & 1) == 0 )) || { echo "Unexpected active tunnel $nic" >&2; exit 1; }
          ;;
        *) echo "Unexpected network device $nic" >&2; exit 1 ;;
      esac
    done
    for mode in resources standalone wrapper; do
      echo "Checking isolated CEF $mode"
      root=/vendor
      if [[ "$mode" == wrapper ]]; then root=/kit; fi
      bash /probes/run_cef_output.sh "$mode" /probes "$root"
    done
  ' 2>&1 | tee "$scratch/trace"
# A zygote child can abort even if all parent assertions passed.
if grep -Eq 'stack smashing detected|core dumped' "$scratch/trace"; then
  echo "CEF child exited abnormally" >&2
  exit 1
fi
