#!/bin/bash
set -euo pipefail
out="$PWD/outcome"
mkdir -p "$out"
openbox > "$out/openbox.log" 2>&1 &
dunst > "$out/dunst.log" 2>&1 &
gdbus wait --session --timeout 10 org.freedesktop.Notifications
(
  cd package
  sed -e '1i#include <cstdlib>' -e 's/return exit_code;/std::exit(exit_code);/' -e 's/return -1;/std::exit(-1);/' src/native/linux/cef_process_helper_linux.cpp > "$out/exit.cpp"
  g++ -std=c++20 -I./vendors/cef -o "$out/exit-helper" "$out/exit.cpp" ./vendors/cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a ./vendors/cef/Release/libcef.so -Wl,-rpath,'$ORIGIN' -lpthread -ldl
)
bin=$(find "$PWD/kitchen/build/matrix/bun-cef" -name launcher -type f -print -quit)
cd "$(dirname "${bin:?}")"
ls -lh ./bun ./launcher ../Resources/main.js ./libNativeWrapper.so
unset AUTO_RUN AUTO_RUN_CATEGORY
export AUTO_RUN_TEST_NAME='Linux CEF child removal preserves its owner and siblings'
failed=0
test -s "bun Helper"
objdump -d "bun Helper" | grep -A74 '<main>:' | head -73 > "$out/before-main.log" || true
for i in 1 2 3; do
  export HOME="$out/home-$i"
  export XDG_CACHE_HOME="$HOME/cache" XDG_CONFIG_HOME="$HOME/config"
  mkdir -p "$HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME"
  if ((i == 2)); then
    mv "bun Helper" "$out/old-helper"
    cp "$out/exit-helper" "bun Helper"
    objdump -d "bun Helper" | grep -A74 '<main>:' | head -73 > "$out/after-main.log" || true
  fi
  rc=0
  timeout -k 3 165 strace -f -k -s 96 -e trace=exit_group,tgkill -o "$out/child$i.log" ./launcher > "$out/normal$i.log" 2>&1 || rc=$?
  grep -A12 'tgkill.*SIGABRT' "$out/child$i.log" | tail -45 || true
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
    print(log.name, text.count('stack smashing'), 'opened',sum(creates.values()),'closed',sum(closes.values()),'attribute errors',text.count('XGetWindowAttributes failed'))
    assert 'after-osr-parent-close' in text and creates and creates==closes, (creates-closes,closes-creates)
ENDPY
exit "$failed"
