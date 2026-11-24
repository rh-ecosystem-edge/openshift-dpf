#!/usr/bin/env bash
# DPF upstream refresh orchestrator. See README.md in this directory.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$HERE/config.env"
# shellcheck source=/dev/null
. "$HERE/lib.sh"

usage() {
    cat <<'EOF'
Usage: refresh.sh <subcommand> [flags]

Subcommands:
  seed-inputs --from DIR   Seed the hostdriver overlay executables and verify hashes
  check                    Report whether upstream public-main has a new commit
  prepare [--sha SHA]      Create the patched source worktree and release-prep commit
  build [--only TARGETS]   Build 7 images and 3 charts into the run directory
  verify                   Run tests, smokes, chart renders and the airgap BOM check
  publish                  Preflight, push immutable tags and move the aliases
  pr [--body FILE]         Update the pin/docs, push the branch and maintain one draft PR
  report                   Write the state file and print the summary
  run [--dry-run]          Run check through report (or stop after verify in dry-run)
  cleanup                  Remove published archives and prune old runs
  help                     Show this help
EOF
}

cmd() {
    local name=$1
    shift
    if declare -F "cmd_${name//-/_}" >/dev/null 2>&1; then
        "cmd_${name//-/_}" "$@"
    else
        dpf_die "subcommand not implemented yet: $name"
    fi
}

dpf_write_run_json() { # run_dir sha sha12 tag prefix n patch_hash worktree result stage [source_commit]
    local json
    json=$(jq -n \
        --arg sha "$2" --arg sha12 "$3" --arg tag "$4" --arg prefix "$5" \
        --argjson n "$6" --arg patch "$7" --arg run_dir "$1" --arg worktree "$8" \
        --arg result "$9" --arg stage "${10}" --arg source "${11:-}" \
        '{sha:$sha, sha12:$sha12, tag:$tag, prefix:$prefix, n:$n,
          patch_sha256:$patch, run_dir:$run_dir, worktree:$worktree,
          result:$result, stage:$stage, source_commit:$source,
          stages_done:(if $result == "ok" then [$stage] else [] end),
          images:[], charts:[]}')
    dpf_state_write "$1/run.json" "$json"
}

dpf_release_candidates() { # worktree
    local wt=$1
    printf '%s\n' \
        internal/release/manifests/defaults.yaml \
        dpuservices/storage/chart/values.yaml \
        dpuservices/storage/chart/README.md \
        hostdriver-jsonfix/README.md
    if [ -d "$wt/deploy/charts" ]; then
        ( cd "$wt" && find deploy/charts -type f \( -name values.yaml -o -name README.md \) )
    fi
}

dpf_release_allowed() { # relative path
    case "$1" in
        internal/release/manifests/defaults.yaml | \
            dpuservices/storage/chart/values.yaml | \
            dpuservices/storage/chart/README.md | \
            hostdriver-jsonfix/README.md) return 0 ;;
        deploy/charts/*/values.yaml | deploy/charts/*/README.md) return 0 ;;
    esac
    return 1
}

dpf_release_prep() { # worktree run_dir tag sha12
    local wt=$1 run_dir=$2 tag=$3 sha12=$4 old_tag rel changed bad=0
    if ! ( cd "$wt" && make -j1 \
        REGISTRY="$DPF_REGISTRY" UPSTREAM_REGISTRY="$DPF_REGISTRY" \
        HELM_REGISTRY="$DPF_HELM_REGISTRY" UPSTREAM_HELM_REGISTRY="$DPF_HELM_REGISTRY" \
        TAG="$tag" generate ) >"$run_dir/generate.log" 2>&1; then
        dpf_log ERROR "release-prep: make generate failed; see $run_dir/generate.log"
        return 3
    fi
    old_tag=$(
        cd "$wt" || exit 1
        for rel in $(dpf_release_candidates "$wt"); do
            [ -f "$rel" ] || continue
            grep -hoE 'v[0-9]+\.[0-9]+\.[0-9]+-main\.[0-9a-f]{7,12}\.jsonfix\.[0-9]+' "$rel" || true
        done | grep -v "^${tag}$" | sort | uniq -c | sort -rn | awk 'NR==1 { print $2 }'
    )
    if [ -n "$old_tag" ] && [ "$old_tag" != "$tag" ]; then
        (
            cd "$wt" || exit 1
            for rel in $(dpf_release_candidates "$wt"); do
                [ -f "$rel" ] || continue
                perl -pi -e "s/\Q$old_tag\E/$tag/g" "$rel"
            done
        )
    fi
    changed=$(
        {
            git -C "$wt" diff --name-only HEAD
            git -C "$wt" ls-files --others --exclude-standard
        } | sort -u
    )
    for rel in $changed; do
        if ! dpf_release_allowed "$rel"; then
            bad=1
            dpf_log ERROR "release-prep: unexpected change: $rel"
        fi
    done
    if [ "$bad" = 1 ]; then
        git -C "$wt" checkout -- . 2>/dev/null || true
        git -C "$wt" clean -fdq
        return 3
    fi
    git -C "$wt" add -A
    if ! git -C "$wt" -c commit.gpgsign=false commit -q --no-gpg-sign \
        -m "build: prepare $tag from public-main $sha12"; then
        dpf_log ERROR "release-prep: nothing to commit or commit failed"
        return 3
    fi
    return 0
}

