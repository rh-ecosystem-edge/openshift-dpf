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

# --- Task 9: orchestration -------------------------------------------------

test_lock_busy_and_stale() {
    local t="$TMP/lock"
    mkdir -p "$t/state/.lock"
    printf '%s\n' "$$" >"$t/state/.lock/pid"
    ( DPF_RUN_ROOT="$t" bash -c '. "$1"; dpf_lock_acquire' _ "$ROOT/lib.sh" )
    assert_rc 1 $? "live lock blocks" || return 1
    printf '999999\n' >"$t/state/.lock/pid"
    ( DPF_RUN_ROOT="$t" bash -c '. "$1"; dpf_lock_acquire' _ "$ROOT/lib.sh" )
    assert_rc 0 $? "stale lock taken over" || return 1
    [ -f "$t/state/.lock/pid" ] || { fail "lock pid missing after takeover"; return 1; }
    rm -rf "$t/state/.lock"
}

test_cleanup_keeps_metadata() {
    local t="$TMP/cleanup" run="$TMP/cleanup/art/dpf-daily-x"
    mkdir -p "$run/images"
    jq -n '{result:"ok",stages_done:["prepare","build","verify","publish"]}' >"$run/run.json"
    printf 'oci\n' >"$run/images/keepalived.oci.tar"
    printf '[]\n' >"$run/local-image-inventory.json"
    DPF_ARTIFACTS_ROOT="$t/art" bash "$ROOT/refresh.sh" cleanup --run-dir "$run" >/dev/null 2>&1 || {
        fail "cleanup rc"
        return 1
    }
    [ ! -e "$run/images/keepalived.oci.tar" ] || { fail "archive not removed"; return 1; }
    [ -f "$run/local-image-inventory.json" ] || { fail "metadata removed"; return 1; }
}

test_failure_writes_consecutive_failures() {
    local run="$TMP/report-run" st="$TMP/report-state.json" wt="$TMP/report-wt"
    mkdir -p "$run"
    make_run_dir "$run" v30.0.0-main.aaaabbbbcccc.jsonfix.1 "$wt"
    jq '.result = "failed" | .stage = "build"' "$run/run.json" >"$run/t" && mv "$run/t" "$run/run.json"
    DPF_STATE_FILE="$st" bash "$ROOT/refresh.sh" report --run-dir "$run" >/dev/null 2>&1
    assert_eq 1 "$(jq -r .consecutive_failures "$st")" "first failure" || return 1
    DPF_STATE_FILE="$st" bash "$ROOT/refresh.sh" report --run-dir "$run" >/dev/null 2>&1
    assert_eq 2 "$(jq -r .consecutive_failures "$st")" "second failure" || return 1
    jq '.result = "ok" | .stage = "pr" | .pr_url = "https://x/1"' "$run/run.json" >"$run/t" && mv "$run/t" "$run/run.json"
    DPF_STATE_FILE="$st" bash "$ROOT/refresh.sh" report --run-dir "$run" >/dev/null 2>&1
    assert_eq 0 "$(jq -r .consecutive_failures "$st")" "success resets" || return 1
    assert_eq success "$(jq -r .result "$st")" "success recorded" || return 1
}

test_dry_run_stops_after_verify() {
    local repo t
    repo=$(seed_clone) || { echo "SKIP dry-run: no local doca-platform clone" >&2; return 0; }
    t="$TMP/run-dry"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    : >"$t/gh.log"
    : >"$t/skopeo.log"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_GH_LOG="$t/gh.log" FAKE_SKOPEO_LOG="$t/skopeo.log" \
        DPF_RUN_ROOT="$t" DPF_SOURCE_REPO="$repo" DPF_INPUTS_DIR="$t/inputs" \
        DPF_DOCA_INSTALLER_SHA256="$H1" DPF_DEPLOYMENT_TOOL_SHA256="$H2" \
        DPF_SKIP_PREFLIGHT=true DPF_SKIP_DOCKER_VERIFY=true DPF_SKIP_IMAGE_RESOLVE=true \
        bash "$ROOT/refresh.sh" run --dry-run >/dev/null 2>"$t/err" || {
        fail "dry-run rc: $(tail -3 "$t/err")"
        return 1
    }
    assert_eq dry-run "$(jq -r .result "$t/state/dpf-daily.json")" "dry-run state" || return 1
    [ ! -e "$t/state/.lock" ] || { fail "lock not released"; return 1; }
    if grep -q 'copy ' "$t/skopeo.log"; then
        fail "publish ran during dry-run"
        return 1
    fi
    if grep -q 'pr ' "$t/gh.log"; then
        fail "pr ran during dry-run"
        return 1
    fi
}

# --- Final-review fixes ----------------------------------------------------

run_fixture() { # dir repo
    local t=$1 repo=$2
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    : >"$t/make.log"
    : >"$t/gh.log"
    : >"$t/skopeo.log"
}

run_with_fakes() { # t repo [extra env...]
    local t=$1 repo=$2
    shift 2
    # shellcheck disable=SC2046
    env PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_LOG="$t/make.log" \
        FAKE_GH_LOG="$t/gh.log" FAKE_SKOPEO_LOG="$t/skopeo.log" \
        DPF_RUN_ROOT="$t" DPF_SOURCE_REPO="$repo" DPF_INPUTS_DIR="$t/inputs" \
        DPF_DOCA_INSTALLER_SHA256="$H1" DPF_DEPLOYMENT_TOOL_SHA256="$H2" \
        DPF_SKIP_PREFLIGHT=true DPF_SKIP_DOCKER_VERIFY=true DPF_SKIP_IMAGE_RESOLVE=true \
        "$@" bash "$ROOT/refresh.sh" run --dry-run
}

