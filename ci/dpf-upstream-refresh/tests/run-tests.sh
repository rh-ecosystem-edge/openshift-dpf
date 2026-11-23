#!/usr/bin/env bash
# Plain-bash test harness for ci/dpf-upstream-refresh. No external runner.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)

FAILS=0
PASSES=0

fail() {
    printf 'FAIL %s: %s\n' "${CURRENT:-?}" "$*" >&2
    FAILS=$((FAILS + 1))
}

assert_eq() { # expected actual label
    if [ "$1" != "$2" ]; then
        fail "$3: expected [$1], got [$2]"
        return 1
    fi
}

assert_rc() { # expected_rc actual_rc label
    if [ "$1" != "$2" ]; then
        fail "$3: expected rc $1, got $2"
        return 1
    fi
}

run_test() { # name
    CURRENT=$1
    if "$1"; then
        PASSES=$((PASSES + 1))
        printf 'PASS %s\n' "$1"
    fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

if [ ! -f "$ROOT/lib.sh" ]; then
    echo "FAIL lib.sh not found at $ROOT/lib.sh" >&2
    exit 1
fi
# shellcheck source=/dev/null
. "$ROOT/lib.sh"

SHA=aaaabbbbccccddddeeeeffff0000111122223333
SHA12=aaaabbbbcccc
OTHER=1111222233334444555566667777888899990000
PATCH=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
NEWPATCH=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210

write_state() { # file sha n patch result stage
    cat >"$1" <<EOF
{"last_built_sha":"$2","tag":"v30.1.0-main.$SHA12.jsonfix.$3","n":$3,
 "patch_sha256":"$4","result":"$5","stage":"$6",
 "pr_url":"","images":{},"charts":{},"last_run_at":"","consecutive_failures":0}
EOF
}

ST_OK="$TMP/ok.json";          write_state "$ST_OK" "$SHA" 2 "$PATCH" success report
ST_FAILED="$TMP/failed.json";  write_state "$ST_FAILED" "$SHA" 2 "$PATCH" failed build
ST_STAGE="$TMP/stage.json";    write_state "$ST_STAGE" "$SHA" 2 "$PATCH" success publish
ST_NEWPATCH="$TMP/np.json";    write_state "$ST_NEWPATCH" "$SHA" 2 "$NEWPATCH" success report
ST_OTHER="$TMP/other.json";    write_state "$ST_OTHER" "$OTHER" 2 "$PATCH" success report
ST_EMPTY="$TMP/empty.json"     # intentionally absent

test_train_prefix() {
    local got
    got=$(printf '%s\n' \
        refs/tags/v26.11.0-latest-stable \
        refs/tags/v30.0.0-latest-stable \
        refs/tags/v30.1.0-latest-stable \
        refs/tags/v30.1.0 \
        refs/tags/v26.10.0-latest-stable | dpf_train_prefix)
    assert_eq v30.1.0 "$got" "highest stable" || return 1
}

test_train_prefix_none() {
    local got
    got=$(printf '%s\n' refs/tags/v1 refs/tags/v26.4-TEST-latest-stable | dpf_train_prefix)
    assert_eq "" "$got" "no match is empty" || return 1
}

test_compute_tag() {
    local got
    got=$(dpf_compute_tag v30.1.0 abc123def456 2)
    assert_eq "v30.1.0-main.abc123def456.jsonfix.2" "$got" "tag composition" || return 1
}

test_next_n() {
    assert_eq 2 "$(dpf_next_n "$ST_OK" "$SHA" "$PATCH")" "same sha+patch retries n" || return 1
    assert_eq 3 "$(dpf_next_n "$ST_OK" "$SHA" "$PATCH" 1)" "FORCE_N bumps" || return 1
    assert_eq 1 "$(dpf_next_n "$ST_OTHER" "$SHA" "$PATCH")" "new sha resets" || return 1
    assert_eq 3 "$(dpf_next_n "$ST_NEWPATCH" "$SHA" "$PATCH")" "new patch bumps" || return 1
    assert_eq 1 "$(dpf_next_n "$ST_EMPTY" "$SHA" "$PATCH")" "missing state starts at 1" || return 1
}

test_should_skip() {
    dpf_should_skip "$ST_OK" "$SHA" "$PATCH" >/dev/null 2>&1
    assert_rc 0 $? "success+report skips" || return 1
    dpf_should_skip "$ST_FAILED" "$SHA" "$PATCH" >/dev/null 2>&1
    assert_rc 1 $? "failed result does not skip" || return 1
    dpf_should_skip "$ST_STAGE" "$SHA" "$PATCH" >/dev/null 2>&1
    assert_rc 1 $? "incomplete stage does not skip" || return 1
    dpf_should_skip "$ST_OK" "$SHA" "$NEWPATCH" >/dev/null 2>&1
    assert_rc 1 $? "patch change does not skip" || return 1
    dpf_should_skip "$ST_EMPTY" "$SHA" "$PATCH" >/dev/null 2>&1
    assert_rc 1 $? "missing state does not skip" || return 1
}

test_patch_hash_order_independent() {
    local d1="$TMP/p1" d2="$TMP/p2" h1 h2
    mkdir -p "$d1" "$d2"
    printf 'one\n' >"$d1/a.patch"
    printf 'two\n' >"$d1/b.patch"
    printf 'two\n' >"$d2/b.patch"
    printf 'one\n' >"$d2/a.patch"
    h1=$(dpf_patch_hash "$d1")
    h2=$(dpf_patch_hash "$d2")
    assert_eq "$h1" "$h2" "hash independent of creation order" || return 1
    printf 'changed\n' >"$d2/a.patch"
    if [ "$h1" = "$(dpf_patch_hash "$d2")" ]; then
        fail "hash did not change with content"
        return 1
    fi
}

test_help() {
    local out
    out=$(bash "$ROOT/refresh.sh" --help) || { fail "help rc"; return 1; }
    case "$out" in
        *check*prepare*verify*publish*pr*) ;;
        *) fail "help lacks subcommands"; return 1 ;;
    esac
}

test_state_write_atomic() {
    local f="$TMP/written.json"
    dpf_state_write "$f" '{"a":1}'
    assert_eq 1 "$(dpf_state_get "$f" a)" "state write/get" || return 1
    assert_eq "" "$(dpf_state_get "$ST_EMPTY" a)" "missing state get is empty" || return 1
    [ -f "$ST_EMPTY" ] && { fail "get created the state file"; return 1; }
    return 0
}

run_test test_train_prefix
run_test test_train_prefix_none
run_test test_compute_tag
run_test test_next_n
run_test test_should_skip
run_test test_patch_hash_order_independent
run_test test_help
run_test test_state_write_atomic

printf '\n%d passed, %d failed\n' "$PASSES" "$FAILS"
[ "$FAILS" -eq 0 ]
