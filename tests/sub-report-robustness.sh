#!/usr/bin/env bash
set -eEuo pipefail
# Regression: (1) swallowed failures now visible; (2) independent lock serializes concurrent uploads.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE=$(mktemp -d /tmp/sub-robust.XXXXXX)
trap "rm -rf -- $BASE" EXIT
export BASE_DIR="$BASE" LOG_DIR="$BASE" RUNTIME_DIR="$BASE" SUB_TEST_MODE=1
mkdir -p "$BASE/sub"
command_exists(){ command -v "$1" >/dev/null 2>&1; }
print_warn(){ :; }
print_err(){ :; }
print_ok(){ :; }
check(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 expected=[$3] got=[$2]"; exit 1; fi; }

# ---------- Part A: visibility ----------
source "$ROOT/lib-common/sub.sh"
manager_env_or_setting(){ printf "%s" "${2:-}"; }
get_setting(){ printf "%s" "${2:-}"; }
sub_enabled(){ return 0; }
ensure_sub(){ return "${TEST_ENSURE_RC:-0}"; }
echo stale-error > "$BASE/sub/report-error"
TEST_ENSURE_RC=1; sub_auto_after_change || true
check "failure-recorded" "$(grep -c "订阅自动上报失败" "$BASE/sub/report-error")" 1
check "status-shows-error" "$(sub_status | grep -c "最近上报错误：.*订阅自动上报失败")" 1
TEST_ENSURE_RC=0; sub_auto_after_change || true
check "success-clears-error" "$([ -e "$BASE/sub/report-error" ] && echo exists || echo gone)" gone
check "status-shows-none" "$(sub_status | grep -c "最近上报错误：无")" 1

# ---------- Part B: independent lock (two concurrent shells) ----------
cat >"$BASE/worker.sh" <<"EOS"
#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$1"; STATE="$2"
command_exists(){ command -v "$1" >/dev/null 2>&1; }
print_warn(){ :; }; print_err(){ :; }; print_ok(){ :; }
sub_dir(){ printf "%s" "$STATE"; }
sub_machine(){ printf test; }
manager_env_or_setting(){ printf "%s" "${2:-}"; }
source "$ROOT/lib-common/sub-report.sh"
sub_report_substore_upload(){ echo start >>"$STATE/concurrency"; sleep 0.3; echo end >>"$STATE/concurrency"; }
sub_report_substore
EOS
bash "$BASE/worker.sh" "$ROOT" "$BASE" &
bash "$BASE/worker.sh" "$ROOT" "$BASE" &
wait
SEQ=$(tr "\n" " " < "$BASE/concurrency" | sed "s/ *$//")
check "lock-serializes" "$SEQ" "start end start end"

echo ALL_SUB_ROBUST_TESTS_PASS