cmd_check() {
    local sha old ph out
    dpf_require_cmd git jq
    if [ "${DPF_SKIP_PREFLIGHT:-false}" != true ]; then
        if ! dpf_preflight; then
            printf 'ERROR preflight failed\n'
            return 1
        fi
    fi
    if [ ! -d "$DPF_SOURCE_REPO/.git" ]; then
        printf 'ERROR %s is not a git repository\n' "$DPF_SOURCE_REPO"
        return 1
    fi
    if ! git -C "$DPF_SOURCE_REPO" fetch -q "$DPF_UPSTREAM_REMOTE" "$DPF_UPSTREAM_BRANCH" >/dev/null 2>&1; then
        printf 'ERROR cannot fetch %s/%s\n' "$DPF_UPSTREAM_REMOTE" "$DPF_UPSTREAM_BRANCH"
        return 1
    fi
    sha=$(git -C "$DPF_SOURCE_REPO" rev-parse FETCH_HEAD)
    ph=$(dpf_patch_hash "$HERE/workarounds")
    if out=$(dpf_should_skip "$DPF_STATE_FILE" "$sha" "$ph"); then
        printf '%s\n' "$out"
        return 0
    fi
    old=$(dpf_state_get "$DPF_STATE_FILE" last_built_sha)
    if [ -n "$old" ]; then
        old=${old:0:12}
    else
        old=none
    fi
    printf 'NEW %s (previous %s)\n' "${sha:0:12}" "$old"
}

cmd_seed_inputs() {
    local from=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --from) from=${2:-}; shift 2 ;;
            *) dpf_die "seed-inputs: unknown flag $1" ;;
        esac
    done
    [ -n "$from" ] || dpf_die "seed-inputs: --from DIR is required"
    [ -f "$from/doca-installer" ] || dpf_die "seed-inputs: missing $from/doca-installer"
    [ -f "$from/dpu-deployment-tool" ] || dpf_die "seed-inputs: missing $from/dpu-deployment-tool"
    mkdir -p "$DPF_INPUTS_DIR"
    cp -p "$from/doca-installer" "$DPF_INPUTS_DIR/doca-installer"
    cp -p "$from/dpu-deployment-tool" "$DPF_INPUTS_DIR/dpu-deployment-tool"
    local h1 h2
    h1=$(shasum -a 256 "$DPF_INPUTS_DIR/doca-installer" | awk '{print $1}')
    h2=$(shasum -a 256 "$DPF_INPUTS_DIR/dpu-deployment-tool" | awk '{print $1}')
    if [ "$h1" != "$DPF_DOCA_INSTALLER_SHA256" ] || [ "$h2" != "$DPF_DEPLOYMENT_TOOL_SHA256" ]; then
        rm -f "$DPF_INPUTS_DIR/doca-installer" "$DPF_INPUTS_DIR/dpu-deployment-tool" "$DPF_INPUTS_DIR/SHA256SUMS"
        dpf_die "seed-inputs: hash mismatch (doca-installer=$h1 tool=$h2)"
    fi
    (
        cd "$DPF_INPUTS_DIR" || exit 1
        shasum -a 256 doca-installer dpu-deployment-tool >SHA256SUMS
    )
    dpf_log INFO "seeded $DPF_INPUTS_DIR"
}