test_run_is_idempotent() {
    local repo t c1 c2 n1 n2
    repo=$(seed_clone) || { echo "SKIP idempotence: no local doca-platform clone" >&2; return 0; }
    t="$TMP/idem"
    run_fixture "$t" "$repo"
    run_with_fakes "$t" "$repo" >/dev/null 2>"$t/err1" || { fail "first run: $(tail -2 "$t/err1")"; return 1; }
    n1=$(grep -c 'docker-build-keepalived' "$t/make.log")
    c1=$(jq -r .source_commit "$t"/artifacts/dpf-daily-*/run.json)
    run_with_fakes "$t" "$repo" >/dev/null 2>"$t/err2" || { fail "second run: $(tail -2 "$t/err2")"; return 1; }
    n2=$(grep -c 'docker-build-keepalived' "$t/make.log")
    c2=$(jq -r .source_commit "$t"/artifacts/dpf-daily-*/run.json)
    assert_eq "$c1" "$c2" "source commit stable across retries" || return 1
    assert_eq "$n1" "$n2" "verified archive reused on retry" || return 1
}

test_run_records_failure_in_state() {
    local repo t rc
    repo=$(seed_clone) || { echo "SKIP failure state: no local doca-platform clone" >&2; return 0; }
    t="$TMP/runfail"
    run_fixture "$t" "$repo"
    run_with_fakes "$t" "$repo" FAKE_MAKE_FAIL=docker-build-keepalived >/dev/null 2>"$t/err"
    rc=$?
    assert_rc 4 "$rc" "failing build rc" || return 1
    assert_eq failed "$(jq -r .result "$t/state/dpf-daily.json")" "failure recorded" || return 1
    assert_eq 1 "$(jq -r .consecutive_failures "$t/state/dpf-daily.json")" "failure counted" || return 1
    [ ! -e "$t/state/.lock" ] || { fail "lock not released on failure"; return 1; }
}

