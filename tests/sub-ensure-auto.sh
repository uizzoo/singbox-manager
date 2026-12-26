#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE=$(mktemp -d /tmp/sub-ensure-test.XXXXXX)
trap "rm -rf -- $BASE" EXIT
export BASE_DIR="$BASE" SUB_TEST_MODE=1 LOG_DIR="$BASE" RUNTIME_DIR="$BASE"
mkdir -p "$BASE/sub"
source "$ROOT/lib-common/sub.sh"

# Stubs installed AFTER sourcing so they override production definitions.
sub_enabled(){ return 0; }
sub_mode(){ echo substore; }
sub_links_file(){ echo "$BASE_DIR/sub/links.txt"; }
sub_url_file(){ echo "$BASE_DIR/sub/url"; }
sub_content_hash(){ echo "hash:$TEST_HASH"; }
get_setting(){ echo "hash:$TEST_STORED_HASH"; }
print_warn(){ :; }
CALLS=""
sub_report_substore(){ CALLS="$CALLS report"; return 0; }
sub_build_file(){ CALLS="$CALLS build"; [ "$TEST_BUILD_OK" = 1 ]; }
check(){ if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 expected=[$3] got=[$2]"; exit 1; fi; }

echo old-link > "$BASE/sub/links.txt"
echo http://example.com/sub > "$BASE/sub/url"

# Case 1: build fails while stale links.txt + url + matching hash exist.
# Before the fix ensure_sub silently returned 0 and never reported again.
TEST_BUILD_OK=0 TEST_HASH=fixed TEST_STORED_HASH=fixed CALLS=""
set +e; ensure_sub; rc=$?; set -e
check "build-fail-returns-nonzero" "$rc" 1
check "build-fail-does-not-report" "$CALLS" " build"

# Case 2: build ok and hash changed -> must report.
TEST_BUILD_OK=1 TEST_HASH=new TEST_STORED_HASH=old CALLS=""
ensure_sub
check "changed-hash-triggers-report" "$CALLS" " build report"

# Case 3: build ok, hash unchanged, url present -> no report (idempotent).
TEST_BUILD_OK=1 TEST_HASH=same TEST_STORED_HASH=same CALLS=""
ensure_sub
check "same-hash-skips-report" "$CALLS" " build"

# Case 4: build ok, hash unchanged but url missing -> first install forces report.
rm -f "$BASE/sub/url"
TEST_BUILD_OK=1 TEST_HASH=same TEST_STORED_HASH=same CALLS=""
ensure_sub
check "missing-url-forces-report" "$CALLS" " build report"

echo ALL_SUB_ENSURE_TESTS_PASS
