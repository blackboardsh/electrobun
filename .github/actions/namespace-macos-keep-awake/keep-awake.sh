#!/bin/bash
set -euo pipefail

fail() {
  echo "Namespace macOS keep-awake: $*" >&2
  exit 1
}

# This action is only for the Namespace ARM Mac jobs in the release graph.
# Refuse local invocation and other providers before starting any assertion.
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_OS:-}" == macOS &&
   "${RUNNER_ARCH:-}" == ARM64 && "${ELECTROBUN_RUNNER_ENVIRONMENT:-}" == self-hosted &&
   "${RUNNER_NAME:-}" == nsc-runner-* ]] || fail "expected a Namespace macOS ARM64 GitHub Actions runner"
[[ "$(/usr/bin/uname -m)" == arm64 ]] || fail "expected native ARM64 execution"
[[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP" ]] || fail "RUNNER_TEMP is unavailable"

# A step shell exits before the remaining build/tests. Bind the assertions to
# its actual Runner.Worker ancestor instead, including Namespace's .exe name.
worker_pid=
ancestor_pid=$$
for ((depth = 0; depth < 64; depth++)); do
  process=$(/bin/ps -p "$ancestor_pid" -o ppid= -o comm=) || break
  read -r parent_pid executable <<< "$process"
  [[ "$parent_pid" =~ ^[0-9]+$ ]] || break
  executable_name=${executable##*/}
  printf 'Keep-awake ancestor: pid=%s executable=%s\n' "$ancestor_pid" "$executable_name"
  case "$executable_name" in
    Runner.Worker|Runner.Worker.exe)
      worker_pid=$ancestor_pid
      break
      ;;
  esac
  [[ "$parent_pid" -gt 1 && "$parent_pid" != "$ancestor_pid" ]] || break
  ancestor_pid=$parent_pid
done
[[ -n "$worker_pid" ]] || fail "no Runner.Worker ancestor found within 64 parents"
read -r worker_uid <<< "$(/bin/ps -p "$worker_pid" -o uid=)"
[[ "$worker_uid" == "$(/usr/bin/id -u)" ]] || fail "Runner.Worker belongs to another user"
kill -0 "$worker_pid" || fail "Runner.Worker has already exited"

diagnostics="$RUNNER_TEMP/electrobun-macos-keep-awake"
mkdir -p "$diagnostics"
/usr/bin/caffeinate -d -i -u -t 21600 -w "$worker_pid" > "$diagnostics/caffeinate.log" 2>&1 < /dev/null &
keep_awake_pid=$!
# Clean up this action's process if startup validation fails. On success,
# caffeinate owns its lifetime through -w and the independent six-hour bound.
trap 'kill "$keep_awake_pid" 2>/dev/null || true' EXIT
/bin/sleep 1
kill -0 "$keep_awake_pid" || fail "caffeinate exited during startup"
printf 'worker_pid=%s\ncaffeinate_pid=%s\ntimeout_seconds=21600\n' "$worker_pid" "$keep_awake_pid" | tee "$diagnostics/process.txt"
/bin/ps -p "$keep_awake_pid" -o pid= -o ppid= -o uid= -o command= | tee -a "$diagnostics/process.txt"
/usr/bin/pmset -g assertions | tee "$diagnostics/assertions.txt"
trap - EXIT