test_prepare_uses_patches_dir() {
    local repo t run ph
    repo=$(seed_clone) || { echo "SKIP patches dir: no local doca-platform clone" >&2; return 0; }
    t="$TMP/pdir"
    mkdir -p "$t/custom"
    cp "$ROOT"/workarounds/*.patch "$t/custom/"
    printf '\n# adapted locally\n' >>"$t/custom/0002-hostagent-mlxconfig-fallback.patch"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    ph=$(cd "$t/custom" && for f in *.patch; do printf '%s\t%s\n' "$(basename "$f")" "$(shasum -a 256 "$f" | awk '{print $1}')"; done | LC_ALL=C sort | shasum -a 256 | awk '{print $1}')
    # shellcheck disable=SC2046
    run=$(env DPF_SKIP_RELEASE_PREP=true $(prepare_env "$repo" "$t") \
        bash "$ROOT/refresh.sh" prepare --sha d83dfab90 --patches "$t/custom" 2>"$t/err") || {
        fail "prepare --patches rc: $(tail -2 "$t/err")"
        return 1
    }
    assert_eq "$ph" "$(jq -r .patch_sha256 "$run/run.json")" "custom patch hash recorded" || return 1
    grep -q 'adapted locally' "$run/patches/0002-hostagent-mlxconfig-fallback.patch" ||
        { fail "custom patches not seeded"; return 1; }
}

test_publish_refuses_unverified() {
    local run="$TMP/pub-unverified"
    mkdir -p "$run/images"
    make_run_dir "$run" v30.0.0-main.aaaabbbbcccc.jsonfix.1 "$TMP/pub-unv-wt"
    jq '.verify_skipped = true' "$run/run.json" >"$run/t" && mv "$run/t" "$run/run.json"
    printf '[]\n' >"$run/local-image-inventory.json"
    printf '[]\n' >"$run/local-chart-inventory.json"
    bash "$ROOT/refresh.sh" publish --run-dir "$run" >/dev/null 2>&1
    assert_rc 6 $? "unverified publish refused" || return 1
}

REG=quay.io/itsoiref

# --- Task 7: publish -------------------------------------------------------

publish_fixture() { # dir tag
    local run=$1 tag=$2 raw='{"mediaType":"application/vnd.oci.image.index.v1+json"}'
    mkdir -p "$run/images" "$run/charts"
    make_run_dir "$run" "$tag" "$TMP/pub-wt"
    printf 'oci\n' >"$run/images/keepalived.oci.tar"
    printf '%s' "$raw" >"$TMP/pub-raw.json"
    printf '%s' "$raw" | shasum -a 256 | awk '{print "sha256:" $1}'
}

test_publish_conflict_aborts_first() {
    local run="$TMP/pub-conflict" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1 ref out rc
    local actual
    actual=$(publish_fixture "$run" "$tag")
    ref="$REG/dpf-keepalived:$tag"
    jq -n --arg r "$ref" --arg a "$actual" \
        '[{target:"keepalived",name:"dpf-keepalived",ref:$r,archive_sha256:"x",digest:"sha256:deadbeef"}]' \
        >"$run/local-image-inventory.json"
    jq -n --arg r "$ref" --arg raw "$(cat "$TMP/pub-raw.json")" '{($r):$raw}' >"$TMP/pub-state.json"
    : >"$TMP/pub-log"
    out=$(PATH="$ROOT/tests/fake-bin:$PATH" FAKE_SKOPEO_STATE="$TMP/pub-state.json" \
        FAKE_SKOPEO_LOG="$TMP/pub-log" bash "$ROOT/refresh.sh" publish --run-dir "$run" 2>&1)
    rc=$?
    assert_rc 6 "$rc" "conflict rc" || return 1
    case "$out" in *CONFLICT*) ;; *) fail "no CONFLICT: $out"; return 1 ;; esac
    if grep -q 'copy ' "$TMP/pub-log"; then
        fail "copy ran before abort"
        return 1
    fi
}

test_publish_skips_identical() {
    local run="$TMP/pub-same" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1 ref actual
    actual=$(publish_fixture "$run" "$tag")
    ref="$REG/dpf-keepalived:$tag"
    jq -n --arg r "$ref" --arg a "$actual" \
        '[{target:"keepalived",name:"dpf-keepalived",ref:$r,archive_sha256:"x",digest:$a}]' \
        >"$run/local-image-inventory.json"
    jq -n --arg r "$ref" --arg raw "$(cat "$TMP/pub-raw.json")" '{($r):$raw}' >"$TMP/pub-state2.json"
    : >"$TMP/pub-log2"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_SKOPEO_STATE="$TMP/pub-state2.json" \
        FAKE_SKOPEO_LOG="$TMP/pub-log2" bash "$ROOT/refresh.sh" publish --run-dir "$run" >/dev/null 2>&1 || {
        fail "identical publish rc"
        return 1
    }
    if grep -q 'oci-archive:' "$TMP/pub-log2"; then
        fail "identical manifest was copied"
        return 1
    fi
    grep -q 'jsonfix-latest' "$TMP/pub-log2" || { fail "image alias not copied"; return 1; }
}

test_alias_failure_is_warning() {
    local run="$TMP/pub-alias" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1 ref actual out rc alias
    actual=$(publish_fixture "$run" "$tag")
    ref="$REG/dpf-keepalived:$tag"
    jq -n --arg r "$ref" --arg a "$actual" \
        '[{target:"keepalived",name:"dpf-keepalived",ref:$r,archive_sha256:"x",digest:$a}]' \
        >"$run/local-image-inventory.json"
    printf 'chart\n' >"$run/charts/dpf-operator-$tag.tgz"
    local csha
    csha=$(shasum -a 256 "$run/charts/dpf-operator-$tag.tgz" | awk '{print $1}')
    jq -n --arg v "$tag" --arg s "$csha" '[{name:"dpf-operator",version:$v,archive_sha256:$s}]' \
        >"$run/local-chart-inventory.json"
    jq -n --arg r "$ref" --arg raw "$(cat "$TMP/pub-raw.json")" '{($r):$raw}' >"$TMP/pub-state3.json"
    : >"$TMP/pub-log3"
    alias=30.0.0-jsonfix-latest
    out=$(PATH="$ROOT/tests/fake-bin:$PATH" FAKE_SKOPEO_STATE="$TMP/pub-state3.json" \
        FAKE_SKOPEO_LOG="$TMP/pub-log3" FAKE_HELM_CHARTS_DIR="$run/charts" \
        FAKE_HELM_FAIL_VERSION="$alias" bash "$ROOT/refresh.sh" publish --run-dir "$run" 2>&1)
    rc=$?
    assert_rc 0 "$rc" "alias failure rc" || return 1
    case "$out" in *WARN*"chart alias"*) ;; *) fail "no chart alias warning: $out"; return 1 ;; esac
    grep -q 'jsonfix-latest' "$TMP/pub-log3" || { fail "image alias missing"; return 1; }
}

# --- Task 6: verify --------------------------------------------------------

test_verify_images_rejects_wrong_tag() {
    local d="$TMP/vimg" wt="$TMP/vwt"
    mkdir -p "$d" "$wt"
    printf 'module x\n' >"$wt/go.mod"
    jq -n '[{target:"keepalived",name:"dpf-keepalived",ref:"quay.io/itsoiref/dpf-keepalived:v1",archive_sha256:"x",digest:"y"}]' \
        >"$d/local-image-inventory.json"
    python3 "$ROOT/verify-images.py" --run-dir "$d" --worktree "$wt" --tag v2 --preflight \
        >/dev/null 2>"$d/err"
    assert_rc 1 $? "wrong image tag rc" || return 1
    grep -q 'wrong tag' "$d/err" || { fail "wrong tag not reported"; return 1; }
    jq -n '[{target:"keepalived",name:"dpf-keepalived",ref:"quay.io/itsoiref/dpf-keepalived:v2",archive_sha256:"x",digest:"y"}]' \
        >"$d/local-image-inventory.json"
    python3 "$ROOT/verify-images.py" --run-dir "$d" --worktree "$wt" --tag v2 --preflight \
        >"$d/out" 2>&1
    assert_rc 0 $? "matching image tag rc" || return 1
    grep -q '^PASS' "$d/out" || { fail "no PASS from verify-images"; return 1; }
}

test_verify_charts_rejects_wrong_tag() {
    local d="$TMP/vchart" wt="$TMP/vwt2"
    mkdir -p "$d" "$wt"
    jq -n '[{name:"dpf-operator",version:"v1",archive_sha256:"x"}]' >"$d/local-chart-inventory.json"
    python3 "$ROOT/verify-charts.py" --run-dir "$d" --worktree "$wt" --openshift-dpf "$wt" --tag v2 --preflight \
        >/dev/null 2>"$d/err"
    assert_rc 1 $? "wrong chart tag rc" || return 1
    grep -q 'wrong tag' "$d/err" || { fail "wrong chart tag not reported"; return 1; }
    jq -n '[{name:"dpf-operator",version:"v2",archive_sha256:"x"}]' >"$d/local-chart-inventory.json"
    python3 "$ROOT/verify-charts.py" --run-dir "$d" --worktree "$wt" --openshift-dpf "$wt" --tag v2 --preflight \
        >/dev/null 2>&1
    assert_rc 0 $? "matching chart tag rc" || return 1
}

test_verify_stage_skip_seam() {
    local run="$TMP/verify-run" wt="$TMP/verify-wt"
    mkdir -p "$run" "$wt"
    make_run_dir "$run" v30.0.0-main.aaaabbbbcccc.jsonfix.1 "$wt"
    jq --arg b "docker.io/library/golang:1.26.10" '.build_image = $b' "$run/run.json" >"$run/t" && mv "$run/t" "$run/run.json"
    DPF_SKIP_DOCKER_VERIFY=true bash "$ROOT/refresh.sh" verify --run-dir "$run" >/dev/null 2>&1
    assert_rc 0 $? "verify skip rc" || return 1
    assert_eq verify "$(jq -r .stage "$run/run.json")" "verify stage recorded" || return 1
    [ -f "$run/verify-images.exit" ] || { fail "exit file missing"; return 1; }
}

# --- Task 8: pr ------------------------------------------------------------

pr_fixture() { # dir
    local t=$1
    mkdir -p "$t"
    git init -q --bare "$t/origin.git"
    git init -q --bare "$t/upstream.git"
    git init -q -b main "$t/work"
    mkdir -p "$t/work/ci" "$t/work/docs"
    cat >"$t/work/ci/env.defaults" <<'EOF'
# Custom 26.11 development stack (AMD64 hosts); see docs/dpf-26.11-development-stack.md.
DPF_VERSION=${DPF_VERSION:-v26.11.0-main.d83dfab.jsonfix.3}
OTHER_SETTING=1
EOF
    cat >"$t/work/docs/dpf-development-stack.md" <<'EOF'
# DPF development stack

Hand-written prose that must survive.

<!-- BEGIN dpf-refresh:generated -->
old block
<!-- END dpf-refresh:generated -->
EOF
    git -C "$t/work" add -A
    git -C "$t/work" -c user.email=t@t -c user.name=t commit -qm init
    git -C "$t/work" remote add origin "$t/origin.git"
    git -C "$t/work" remote add upstream "$t/upstream.git"
    git -C "$t/work" push -q origin main
    git -C "$t/work" push -q upstream main
    git -C "$t/work" fetch -q upstream
}

pr_run_dir() { # dir
    local run=$1 tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1
    mkdir -p "$run"
    make_run_dir "$run" "$tag" "$TMP/pr-src-wt"
    jq -n --arg r "quay.io/itsoiref/dpf-keepalived:$tag" \
        '[{target:"keepalived",name:"dpf-keepalived",ref:$r,digest:"sha256:aaa",archive_sha256:"x"}]' \
        >"$run/published-image-inventory.json"
    printf '[]\n' >"$run/published-chart-inventory.json"
}

run_pr() { # fixture run [pr_number]
    local t=$1 run=$2 number=${3:-}
    : >"$t/gh.log"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_GH_LOG="$t/gh.log" FAKE_GH_PR_NUMBER="$number" \
        DPF_OPENSHIFT_DPF="$t/work" DPF_WORKTREES_ROOT="$t/wt" DPF_PUSH_REMOTE=origin \
        bash "$ROOT/refresh.sh" pr --run-dir "$run" 2>"$t/err"
}

test_pr_env_rewrite() {
    local t="$TMP/pr-env" run="$TMP/pr-env-run" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1
    pr_fixture "$t"
    pr_run_dir "$run"
    run_pr "$t" "$run" >/dev/null || { fail "pr rc: $(tail -2 "$t/err")"; return 1; }
    local wt
    wt=$(jq -r .pr_worktree "$run/run.json")
    grep -q "DPF_VERSION=\${DPF_VERSION:-$tag}" "$wt/ci/env.defaults" ||
        { fail "DPF_VERSION not rewritten"; return 1; }
    grep -q '^# Custom v30.0.0 development stack' "$wt/ci/env.defaults" ||
        { fail "comment not rewritten"; return 1; }
    grep -q 'docs/dpf-development-stack.md' "$wt/ci/env.defaults" ||
        { fail "doc link missing"; return 1; }
    grep -q 'OTHER_SETTING=1' "$wt/ci/env.defaults" || { fail "unrelated line lost"; return 1; }
}

test_pr_doc_block_replaced() {
    local t="$TMP/pr-doc" run="$TMP/pr-doc-run" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1
    pr_fixture "$t"
    pr_run_dir "$run"
    run_pr "$t" "$run" >/dev/null || { fail "pr rc: $(tail -2 "$t/err")"; return 1; }
    local wt doc
    wt=$(jq -r .pr_worktree "$run/run.json")
    doc="$wt/docs/dpf-development-stack.md"
    grep -q 'Hand-written prose that must survive.' "$doc" || { fail "prose lost"; return 1; }
    if grep -q 'old block' "$doc"; then
        fail "old block survived"
        return 1
    fi
    grep -q "$tag" "$doc" || { fail "tag missing from block"; return 1; }
}

test_pr_updates_existing() {
    local t="$TMP/pr-edit" run="$TMP/pr-edit-run"
    pr_fixture "$t"
    pr_run_dir "$run"
    run_pr "$t" "$run" 42 >/dev/null || { fail "pr rc: $(tail -2 "$t/err")"; return 1; }
    grep -q 'pr edit 42' "$t/gh.log" || { fail "gh pr edit not called: $(cat "$t/gh.log")"; return 1; }
    if grep -q 'pr create' "$t/gh.log"; then
        fail "gh pr create called despite existing PR"
        return 1
    fi
}

test_pr_creates_draft_and_limits_paths() {
    local t="$TMP/pr-create" run="$TMP/pr-create-run" tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1
    pr_fixture "$t"
    pr_run_dir "$run"
    run_pr "$t" "$run" >/dev/null || { fail "pr rc: $(tail -2 "$t/err")"; return 1; }
    grep -q 'pr create' "$t/gh.log" || { fail "gh pr create not called"; return 1; }
    grep -q -- '--draft' "$t/gh.log" || { fail "PR not draft"; return 1; }
    local wt changed count
    wt=$(jq -r .pr_worktree "$run/run.json")
    changed=$(git -C "$wt" show --name-only --format= HEAD)
    count=$(printf '%s\n' "$changed" | grep -c .)
    assert_eq 2 "$count" "exactly two files changed" || return 1
    case "$changed" in
        *"ci/env.defaults"*) ;;
        *) fail "env.defaults not changed"; return 1 ;;
    esac
    git -C "$t/work" branch --list "$(jq -r .branch "$run/run.json")" >/dev/null 2>&1 || true
    git -C "$t/origin.git" rev-parse --verify "refs/heads/dpf/upstream-refresh" >/dev/null 2>&1 ||
        { fail "branch not pushed to origin"; return 1; }
    assert_eq "https://example.test/pr/1" "$(jq -r .pr_url "$run/run.json")" "pr_url recorded" || return 1
}

# --- Task 5: build ---------------------------------------------------------

make_run_dir() { # dir tag worktree
    mkdir -p "$1/images" "$1/charts" "$3"
    printf 'module example.com/test\n\ntoolchain go1.26.10\n' >"$3/go.mod"
    jq -n --arg tag "$2" --arg wt "$3" --arg rd "$1" \
        '{sha:"aaaabbbbccccddddeeeeffff0000111122223333",sha12:"aaaabbbbcccc",
          tag:$tag,prefix:"v30.0.0",n:1,patch_sha256:"x",run_dir:$rd,worktree:$wt,
          result:"ok",stage:"prepare",stages_done:["prepare"],images:[],charts:[],source_commit:""}' \
        >"$1/run.json"
}

test_build_command_and_reuse() {
    local t="$TMP/build" run="$TMP/build-run" wt="$TMP/build-wt" log="$TMP/build-make.log"
    local tag=v30.0.0-main.aaaabbbbcccc.jsonfix.1 n1 n2
    mkdir -p "$run" "$wt"
    make_run_dir "$run" "$tag" "$wt"
    : >"$log"
    # shellcheck disable=SC2046
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_LOG="$log" DPF_SKIP_IMAGE_RESOLVE=true \
        bash "$ROOT/refresh.sh" build --only keepalived --run-dir "$run" >/dev/null 2>&1 || {
        fail "build rc"
        return 1
    }
    grep -q 'docker-build-keepalived' "$log" || { fail "target missing"; return 1; }
    grep -q 'CACHE_ONLY=true' "$log" || { fail "CACHE_ONLY missing"; return 1; }
    grep -q -- '--output=type=oci' "$log" || { fail "oci output missing"; return 1; }
    grep -q "TAG=$tag" "$log" || { fail "tag missing"; return 1; }
    [ -s "$run/images/keepalived.oci.tar" ] || { fail "archive not created"; return 1; }
    assert_eq 1 "$(jq '.images | length' "$run/run.json")" "image inventory" || return 1
    n1=$(wc -l <"$log" | tr -d ' ')
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_LOG="$log" DPF_SKIP_IMAGE_RESOLVE=true \
        bash "$ROOT/refresh.sh" build --only keepalived --run-dir "$run" >/dev/null 2>&1 || {
        fail "second build rc"
        return 1
    }
    n2=$(wc -l <"$log" | tr -d ' ')
    assert_eq "$n1" "$n2" "verified archive reused" || return 1
    printf 'changed\n' >>"$run/images/keepalived.oci.tar"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_LOG="$log" DPF_SKIP_IMAGE_RESOLVE=true \
        bash "$ROOT/refresh.sh" build --only keepalived --run-dir "$run" >/dev/null 2>&1 || {
        fail "third build rc"
        return 1
    }
    if [ "$(wc -l <"$log" | tr -d ' ')" = "$n1" ]; then
        fail "modified archive was not rebuilt"
        return 1
    fi
}

test_build_failure_rc() {
    local run="$TMP/build-fail" wt="$TMP/build-fail-wt" log="$TMP/build-fail.log"
    mkdir -p "$run" "$wt"
    make_run_dir "$run" v30.0.0-main.aaaabbbbcccc.jsonfix.1 "$wt"
    : >"$log"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_LOG="$log" DPF_SKIP_IMAGE_RESOLVE=true \
        FAKE_MAKE_FAIL=docker-build-keepalived \
        bash "$ROOT/refresh.sh" build --only keepalived --run-dir "$run" >/dev/null 2>&1
    assert_rc 4 $? "build failure rc" || return 1
    assert_eq failed "$(jq -r .result "$run/run.json")" "build failure result" || return 1
}

# --- Task 4: check ---------------------------------------------------------

make_git_repo() { # dir
    mkdir -p "$1"
    git -C "$1" init -q -b public-main || return 1
    printf 'one\n' >"$1/file.txt"
    git -C "$1" add file.txt
    git -C "$1" -c user.email=t@t -c user.name=t commit -qm one
}

test_check_skip_and_new() {
    local src="$TMP/check-src" repo="$TMP/check-repo" st="$TMP/check-state.json" out rc sha ph
    make_git_repo "$src" || { fail "init src"; return 1; }
    git clone -q "$src" "$repo" || { fail "clone"; return 1; }
    sha=$(git -C "$src" rev-parse public-main)
    ph=$(dpf_patch_hash "$ROOT/workarounds")
    dpf_state_write "$st" "{\"last_built_sha\":\"$sha\",\"tag\":\"v30.0.0-main.${sha:0:12}.jsonfix.1\",\"n\":1,\"patch_sha256\":\"$ph\",\"result\":\"success\",\"stage\":\"report\"}"
    out=$(DPF_SOURCE_REPO="$repo" DPF_UPSTREAM_REMOTE=origin DPF_UPSTREAM_BRANCH=public-main \
        DPF_STATE_FILE="$st" DPF_SKIP_PREFLIGHT=true bash "$ROOT/refresh.sh" check)
    rc=$?
    assert_rc 0 "$rc" "skip rc" || return 1
    case "$out" in SKIP\ no\ new\ commits:*) ;; *) fail "expected SKIP, got: $out"; return 1 ;; esac
    printf 'two\n' >"$src/file.txt"
    git -C "$src" -c user.email=t@t -c user.name=t commit -qam two
    out=$(DPF_SOURCE_REPO="$repo" DPF_UPSTREAM_REMOTE=origin DPF_UPSTREAM_BRANCH=public-main \
        DPF_STATE_FILE="$st" DPF_SKIP_PREFLIGHT=true bash "$ROOT/refresh.sh" check)
    rc=$?
    assert_rc 0 "$rc" "new rc" || return 1
    case "$out" in NEW\ *) ;; *) fail "expected NEW, got: $out"; return 1 ;; esac
    out=$(DPF_SOURCE_REPO="$TMP/nope" DPF_SKIP_PREFLIGHT=true DPF_STATE_FILE="$st" \
        bash "$ROOT/refresh.sh" check 2>&1)
    rc=$?
    assert_rc 1 "$rc" "error rc" || return 1
    case "$out" in ERROR*) ;; *) fail "expected ERROR, got: $out"; return 1 ;; esac
}

# --- Task 2: prepare / seed-inputs -----------------------------------------

seed_clone() { # prints a fresh shared clone path
    local src="$HOME/work/go/src/github.com/doca-platform"
    [ -d "$src/.git" ] || return 1
    local out="$TMP/repo-$RANDOM-$RANDOM"
    git clone --shared --no-checkout "$src" "$out" >/dev/null 2>"$TMP/repo-clone.err" || {
        cat "$TMP/repo-clone.err" >&2
        return 1
    }
    git -C "$out" remote add upstream "$src" >/dev/null 2>&1 || git -C "$out" remote set-url upstream "$src"
    git -C "$out" fetch -q upstream public-main || { fail "fetch public-main"; return 1; }
    printf '%s\n' "$out"
}

seed_inputs() { # dir
    mkdir -p "$1"
    printf 'doca-installer-bytes\n' >"$1/doca-installer"
    printf 'deployment-tool-bytes\n' >"$1/dpu-deployment-tool"
}

input_hashes() { # dir -> exports H1 H2
    H1=$(shasum -a 256 "$1/doca-installer" | awk '{print $1}')
    H2=$(shasum -a 256 "$1/dpu-deployment-tool" | awk '{print $1}')
}

prepare_env() { # repo tmp
    printf 'DPF_SOURCE_REPO=%s DPF_WORKTREES_ROOT=%s DPF_ARTIFACTS_ROOT=%s DPF_STATE_FILE=%s DPF_INPUTS_DIR=%s DPF_DOCA_INSTALLER_SHA256=%s DPF_DEPLOYMENT_TOOL_SHA256=%s' \
        "$1" "$2/wt" "$2/art" "$2/state.json" "$2/inputs" "$H1" "$H2"
}

test_seed_inputs_hashes() {
    local t="$TMP/seed-in" out="$TMP/inputs"
    seed_inputs "$t"
    input_hashes "$t"
    if ! DPF_INPUTS_DIR="$out" DPF_DOCA_INSTALLER_SHA256="$H1" DPF_DEPLOYMENT_TOOL_SHA256="$H2" \
        bash "$ROOT/refresh.sh" seed-inputs --from "$t" >/dev/null 2>&1; then
        fail "seed-inputs rc"
        return 1
    fi
    assert_eq 2 "$(wc -l <"$out/SHA256SUMS" | tr -d ' ')" "SHA256SUMS lines" || return 1
    if DPF_INPUTS_DIR="$out" DPF_DOCA_INSTALLER_SHA256=deadbeef DPF_DEPLOYMENT_TOOL_SHA256="$H2" \
        bash "$ROOT/refresh.sh" seed-inputs --from "$t" >/dev/null 2>&1; then
        fail "wrong hash should fail"
        return 1
    fi
    return 0
}

test_prepare_applies_cleanly() {
    local repo t run wt
    repo=$(seed_clone) || { echo "SKIP prepare: no local doca-platform clone" >&2; return 0; }
    t="$TMP/prep-ok"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    # shellcheck disable=SC2046
    if ! run=$(env DPF_SKIP_RELEASE_PREP=true $(prepare_env "$repo" "$t") bash "$ROOT/refresh.sh" prepare --sha d83dfab90 2>"$t/err"); then
        fail "prepare rc: $(tail -2 "$t/err")"
        return 1
    fi
    [ -f "$run/run.json" ] || { fail "no run.json"; return 1; }
    wt=$(jq -r .worktree "$run/run.json")
    grep -q 'doca-installer.before-jsonfix' "$wt/Dockerfile.hostdriver" || { fail "Dockerfile overlay missing"; return 1; }
    grep -q 'mlxconfig' "$wt/internal/provisioning/hostagent/util/dpu_mode.go" || { fail "fallback missing"; return 1; }
    assert_eq "$H1" "$(shasum -a 256 "$wt/hostdriver-jsonfix/doca-installer" | awk '{print $1}')" "installer copied" || return 1
    git -C "$wt" log -1 --format=%s | grep -q 'jsonfix workarounds' || { fail "workaround commit missing"; return 1; }
}

test_prepare_conflict_rc() {
    local repo t run rc
    repo=$(seed_clone) || { echo "SKIP prepare: no local doca-platform clone" >&2; return 0; }
    t="$TMP/prep-conflict"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    git -C "$repo" checkout -q -B public-main d83dfab90 2>/dev/null || { fail "checkout"; return 1; }
    printf 'echo changed\n' >"$repo/Dockerfile.hostdriver"
    git -C "$repo" -c user.email=t@t -c user.name=t commit -qam "changed" || { fail "commit"; return 1; }
    local sha
    sha=$(git -C "$repo" rev-parse HEAD)
    # shellcheck disable=SC2046
    env DPF_SKIP_RELEASE_PREP=true $(prepare_env "$repo" "$t") bash "$ROOT/refresh.sh" prepare --sha "$sha" >/dev/null 2>&1
    rc=$?
    assert_rc 2 "$rc" "conflict rc" || return 1
    run=$(ls -d "$t"/art/dpf-daily-* 2>/dev/null | head -1)
    assert_eq needs-adaptation "$(jq -r .result "$run/run.json")" "conflict result" || return 1
}

test_prepare_pins_sha() {
    local repo t run wt sha0
    repo=$(seed_clone) || { echo "SKIP prepare: no local doca-platform clone" >&2; return 0; }
    t="$TMP/prep-pin"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    sha0=$(git -C "$repo" rev-parse d83dfab90)
    git -C "$repo" checkout -q -B public-main "$sha0" 2>/dev/null || { fail "checkout"; return 1; }
    printf 'advance\n' >"$repo/ADVANCE"
    git -C "$repo" add ADVANCE
    git -C "$repo" -c user.email=t@t -c user.name=t commit -qm "advance" || { fail "commit"; return 1; }
    # shellcheck disable=SC2046
    if ! run=$(env DPF_SKIP_RELEASE_PREP=true $(prepare_env "$repo" "$t") bash "$ROOT/refresh.sh" prepare --sha "$sha0" 2>/dev/null); then
        fail "prepare rc"
        return 1
    fi
    wt=$(jq -r .worktree "$run/run.json")
    assert_eq "$sha0" "$(git -C "$wt" rev-parse HEAD^)" "worktree based on requested sha" || return 1
    assert_eq "$sha0" "$(jq -r .sha "$run/run.json")" "run.json sha" || return 1
}

# --- Task 3: release prep --------------------------------------------------

prepare_with_fake_make() { # repo tmp [extra_file]
    local repo=$1 t=$2 extra=${3:-} run rc
    # shellcheck disable=SC2046
    run=$(PATH="$ROOT/tests/fake-bin:$PATH" FAKE_MAKE_EXTRA="$extra" \
        env $(prepare_env "$repo" "$t") bash "$ROOT/refresh.sh" prepare --sha d83dfab90 2>"$t/err")
    rc=$?
    printf '%s\n' "$run"
    return "$rc"
}

test_release_prep_allowlist() {
    local repo t run wt tag old_tag
    repo=$(seed_clone) || { echo "SKIP release-prep: no local doca-platform clone" >&2; return 0; }
    t="$TMP/rel-ok"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    run=$(prepare_with_fake_make "$repo" "$t")
    [ -n "$run" ] || { fail "prepare rc: $(tail -2 "$t/err")"; return 1; }
    wt=$(jq -r .worktree "$run/run.json")
    tag=$(jq -r .tag "$run/run.json")
    old_tag=v26.11.0-main.d83dfab.jsonfix.3
    grep -q "$tag" "$wt/internal/release/manifests/defaults.yaml" || { fail "defaults not tagged"; return 1; }
    grep -q "$tag" "$wt/hostdriver-jsonfix/README.md" || { fail "README not retagged"; return 1; }
    if grep -q "$old_tag" "$wt/hostdriver-jsonfix/README.md"; then
        fail "old tag still in README"
        return 1
    fi
    assert_eq "$(git -C "$wt" rev-parse HEAD)" "$(jq -r .source_commit "$run/run.json")" "source_commit recorded" || return 1
    local changed
    changed=$(git -C "$wt" diff --name-only HEAD^)
    case "$changed" in
        *unexpected*) fail "unexpected file committed"; return 1 ;;
    esac
    assert_eq 2 "$(printf '%s\n' "$changed" | wc -l | tr -d ' ')" "two allowlisted files changed" || return 1
    git -C "$wt" log -1 --format=%s | grep -q "^build: prepare $tag from public-main" || { fail "release-prep commit message"; return 1; }
}

test_release_prep_rejects_extra_files() {
    local repo t run rc
    repo=$(seed_clone) || { echo "SKIP release-prep: no local doca-platform clone" >&2; return 0; }
    t="$TMP/rel-bad"
    mkdir -p "$t"
    seed_inputs "$t/inputs"
    input_hashes "$t/inputs"
    set +e
    run=$(prepare_with_fake_make "$repo" "$t" "unexpected.txt")
    rc=$?
    set -e
    assert_rc 3 "$rc" "extra file rc" || return 1
    local dir wt
    dir=$(ls -d "$t"/art/dpf-daily-* 2>/dev/null | head -1)
    assert_eq failed "$(jq -r .result "$dir/run.json")" "extra file result" || return 1
    wt=$(jq -r .worktree "$dir/run.json")
    git -C "$wt" log -1 --format=%s | grep -q 'apply jsonfix workarounds' || { fail "release-prep committed on failure"; return 1; }
}

run_test test_train_prefix
run_test test_train_prefix_none
run_test test_compute_tag
run_test test_next_n
run_test test_should_skip
run_test test_patch_hash_order_independent
run_test test_help
run_test test_state_write_atomic
run_test test_seed_inputs_hashes
run_test test_prepare_applies_cleanly
run_test test_prepare_conflict_rc
run_test test_prepare_pins_sha
run_test test_release_prep_allowlist
run_test test_release_prep_rejects_extra_files
run_test test_check_skip_and_new
run_test test_build_command_and_reuse
run_test test_build_failure_rc
run_test test_verify_images_rejects_wrong_tag
run_test test_verify_charts_rejects_wrong_tag
run_test test_verify_stage_skip_seam
run_test test_publish_conflict_aborts_first
run_test test_publish_skips_identical
run_test test_alias_failure_is_warning
run_test test_pr_env_rewrite
run_test test_pr_doc_block_replaced
run_test test_pr_updates_existing
test_pr_carries_adapted_patches() {
    local t="$TMP/pr-patch" run="$TMP/pr-patch-run" wt changed count
    pr_fixture "$t"
    pr_run_dir "$run"
    mkdir -p "$run/patches"
    printf 'adapted\n' >"$run/patches/0001-hostdriver-jsonfix-overlay.patch"
    : >"$t/gh.log"
    PATH="$ROOT/tests/fake-bin:$PATH" FAKE_GH_LOG="$t/gh.log" \
        DPF_OPENSHIFT_DPF="$t/work" DPF_WORKTREES_ROOT="$t/wt" DPF_PUSH_REMOTE=origin \
        bash "$ROOT/refresh.sh" pr --run-dir "$run" --patches "$run/patches" >/dev/null 2>"$t/err" || {
        fail "pr rc: $(tail -2 "$t/err")"
        return 1
    }
    wt=$(jq -r .pr_worktree "$run/run.json")
    changed=$(git -C "$wt" show --name-only --format= HEAD)
    count=$(printf '%s\n' "$changed" | grep -c .)
    assert_eq 3 "$count" "pin, doc and patch changed" || return 1
}

run_test test_pr_carries_adapted_patches
run_test test_pr_creates_draft_and_limits_paths
run_test test_lock_busy_and_stale
run_test test_cleanup_keeps_metadata
run_test test_failure_writes_consecutive_failures
run_test test_dry_run_stops_after_verify
run_test test_run_is_idempotent
run_test test_run_records_failure_in_state
run_test test_prepare_uses_patches_dir
run_test test_publish_refuses_unverified

printf '\n%d passed, %d failed\n' "$PASSES" "$FAILS"
[ "$FAILS" -eq 0 ]
