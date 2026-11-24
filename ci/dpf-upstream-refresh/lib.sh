#!/usr/bin/env bash
# Shared helpers for the DPF upstream refresh workflow.
# Intentionally does not set shell options: the caller owns them.

dpf_log() {
    local level=$1
    shift
    if [ "$level" = DEBUG ] && [ "${DPF_DEBUG:-false}" != true ]; then
        return 0
    fi
    printf '[%s] %s\n' "$level" "$*" >&2
}

dpf_die() {
    dpf_log ERROR "$*"
    exit 1
}

dpf_require_cmd() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || dpf_die "required command not found: $c"
    done
}

dpf_state_read() { # file
    if [ -f "$1" ]; then
        cat "$1"
    else
        printf '{}\n'
    fi
}

dpf_state_write() { # file json
    local file=$1 json=$2 dir tmp
    dir=$(dirname "$file")
    mkdir -p "$dir"
    tmp="$file.tmp.$$"
    printf '%s\n' "$json" >"$tmp"
    mv "$tmp" "$file"
}

dpf_state_get() { # file key
    local file=$1 key=$2
    if [ ! -f "$file" ]; then
        printf '\n'
        return 0
    fi
    jq -r --arg k "$key" 'if .[$k] == null then "" else .[$k] end' "$file" 2>/dev/null || printf '\n'
}

dpf_patch_hash() { # patch_dir
    local dir=$1 f
    if [ ! -d "$dir" ]; then
        printf '\n'
        return 0
    fi
    for f in "$dir"/*.patch; do
        [ -e "$f" ] || continue
        printf '%s\t%s\n' "$(basename "$f")" "$(shasum -a 256 "$f" | awk '{print $1}')"
    done | LC_ALL=C sort | shasum -a 256 | awk '{print $1}'
}

dpf_train_prefix() { # reads "refs/tags/vX.Y.Z-latest-stable" lines on stdin
    sed -n 's#^.*refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*-latest-stable\)$#\1#p' \
        | sed 's/-latest-stable$//' \
        | sed 's/^v//' \
        | awk -F. '{ printf "%06d %06d %06d %s\n", $1, $2, $3, $0 }' \
        | LC_ALL=C sort -u \
        | tail -1 \
        | awk '{ print "v" $4 }'
}

dpf_compute_tag() { # prefix sha12 n
    printf '%s-main.%s.jsonfix.%s\n' "$1" "$2" "$3"
}

dpf_next_n() { # state_file sha patch_hash [force_n]
    local file=$1 sha=$2 patch=$3 force=${4:-0} ssha spatch n
    ssha=$(dpf_state_get "$file" last_built_sha)
    spatch=$(dpf_state_get "$file" patch_sha256)
    n=$(dpf_state_get "$file" n)
    if [ -z "$n" ] || [ "$ssha" != "$sha" ]; then
        printf '1\n'
        return 0
    fi
    if [ "$force" = 1 ] || [ "$spatch" != "$patch" ]; then
        printf '%s\n' "$((n + 1))"
        return 0
    fi
    printf '%s\n' "$n"
}

dpf_should_skip() { # state_file sha patch_hash
    local file=$1 sha=$2 patch=$3 ssha spatch result stage tag
    ssha=$(dpf_state_get "$file" last_built_sha)
    spatch=$(dpf_state_get "$file" patch_sha256)
    result=$(dpf_state_get "$file" result)
    stage=$(dpf_state_get "$file" stage)
    tag=$(dpf_state_get "$file" tag)
    if [ "$ssha" = "$sha" ] && [ "$spatch" = "$patch" ] &&
        [ "$result" = success ] && [ "$stage" = report ]; then
        printf 'SKIP no new commits: %s already built as %s\n' "${sha:0:12}" "$tag"
        return 0
    fi
    printf 'RUN needed: sha=%s state_sha=%s result=%s stage=%s patch_match=%s\n' \
        "${sha:0:12}" "${ssha:0:12}" "${result:-none}" "${stage:-none}" \
        "$([ "$spatch" = "$patch" ] && echo yes || echo no)"
    return 1
}

dpf_lock_dir() {
    printf '%s/state/.lock\n' "$DPF_RUN_ROOT"
}

dpf_lock_acquire() {
    local lock pid
    lock=$(dpf_lock_dir)
    mkdir -p "$(dirname "$lock")"
    if mkdir "$lock" 2>/dev/null; then
        printf '%s\n' "$$" >"$lock/pid"
        return 0
    fi
    pid=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    rm -rf "$lock"
    mkdir "$lock" 2>/dev/null || return 1
    printf '%s\n' "$$" >"$lock/pid"
    return 0
}

dpf_lock_release() {
    rm -rf "$(dpf_lock_dir)"
}

dpf_preflight() {
    local free_gb
    dpf_require_cmd docker skopeo helm gh jq python3
    if ! docker info >/dev/null 2>&1; then
        dpf_log ERROR "docker daemon is not reachable"
        return 1
    fi
    free_gb=$(df -Pk "$HOME" | awk 'NR==2 { print int($4 / 1024 / 1024) }')
    if [ "${free_gb:-0}" -lt "${DPF_MIN_FREE_GB:-20}" ]; then
        dpf_log ERROR "only ${free_gb:-0} GB free; need ${DPF_MIN_FREE_GB:-20} GB"
        return 1
    fi
    if ! jq -e '.auths["quay.io"]' "$HOME/.config/containers/auth.json" >/dev/null 2>&1; then
        dpf_log ERROR "no quay.io credential in ~/.config/containers/auth.json"
        return 1
    fi
    return 0
}
