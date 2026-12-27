#!/bin/bash
set -euo pipefail
out="$PWD/outcome"
mkdir -p "$out"
openbox > "$out/openbox.log" 2>&1 &
dunst > "$out/dunst.log" 2>&1 &
gdbus wait --session --timeout 10 org.freedesktop.Notifications
bin=$(find "$PWD/kitchen/build/matrix/bun-cef" -name launcher -type f -print -quit)
cd "$(dirname "${bin:?}")"
ls -lh ./bun ./launcher ../Resources/main.js ./libNativeWrapper.so
unset AUTO_RUN AUTO_RUN_CATEGORY
export AUTO_RUN_TEST_NAME='Linux CEF child removal preserves its owner and siblings'
failed=0
for i in 1 2; do
  rc=0
  timeout -k 3 165 strace -f -s 165 -e trace=%process -o "$out/child$i.log" ./launcher > "$out/normal$i.log" 2>&1 || rc=$?
  grep -E 'SIGABRT|killed by SIG|execve\(' "$out/child$i.log" | tail -45 || true
  echo "Kitchen launcher run $i returned $rc"
  tail -12 "$out/normal$i.log"
  if ((rc)) || ! grep -q "Auto-run test complete. Exiting with code 0" "$out/normal$i.log"; then failed=1; break; fi
done
if ((failed)); then
  ICU_DATA="$PWD" timeout -k 3 155 gdb -q -batch -ex 'set startup-with-shell off' \
    -ex "set env LD_LIBRARY_PATH=$PWD:${LD_LIBRARY_PATH:-}" -ex 'set env LD_PRELOAD=./libcef.so:./libvk_swiftshader.so' \
    -ex 'handle SIGUSR1 SIGUSR2 SIGPIPE nostop noprint pass' -ex run -ex bt -ex 'info sharedlibrary' \
    -ex 'thread apply all bt 12' --args ./bun ../Resources/main.js > "$out/gdb.log" 2>&1 || true
  grep -A25 'received signal' "$out/gdb.log" || tail -50 "$out/gdb.log"
fi
((failed==0)) || exit 1
python3 - "$out" <<'ENDPY'
import pathlib,re,sys,collections
for log in sorted(pathlib.Path(sys.argv[1]).glob('normal*.log')):
    text=log.read_text(errors="replace")
    creates,closes=[collections.Counter(re.findall(r'view=(\d+) event=browser-'+x,text)) for x in ('created','close')]
    print(log.name,'opened',sum(creates.values()),'closed',sum(closes.values()),'attribute errors',text.count('XGetWindowAttributes failed'))
    assert 'after-osr-parent-close' in text and creates and creates==closes, (creates-closes,closes-creates)
ENDPY
exit "$failed"