cmd_prepare() {
    local sha="" rebuild=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --sha) sha=${2:-}; shift 2 ;;
            --rebuild) rebuild=1; shift ;;
            *) dpf_die "prepare: unknown flag $1" ;;
        esac
    done
    dpf_require_cmd git jq shasum
    [ -d "$DPF_SOURCE_REPO/.git" ] || dpf_die "prepare: $DPF_SOURCE_REPO is not a git repository"
    git -C "$DPF_SOURCE_REPO" fetch -q "$DPF_UPSTREAM_REMOTE" "$DPF_UPSTREAM_BRANCH" >/dev/null 2>&1 ||
        dpf_die "prepare: fetch of $DPF_UPSTREAM_REMOTE/$DPF_UPSTREAM_BRANCH failed"
    [ -n "$sha" ] || sha=$(git -C "$DPF_SOURCE_REPO" rev-parse FETCH_HEAD)
    git -C "$DPF_SOURCE_REPO" cat-file -e "${sha}^{commit}" 2>/dev/null ||
        dpf_die "prepare: unknown commit $sha"

    local sha12 patch_hash prefix previous_tag n tag run_dir worktree branch
    sha12=${sha:0:12}
    patch_hash=$(dpf_patch_hash "$HERE/workarounds")
    [ -n "$patch_hash" ] || dpf_die "prepare: no workaround patches found"
    n=$(dpf_next_n "$DPF_STATE_FILE" "$sha" "$patch_hash" "$rebuild")
    prefix=$(git -C "$DPF_SOURCE_REPO" ls-remote --tags "$DPF_UPSTREAM_REMOTE" 2>/dev/null | dpf_train_prefix)
    if [ -z "$prefix" ]; then
        previous_tag=$(dpf_state_get "$DPF_STATE_FILE" tag)
        prefix=$(printf '%s\n' "$previous_tag" |
            sed -n 's/^\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)-main\..*/\1/p')
        [ -n "$prefix" ] || dpf_die "prepare: cannot resolve the train prefix"
    fi
    tag=$(dpf_compute_tag "$prefix" "$sha12" "$n")
    run_dir="$DPF_ARTIFACTS_ROOT/dpf-daily-$sha12-jsonfix.$n"
    worktree="$DPF_WORKTREES_ROOT/dpf-daily-$sha12"
    branch="build/dpf-daily-$sha12"
    mkdir -p "$run_dir" "$DPF_WORKTREES_ROOT"

    if [ -e "$worktree" ] && ! git -C "$worktree" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        rm -rf "$worktree"
    fi
    if [ -d "$worktree" ]; then
        git -C "$worktree" reset --hard -q && git -C "$worktree" clean -fdq
        git -C "$worktree" checkout -q --detach "$sha"
    elif git -C "$DPF_SOURCE_REPO" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$DPF_SOURCE_REPO" worktree add -q "$worktree" "$branch" >/dev/null 2>&1 ||
            dpf_die "prepare: cannot add worktree $worktree"
        git -C "$worktree" reset --hard -q "$sha" && git -C "$worktree" clean -fdq
    else
        git -C "$DPF_SOURCE_REPO" worktree add -q -b "$branch" "$worktree" "$sha" >/dev/null 2>&1 ||
            dpf_die "prepare: cannot create worktree $worktree"
    fi

    local p
    for p in "$HERE"/workarounds/*.patch; do
        if ! git -C "$worktree" apply --3way "$p" >/dev/null 2>&1; then
            git -C "$worktree" reset --hard -q "$sha" && git -C "$worktree" clean -fdq
            dpf_write_run_json "$run_dir" "$sha" "$sha12" "$tag" "$prefix" "$n" "$patch_hash" \
                "$worktree" needs-adaptation prepare
            dpf_log ERROR "prepare: patch conflict in $(basename "$p"); worktree kept at $worktree"
            exit 2
        fi
    done

    mkdir -p "$worktree/hostdriver-jsonfix"
    cp -p "$DPF_INPUTS_DIR/doca-installer" "$worktree/hostdriver-jsonfix/doca-installer" 2>/dev/null ||
        dpf_die "prepare: missing inputs; run seed-inputs first"
    cp -p "$DPF_INPUTS_DIR/dpu-deployment-tool" "$worktree/hostdriver-jsonfix/dpu-deployment-tool" 2>/dev/null ||
        dpf_die "prepare: missing inputs; run seed-inputs first"
    local h1 h2
    h1=$(shasum -a 256 "$worktree/hostdriver-jsonfix/doca-installer" | awk '{print $1}')
    h2=$(shasum -a 256 "$worktree/hostdriver-jsonfix/dpu-deployment-tool" | awk '{print $1}')
    [ "$h1" = "$DPF_DOCA_INSTALLER_SHA256" ] || dpf_die "prepare: doca-installer hash mismatch ($h1)"
    [ "$h2" = "$DPF_DEPLOYMENT_TOOL_SHA256" ] || dpf_die "prepare: dpu-deployment-tool hash mismatch ($h2)"

    git -C "$worktree" add -A
    git -C "$worktree" -c commit.gpgsign=false commit -q --no-gpg-sign \
        -m "build: apply jsonfix workarounds to public-main $sha12" ||
        dpf_die "prepare: cannot commit the workaround changes"

    if [ "${DPF_SKIP_RELEASE_PREP:-false}" != true ]; then
        if ! dpf_release_prep "$worktree" "$run_dir" "$tag" "$sha12"; then
            dpf_write_run_json "$run_dir" "$sha" "$sha12" "$tag" "$prefix" "$n" "$patch_hash" \
                "$worktree" failed release-prep
            dpf_log ERROR "prepare: release preparation failed"
            exit 3
        fi
    fi

    dpf_write_run_json "$run_dir" "$sha" "$sha12" "$tag" "$prefix" "$n" "$patch_hash" \
        "$worktree" ok prepare "$(git -C "$worktree" rev-parse HEAD)"
    printf '%s\n' "$run_dir"
}

main() {
    local sub=${1:-help}
    [ "$#" -gt 0 ] && shift
    case "$sub" in
        help | --help | -h) usage ;;
        seed-inputs | check | prepare | build | verify | publish | pr | report | run | dry-run | cleanup)
            cmd "$sub" "$@" ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
