#!/usr/bin/env bash
# Only temp files and a mocked kill: never signals any process.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/manager-pid-safety.XXXXXX)"
trap 'rm -rf "${WORK:?}"' EXIT
for module in lib/service.sh lib-xray/service.sh; do
  (
    source "$ROOT/$module"
    kill() { printf '%s\n' "$*" >>"$WORK/signals"; return 1; }
    for invalid in 0 1 -1 -42 00 01 00042 2147483648 4294967296 999999999999999999999999 abc; do
      printf '%s\n' "$invalid" >"$WORK/pid"
      if read_pid_file "$WORK/pid" >/dev/null; then
        echo "FAIL $module accepted unsafe PID $invalid" >&2; exit 1
      fi
      kill_pid_file "$WORK/pid"
      [ ! -e "$WORK/signals" ] || { echo "FAIL $module attempted a signal" >&2; exit 1; }
      [ ! -e "$WORK/pid" ]
    done
    for valid in 2 42 2147483647; do
      printf ' %s \n' "$valid" >"$WORK/pid"
      [ "$(read_pid_file "$WORK/pid")" = "$valid" ]
    done
    printf '42\n' >"$WORK/pid"
    kill_pid_file "$WORK/pid"
    [ "$(<"$WORK/signals")" = 42 ]
    rm -f "$WORK/signals"
    echo "PASS $module rejects unsafe PIDs before kill, preserves valid PID handling"
  )
done
