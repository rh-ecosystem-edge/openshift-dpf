#!/usr/bin/env bash
# DPF upstream refresh orchestrator. See README.md in this directory.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REFRESH="$HERE/refresh.sh"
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
    local wt=$1 run_dir=$2 tag=$3 sha12=$4 old_tag rel changed bad=0 cdate
    cdate=$(git -C "$wt" show -s --format=%cI HEAD)
    export GIT_AUTHOR_DATE="$cdate" GIT_COMMITTER_DATE="$cdate"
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
    sha=$(git -C "$DPF_SOURCE_REPO" rev-parse \
        "refs/remotes/$DPF_UPSTREAM_REMOTE/$DPF_UPSTREAM_BRANCH")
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

dpf_image_name() {
    case "$1" in
        keepalived) printf 'dpf-keepalived\n' ;;
        cni-installer) printf 'dpf-cni-installer\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

dpf_latest_run_dir() {
    local d
    # shellcheck disable=SC2045
    for d in $(ls -1dt "$DPF_ARTIFACTS_ROOT"/dpf-daily-* 2>/dev/null); do
        if [ -f "$d/run.json" ]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

dpf_upstream_sha() {
    git -C "$DPF_SOURCE_REPO" rev-parse \
        "refs/remotes/$DPF_UPSTREAM_REMOTE/$DPF_UPSTREAM_BRANCH" 2>/dev/null
}

dpf_find_run_for_sha() { # sha
    local sha=$1 d
    # shellcheck disable=SC2045
    for d in $(ls -1dt "$DPF_ARTIFACTS_ROOT"/dpf-daily-* 2>/dev/null); do
        [ -f "$d/run.json" ] || continue
        if [ "$(jq -r .sha "$d/run.json" 2>/dev/null)" = "$sha" ]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

dpf_patches_from_rolling() {
    local tmp="$DPF_RUN_ROOT/state/rolling-patches" dir
    git -C "$DPF_OPENSHIFT_DPF" fetch -q origin "$DPF_PR_BRANCH" 2>/dev/null || return 1
    git -C "$DPF_OPENSHIFT_DPF" rev-parse --verify "refs/remotes/origin/$DPF_PR_BRANCH" >/dev/null 2>&1 || return 1
    rm -rf "$tmp"
    mkdir -p "$tmp"
    git -C "$DPF_OPENSHIFT_DPF" archive "refs/remotes/origin/$DPF_PR_BRANCH" \
        ci/dpf-upstream-refresh/workarounds 2>/dev/null | tar -x -C "$tmp" 2>/dev/null || return 1
    dir="$tmp/ci/dpf-upstream-refresh/workarounds"
    [ -d "$dir" ] || return 1
    [ "$(dpf_patch_hash "$dir")" != "$(dpf_patch_hash "$HERE/workarounds")" ] || return 1
    printf '%s\n' "$dir"
}

dpf_fail_run() { # run_dir stage
    jq --arg s "$2" '.result = "failed" | .stage = $s' "$1/run.json" >"$1/run.json.tmp" &&
        mv "$1/run.json.tmp" "$1/run.json"
}

dpf_build_image() { # worktree
    local wt=$1 ver digest
    ver=$(sed -n 's/^toolchain go\([0-9][0-9.]*\)$/\1/p' "$wt/go.mod" | head -1)
    [ -n "$ver" ] || ver=$(sed -n 's/^go \([0-9][0-9.]*\)$/\1/p' "$wt/go.mod" | head -1)
    [ -n "$ver" ] || return 1
    if [ "${DPF_SKIP_IMAGE_RESOLVE:-false}" = true ]; then
        printf 'docker.io/library/golang:%s\n' "$ver"
        return 0
    fi
    digest=$(docker buildx imagetools inspect --format '{{json .Manifest}}' \
        "docker.io/library/golang:$ver" 2>/dev/null | jq -r '.digest // empty')
    [ -n "$digest" ] || return 1
    printf 'docker.io/library/golang:%s@%s\n' "$ver" "$digest"
}

dpf_archive_verified() { # run_dir target archive
    local expected actual sidecar="$1/images/$2.sha256"
    [ -s "$3" ] || return 1
    actual=$(shasum -a 256 "$3" | awk '{print $1}')
    if [ -f "$sidecar" ] && [ "$(cat "$sidecar")" = "$actual" ]; then
        return 0
    fi
    [ -f "$1/local-image-inventory.json" ] || return 1
    expected=$(jq -r --arg t "$2" '.[] | select(.target == $t) | .archive_sha256' \
        "$1/local-image-inventory.json" 2>/dev/null)
    [ -n "$expected" ] || return 1
    [ "$expected" = "$actual" ]
}

dpf_charts_verified() { # run_dir
    local f expected actual
    [ -s "$1/local-chart-inventory.json" ] || return 1
    jq -e 'length > 0' "$1/local-chart-inventory.json" >/dev/null 2>&1 || return 1
    while IFS= read -r f; do
        expected=$(printf '%s' "$f" | jq -r .archive_sha256)
        actual=$(shasum -a 256 "$1/charts/$(printf '%s' "$f" | jq -r .name)-$(printf '%s' "$f" | jq -r .version).tgz" 2>/dev/null | awk '{print $1}')
        [ -n "$actual" ] && [ "$expected" = "$actual" ] || return 1
    done <<EOF
$(jq -c '.[]' "$1/local-chart-inventory.json")
EOF
    return 0
}

cmd_build() {
    local run_dir="" only="" target date build_image a sha name digest ref base
    local -a arch
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            --only) only=${2:-}; shift 2 ;;
            *) dpf_die "build: unknown flag $1" ;;
        esac
    done
    [ -n "$run_dir" ] || run_dir=$(dpf_latest_run_dir) || dpf_die "build: no run directory"
    [ -f "$run_dir/run.json" ] || dpf_die "build: $run_dir/run.json is missing"
    local wt tag
    wt=$(jq -r .worktree "$run_dir/run.json")
    tag=$(jq -r .tag "$run_dir/run.json")
    [ -d "$wt" ] || dpf_die "build: worktree $wt is missing"
    date=$(git -C "$wt" show -s --format=%cI HEAD 2>/dev/null) || date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if ! build_image=$(dpf_build_image "$wt"); then
        dpf_fail_run "$run_dir" build
        dpf_log ERROR "build: cannot resolve the golang build image from go.mod"
        exit 4
    fi
    mkdir -p "$run_dir/images" "$run_dir/charts"
    local targets="hostdriver dpf-system storage-system storage-host bfb-registry keepalived cni-installer"
    [ -n "$only" ] && targets=$only
    for target in $targets; do
        a="$run_dir/images/$target.oci.tar"
        if dpf_archive_verified "$run_dir" "$target" "$a"; then
            dpf_log INFO "build: reusing verified $target archive"
            continue
        fi
        rm -f "$a" "$run_dir/$target-build-metadata.json"
        case "$target" in
            hostdriver) arch=("DPF_SYSTEM_ARCH=amd64") ;;
            cni-installer) arch=("ARCH=arm64" "DPF_SYSTEM_ARCH=arm64") ;;
            *) arch=("DPF_SYSTEM_ARCH=amd64 arm64") ;;
        esac
        dpf_log INFO "build: $target"
        if ! ( cd "$wt" && make -j1 -o docker-buildx-setup "DATE=$date" \
            "REGISTRY=$DPF_REGISTRY" "UPSTREAM_REGISTRY=$DPF_REGISTRY" \
            "HELM_REGISTRY=$DPF_HELM_REGISTRY" "UPSTREAM_HELM_REGISTRY=$DPF_HELM_REGISTRY" \
            "TAG=$tag" BUILD_VPC=false PACKAGE_SOURCES=true PUSH=false CACHE_ONLY=true \
            "ARTIFACTS_DIR=$run_dir" "CHARTSDIR=$run_dir/charts" RELEASE_MANIFEST_ENABLED=false \
            "BASE_IMAGE=$DPF_BASE_IMAGE" "BUILD_IMAGE=$build_image" \
            "HOSTDRIVER_BASE_IMAGE=$DPF_HOSTDRIVER_BASE_IMAGE" \
            "${arch[@]}" \
            "DOCKER_OUTPUT=--output=type=oci,dest=$a --metadata-file=$run_dir/$target-build-metadata.json" \
            "docker-build-$target" ) >"$run_dir/build-$target.log" 2>&1; then
            dpf_fail_run "$run_dir" build
            dpf_log ERROR "build: $target failed; see $run_dir/build-$target.log"
            exit 4
        fi
        if [ ! -s "$a" ]; then
            dpf_fail_run "$run_dir" build
            dpf_log ERROR "build: $target produced no archive"
            exit 4
        fi
        shasum -a 256 "$a" | awk '{print $1}' >"$run_dir/images/$target.sha256"
    done

    local images='[]'
    for target in hostdriver dpf-system storage-system storage-host bfb-registry keepalived cni-installer; do
        a="$run_dir/images/$target.oci.tar"
        [ -s "$a" ] || continue
        name=$(dpf_image_name "$target")
        sha=$(shasum -a 256 "$a" | awk '{print $1}')
        digest=$(jq -r '."containerimage.digest" // ""' "$run_dir/$target-build-metadata.json" 2>/dev/null)
        ref="$DPF_REGISTRY/$name:$tag"
        images=$(printf '%s' "$images" | jq \
            --arg t "$target" --arg n "$name" --arg r "$ref" --arg s "$sha" --arg d "$digest" \
            '. + [{target:$t, name:$n, ref:$r, archive_sha256:$s, digest:$d}]')
    done
    dpf_state_write "$run_dir/local-image-inventory.json" "$images"

    if [ -z "$only" ] && ! dpf_charts_verified "$run_dir"; then
        dpf_log INFO "build: packaging charts"
        if ! ( cd "$wt" && make -j1 "DATE=$date" \
            "FULL_COMMIT=$(git -C "$wt" rev-parse HEAD)" \
            "REGISTRY=$DPF_REGISTRY" "UPSTREAM_REGISTRY=$DPF_REGISTRY" \
            "HELM_REGISTRY=$DPF_HELM_REGISTRY" "UPSTREAM_HELM_REGISTRY=$DPF_HELM_REGISTRY" \
            "TAG=$tag" "CHARTSDIR=$run_dir/charts" \
            helm-package-operator helm-package-dpu-networking helm-package-storage ) \
            >"$run_dir/charts-package.log" 2>&1; then
            dpf_fail_run "$run_dir" build
            dpf_log ERROR "build: chart packaging failed; see $run_dir/charts-package.log"
            exit 4
        fi
    fi
    local charts='[]'
    for a in "$run_dir"/charts/*.tgz; do
        [ -e "$a" ] || continue
        base=$(basename "$a")
        name=${base%-$tag.tgz}
        [ "$name" != "$base" ] || name=${base%.tgz}
        sha=$(shasum -a 256 "$a" | awk '{print $1}')
        charts=$(printf '%s' "$charts" | jq --arg n "$name" --arg v "$tag" --arg s "$sha" \
            '. + [{name:$n, version:$v, archive_sha256:$s}]')
    done
    dpf_state_write "$run_dir/local-chart-inventory.json" "$charts"

    jq --argjson images "$images" --argjson charts "$charts" --arg b "$build_image" \
        '.images = $images | .charts = $charts | .build_image = $b | .result = "ok" | .stage = "build"
         | .stages_done = ((.stages_done // []) + ["build"] | unique)' \
        "$run_dir/run.json" >"$run_dir/run.json.tmp" && mv "$run_dir/run.json.tmp" "$run_dir/run.json"
}

dpf_remote_missing() { # stderr_file
    grep -qiE 'manifest unknown|not found|does not exist' "$1"
}

cmd_publish() {
    local run_dir=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            *) dpf_die "publish: unknown flag $1" ;;
        esac
    done
    [ -n "$run_dir" ] || run_dir=$(dpf_latest_run_dir) || dpf_die "publish: no run directory"
    dpf_require_cmd skopeo helm jq shasum
    local tag prefix
    tag=$(jq -r .tag "$run_dir/run.json")
    prefix=$(jq -r .prefix "$run_dir/run.json")
    local images_file="$run_dir/local-image-inventory.json"
    local charts_file="$run_dir/local-chart-inventory.json"
    [ -s "$images_file" ] || dpf_die "publish: no image inventory"
    [ -s "$charts_file" ] || printf '[]\n' >"$charts_file"
    if [ "$(jq -r '.verify_skipped // false' "$run_dir/run.json")" = true ]; then
        dpf_fail_run "$run_dir" publish
        dpf_log ERROR "publish: refusing to publish a run whose verification was skipped"
        exit 6
    fi

    local line ref digest archive actual name version sha
    jq -c '.[]' "$images_file" >"$run_dir/.publish-images.ndjson"
    while IFS= read -r line; do
        ref=$(printf '%s' "$line" | jq -r .ref)
        digest=$(printf '%s' "$line" | jq -r '.digest // ""')
        if [ -z "$digest" ]; then
            dpf_fail_run "$run_dir" publish
            dpf_log ERROR "publish: inventory has no digest for $ref; refusing to publish"
            exit 6
        fi
        if skopeo inspect --raw "docker://$ref" >"$run_dir/.manifest.json" 2>"$run_dir/.inspect.err"; then
            actual="sha256:$(shasum -a 256 <"$run_dir/.manifest.json" | awk '{print $1}')"
            if [ "$actual" != "$digest" ]; then
                printf 'CONFLICT %s\n' "$ref"
                dpf_fail_run "$run_dir" publish
                exit 6
            fi
        elif ! dpf_remote_missing "$run_dir/.inspect.err"; then
            dpf_fail_run "$run_dir" publish
            dpf_log ERROR "publish: cannot inspect $ref: $(cat "$run_dir/.inspect.err")"
            exit 6
        fi
    done <"$run_dir/.publish-images.ndjson"

    jq -c '.[]' "$charts_file" >"$run_dir/.publish-charts.ndjson"
    while IFS= read -r line; do
        name=$(printf '%s' "$line" | jq -r .name)
        version=$(printf '%s' "$line" | jq -r .version)
        sha=$(printf '%s' "$line" | jq -r .archive_sha256)
        ref="$DPF_REGISTRY/$name:$version"
        if skopeo inspect --raw "docker://$ref" >"$run_dir/.manifest.json" 2>"$run_dir/.inspect.err"; then
            if ! jq -r '.layers[]?.digest // empty' <"$run_dir/.manifest.json" | grep -q "^sha256:$sha$"; then
                printf 'CONFLICT %s\n' "$ref"
                dpf_fail_run "$run_dir" publish
                exit 6
            fi
        elif ! dpf_remote_missing "$run_dir/.inspect.err"; then
            dpf_fail_run "$run_dir" publish
            dpf_log ERROR "publish: cannot inspect $ref: $(cat "$run_dir/.inspect.err")"
            exit 6
        fi
    done <"$run_dir/.publish-charts.ndjson"

    while IFS= read -r line; do
        ref=$(printf '%s' "$line" | jq -r .ref)
        archive="$run_dir/images/$(printf '%s' "$line" | jq -r .target).oci.tar"
        digest=$(printf '%s' "$line" | jq -r '.digest // ""')
        name=$(printf '%s' "$line" | jq -r .name)
        if skopeo inspect --raw "docker://$ref" >/dev/null 2>&1; then
            dpf_log INFO "publish: $ref already present with the expected digest"
        else
            if ! skopeo copy --all --preserve-digests "oci-archive:$archive" "docker://$ref" \
                >"$run_dir/push-$(printf '%s' "$line" | jq -r .target).log" 2>&1; then
                dpf_fail_run "$run_dir" publish
                dpf_log ERROR "publish: push failed for $ref"
                exit 6
            fi
        fi
        if skopeo inspect --raw "docker://$ref" >"$run_dir/.manifest.json" 2>/dev/null; then
            actual="sha256:$(shasum -a 256 <"$run_dir/.manifest.json" | awk '{print $1}')"
            if [ "$actual" != "$digest" ]; then
                dpf_fail_run "$run_dir" publish
                dpf_log ERROR "publish: pullback digest mismatch for $ref"
                exit 6
            fi
        else
            dpf_fail_run "$run_dir" publish
            dpf_log ERROR "publish: pullback failed for $ref"
            exit 6
        fi
    done <"$run_dir/.publish-images.ndjson"

    mkdir -p "$run_dir/pulled-charts"
    while IFS= read -r line; do
        name=$(printf '%s' "$line" | jq -r .name)
        version=$(printf '%s' "$line" | jq -r .version)
        sha=$(printf '%s' "$line" | jq -r .archive_sha256)
        tgz="$run_dir/charts/$name-$version.tgz"
        [ -s "$tgz" ] || { dpf_fail_run "$run_dir" publish; dpf_log ERROR "publish: missing $tgz"; exit 6; }
        if ! skopeo inspect --raw "docker://$DPF_REGISTRY/$name:$version" >/dev/null 2>&1; then
            if ! helm push "$tgz" "$DPF_HELM_REGISTRY" >"$run_dir/push-chart-$name.log" 2>&1; then
                dpf_fail_run "$run_dir" publish
                dpf_log ERROR "publish: helm push failed for $name"
                exit 6
            fi
        fi
        if ! helm pull "oci://$DPF_REGISTRY/$name" --version "$version" \
            --destination "$run_dir/pulled-charts" >"$run_dir/pull-chart-$name.log" 2>&1 ||
            ! cmp -s "$tgz" "$run_dir/pulled-charts/$(basename "$tgz")"; then
            dpf_fail_run "$run_dir" publish
            dpf_log ERROR "publish: chart pullback mismatch for $name"
            exit 6
        fi
        alias_version="${prefix#v}-$DPF_CHART_ALIAS_SUFFIX"
        if skopeo copy --all "docker://$DPF_REGISTRY/$name:$version" \
            "docker://$DPF_REGISTRY/$name:$alias_version" >/dev/null 2>&1 &&
            helm pull "oci://$DPF_REGISTRY/$name" --version "$alias_version" \
                --destination "$run_dir/pulled-charts" >/dev/null 2>&1; then
            dpf_log INFO "publish: chart alias $name:$alias_version"
        else
            dpf_log WARN "chart alias $name:$alias_version rejected; continuing without it"
        fi
    done <"$run_dir/.publish-charts.ndjson"

    # Move the image aliases only after every immutable tag is pushed and verified.
    while IFS= read -r line; do
        ref=$(printf '%s' "$line" | jq -r .ref)
        name=$(printf '%s' "$line" | jq -r .name)
        if skopeo copy --all --preserve-digests "docker://$ref" \
            "docker://$DPF_REGISTRY/$name:$DPF_IMAGE_ALIAS" >/dev/null 2>"$run_dir/.alias.err"; then
            dpf_log INFO "publish: image alias $name:$DPF_IMAGE_ALIAS"
        else
            dpf_log WARN "image alias $name:$DPF_IMAGE_ALIAS failed; immutable tag remains valid"
        fi
    done <"$run_dir/.publish-images.ndjson"

    jq --arg a "$DPF_IMAGE_ALIAS" '[.[] | . + {published: true, alias: ($a)}]' \
        "$images_file" >"$run_dir/published-image-inventory.json"
    jq --arg a "${prefix#v}-$DPF_CHART_ALIAS_SUFFIX" '[.[] | . + {published: true, alias: ($a)}]' \
        "$charts_file" >"$run_dir/published-chart-inventory.json"

    jq '.result = "ok" | .stage = "publish"
        | .stages_done = ((.stages_done // []) + ["publish"] | unique)' \
        "$run_dir/run.json" >"$run_dir/run.json.tmp" && mv "$run_dir/run.json.tmp" "$run_dir/run.json"
    dpf_log INFO "publish: immutable tags and aliases are in place"
}

cmd_pr() {
    local run_dir="" body="" patches=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            --body) body=${2:-}; shift 2 ;;
            --patches) patches=${2:-}; shift 2 ;;
            *) dpf_die "pr: unknown flag $1" ;;
        esac
    done
    [ -n "$run_dir" ] || run_dir=$(dpf_latest_run_dir) || dpf_die "pr: no run directory"
    dpf_require_cmd git gh jq
    local sha12 tag prefix source repo_wt doc block title
    sha12=$(jq -r .sha12 "$run_dir/run.json")
    tag=$(jq -r .tag "$run_dir/run.json")
    prefix=$(jq -r .prefix "$run_dir/run.json")
    source=$(jq -r '.sha // ""' "$run_dir/run.json")
    [ -e "$DPF_OPENSHIFT_DPF/.git" ] || dpf_die "pr: $DPF_OPENSHIFT_DPF is not a git repository"
    git -C "$DPF_OPENSHIFT_DPF" fetch -q upstream main ||
        dpf_die "pr: cannot fetch upstream/main in $DPF_OPENSHIFT_DPF"

    repo_wt="$DPF_WORKTREES_ROOT/dpf-daily-openshift-dpf-$sha12"
    mkdir -p "$DPF_WORKTREES_ROOT"
    if [ -e "$repo_wt" ]; then
        git -C "$repo_wt" reset --hard -q upstream/main && git -C "$repo_wt" clean -fdq
    else
        git -C "$DPF_OPENSHIFT_DPF" worktree add --detach -q "$repo_wt" upstream/main >/dev/null 2>&1 ||
            dpf_die "pr: cannot create worktree $repo_wt"
    fi
    [ -f "$repo_wt/$DPF_ENV_DEFAULTS" ] || dpf_die "pr: $DPF_ENV_DEFAULTS missing in the worktree"
    if [ -n "$patches" ]; then
        [ -d "$patches" ] || dpf_die "pr: --patches $patches is not a directory"
        mkdir -p "$repo_wt/ci/dpf-upstream-refresh/workarounds"
        cp "$patches"/*.patch "$repo_wt/ci/dpf-upstream-refresh/workarounds/" 2>/dev/null ||
            dpf_die "pr: no patches in $patches"
    fi
    doc="$repo_wt/$DPF_DOC"
    [ -f "$doc" ] || dpf_die "pr: $DPF_DOC missing; the doc rename must land first"
    local prev_patch workaround_note=""
    prev_patch=$(dpf_state_get "$DPF_STATE_FILE" patch_sha256)
    if [ -n "$prev_patch" ] && [ "$prev_patch" != "$(jq -r '.patch_sha256 // ""' "$run_dir/run.json")" ]; then
        workaround_note="**Workaround patches CHANGED** in this release; review the diff under ci/dpf-upstream-refresh/workarounds/."
    fi
    perl -pi -e 's/^- `DPF_VERSION=.*$/- `DPF_VERSION='"$tag"'/' "$doc" 2>/dev/null || true

    awk -v tag="$tag" -v train="$prefix" -v doc="$DPF_DOC" '
        /^# Custom .*development stack/ {
            print "# Custom " train " development stack (AMD64 hosts); see " doc
            next
        }
        /^DPF_VERSION=/ { print "DPF_VERSION=${DPF_VERSION:-" tag "}"; next }
        { print }
    ' "$repo_wt/$DPF_ENV_DEFAULTS" >"$run_dir/.env.defaults.new" &&
        mv "$run_dir/.env.defaults.new" "$repo_wt/$DPF_ENV_DEFAULTS"

    if ! grep -q '<!-- BEGIN dpf-refresh:generated -->' "$doc" ||
        ! grep -q '<!-- END dpf-refresh:generated -->' "$doc"; then
        dpf_fail_run "$run_dir" pr
        dpf_log ERROR "pr: $DPF_DOC has no generated-block markers"
        exit 8
    fi
    block="$run_dir/doc-block.md"
    {
        printf '## Release `%s`\n\n' "$tag"
        printf -- '- Source: NVIDIA/doca-platform `public-main` at `%s`\n' "$source"
        printf -- '- Tag: `%s`; registry `%s`\n' "$tag" "$DPF_REGISTRY"
        printf -- '- Workaround patches: `%s`\n' "$(jq -r '.patch_sha256 // ""' "$run_dir/run.json")"
        [ -n "$workaround_note" ] && printf '\n%s\n' "$workaround_note"
        printf '\n### Images\n\n'
        if [ -s "$run_dir/published-image-inventory.json" ]; then
            jq -r '.[] | "- `\(.name)`: `\(.ref)` (`\(.digest // "")`)"' \
                "$run_dir/published-image-inventory.json" | sed 's/`)$/`/'
        fi
        printf '\n### Charts\n\n'
        if [ -s "$run_dir/published-chart-inventory.json" ]; then
            jq -r '.[] | "- `\(.name)`: `oci://'"$DPF_REGISTRY"'/\(.name):\(.version)`"' \
                "$run_dir/published-chart-inventory.json"
        fi
        printf '\n### Verification\n\n'
        for check in focused-tests verify-images verify-charts release-check-airgap-bom; do
            if [ -f "$run_dir/$check.exit" ]; then
                printf -- '- %s: exit %s\n' "$check" "$(cat "$run_dir/$check.exit")"
            fi
        done
    } >"$block"
    awk -v blockfile="$block" '
        /<!-- BEGIN dpf-refresh:generated -->/ {
            print
            while ((getline line < blockfile) > 0) print line
            close(blockfile)
            skip = 1
            next
        }
        /<!-- END dpf-refresh:generated -->/ { skip = 0 }
        !skip { print }
    ' "$doc" >"$run_dir/.doc.new" && mv "$run_dir/.doc.new" "$doc"

    git -C "$repo_wt" add -A
    local changed f bad=0
    changed=$(git -C "$repo_wt" diff --cached --name-only)
    for f in $changed; do
        case "$f" in
            "$DPF_ENV_DEFAULTS" | "$DPF_DOC") ;;
            ci/dpf-upstream-refresh/workarounds/*.patch) ;;
            *) bad=1; dpf_log ERROR "pr: refusing unexpected path: $f" ;;
        esac
    done
    if [ "$bad" = 1 ]; then
        git -C "$repo_wt" reset --hard -q upstream/main && git -C "$repo_wt" clean -fdq
        dpf_fail_run "$run_dir" pr
        exit 8
    fi
    title="DPF development stack: public-main $sha12 ($tag)"
    if ! git -C "$repo_wt" -c commit.gpgsign=false commit -q --no-gpg-sign \
        -m "$title"; then
        dpf_fail_run "$run_dir" pr
        dpf_log ERROR "pr: nothing to commit in $repo_wt"
        exit 7
    fi
    if ! git -C "$repo_wt" push --force "$DPF_PUSH_REMOTE" "HEAD:refs/heads/$DPF_PR_BRANCH" \
        >"$run_dir/pr-push.log" 2>&1; then
        dpf_fail_run "$run_dir" pr
        dpf_log ERROR "pr: push failed; see $run_dir/pr-push.log"
        exit 7
    fi

    if [ -z "$body" ]; then
        body="$run_dir/pr-body.md"
        {
            printf '## Summary\n\n'
            printf 'Source-built DPF development stack from `public-main` at `%s`.\n\n' "$source"
            printf '## Release\n\n- Tag: `%s`\n- Registry: `%s`\n- Workarounds: JSON installer overlay + dms-cli mlxconfig fallback (`%s`)\n\n' \
                "$tag" "$DPF_REGISTRY" "$(jq -r '.patch_sha256 // ""' "$run_dir/run.json")"
            [ -n "$workaround_note" ] && printf '%s\n\n' "$workaround_note"
            printf '## Verification\n\n'
            for check in focused-tests verify-images verify-charts release-check-airgap-bom; do
                [ -f "$run_dir/$check.exit" ] && printf -- '- %s: exit %s\n' "$check" "$(cat "$run_dir/$check.exit")"
            done
            printf '\n## Digests\n\n'
            [ -s "$run_dir/published-image-inventory.json" ] &&
                jq -r '.[] | "- `\(.name)`: `\(.digest // "")`"' "$run_dir/published-image-inventory.json"
            printf '\n## Rollback\n\nRevert `DPF_VERSION` to the previous tag; published tags are immutable.\n'
        } >"$body"
    fi

    local number pr_url
    number=$(gh pr list --repo "$DPF_PR_REPO" --head "$DPF_PR_OWNER:$DPF_PR_BRANCH" \
        --state open --json number --jq '.[0].number // empty' 2>/dev/null | tr -d '[:space:]')
    if [ -n "$number" ]; then
        if ! gh pr edit "$number" --repo "$DPF_PR_REPO" --title "$title" --body-file "$body" \
            >"$run_dir/pr-create.log" 2>&1; then
            dpf_fail_run "$run_dir" pr
            dpf_log ERROR "pr: gh pr edit failed; see $run_dir/pr-create.log"
            exit 7
        fi
        pr_url=$(gh pr view "$number" --repo "$DPF_PR_REPO" --json url --jq .url 2>/dev/null || true)
        [ -n "$pr_url" ] || pr_url="$DPF_PR_REPO#$number"
    else
        if ! pr_url=$(gh pr create --draft --repo "$DPF_PR_REPO" --base "$DPF_PR_BASE" \
            --head "$DPF_PR_OWNER:$DPF_PR_BRANCH" --title "$title" --body-file "$body" \
            2>"$run_dir/pr-create.log"); then
            dpf_fail_run "$run_dir" pr
            dpf_log ERROR "pr: gh pr create failed; see $run_dir/pr-create.log"
            exit 7
        fi
        pr_url=$(printf '%s' "$pr_url" | tail -1)
    fi

    jq --arg wt "$repo_wt" --arg b "$DPF_PR_BRANCH" --arg u "$pr_url" \
        '.pr_worktree = $wt | .branch = $b | .pr_url = $u | .result = "ok" | .stage = "pr"
         | .stages_done = ((.stages_done // []) + ["pr"] | unique)' \
        "$run_dir/run.json" >"$run_dir/run.json.tmp" && mv "$run_dir/run.json.tmp" "$run_dir/run.json"
    printf '%s\n' "$pr_url"
}

cmd_verify() {
    local run_dir="" rc=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            *) dpf_die "verify: unknown flag $1" ;;
        esac
    done
    [ -n "$run_dir" ] || run_dir=$(dpf_latest_run_dir) || dpf_die "verify: no run directory"
    local wt tag build_image
    wt=$(jq -r .worktree "$run_dir/run.json")
    tag=$(jq -r .tag "$run_dir/run.json")
    build_image=$(jq -r '.build_image // empty' "$run_dir/run.json")
    [ -d "$wt" ] || dpf_die "verify: worktree $wt is missing"

    dpf_verify_step() { # name command...
        local name=$1
        shift
        if "$@" >"$run_dir/verify-$name.log" 2>&1; then
            printf '0\n' >"$run_dir/$name.exit"
            dpf_log INFO "verify: $name passed"
            return 0
        fi
        printf '1\n' >"$run_dir/$name.exit"
        dpf_log ERROR "verify: $name failed; see $run_dir/verify-$name.log"
        rc=5
        return 1
    }

    if [ "${DPF_SKIP_DOCKER_VERIFY:-false}" = true ]; then
        dpf_log WARN "verify: docker-dependent checks skipped (DPF_SKIP_DOCKER_VERIFY=true)"
        jq '.verify_skipped = true' "$run_dir/run.json" >"$run_dir/run.json.tmp" &&
            mv "$run_dir/run.json.tmp" "$run_dir/run.json"
        for name in focused-tests verify-images verify-charts release-check-airgap-bom; do
            printf '0\n' >"$run_dir/$name.exit"
        done
    else
        [ -n "$build_image" ] || dpf_die "verify: run.json has no build_image"
        dpf_verify_step focused-tests docker run --rm --platform linux/amd64 \
            -v "$wt:/src" -w /src "$build_image" \
            go test ./internal/provisioning/hostagent/util/... || true
        dpf_verify_step verify-images python3 "$HERE/verify-images.py" \
            --run-dir "$run_dir" --worktree "$wt" --tag "$tag" --registry "$DPF_REGISTRY" || true
        local mwt="$DPF_WORKTREES_ROOT/dpf-manifests"
        if git -C "$DPF_OPENSHIFT_DPF" fetch -q upstream main >/dev/null 2>&1; then
            if [ -e "$mwt" ]; then
                git -C "$mwt" reset --hard -q upstream/main >/dev/null 2>&1 || true
            else
                git -C "$DPF_OPENSHIFT_DPF" worktree add --detach -q "$mwt" upstream/main >/dev/null 2>&1 || true
            fi
        fi
        [ -d "$mwt" ] || mwt="$DPF_OPENSHIFT_DPF"
        dpf_verify_step verify-charts python3 "$HERE/verify-charts.py" \
            --run-dir "$run_dir" --worktree "$wt" --openshift-dpf "$mwt" --tag "$tag" || true
        jq '.verify_skipped = false' "$run_dir/run.json" >"$run_dir/run.json.tmp" &&
            mv "$run_dir/run.json.tmp" "$run_dir/run.json"
        dpf_verify_bom() {
            ( cd "$wt" && make -j1 REGISTRY="$DPF_REGISTRY" UPSTREAM_REGISTRY="$DPF_REGISTRY" \
                TAG="$tag" release-check-airgap-bom )
        }
        dpf_verify_step release-check-airgap-bom dpf_verify_bom || true
    fi

    if [ "$rc" -ne 0 ]; then
        dpf_fail_run "$run_dir" verify
        exit 5
    fi
    jq '.result = "ok" | .stage = "verify"
        | .stages_done = ((.stages_done // []) + ["verify"] | unique)' \
        "$run_dir/run.json" >"$run_dir/run.json.tmp" && mv "$run_dir/run.json.tmp" "$run_dir/run.json"
}

cmd_report() {
    local run_dir=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            *) dpf_die "report: unknown flag $1" ;;
        esac
    done
    [ -n "$run_dir" ] || run_dir=$(dpf_latest_run_dir) || dpf_die "report: no run directory"
    local sha sha12 tag n patch result stage pr_url cf images charts new_result new_stage
    sha=$(jq -r .sha "$run_dir/run.json")
    sha12=$(jq -r .sha12 "$run_dir/run.json")
    tag=$(jq -r .tag "$run_dir/run.json")
    n=$(jq -r .n "$run_dir/run.json")
    patch=$(jq -r '.patch_sha256 // ""' "$run_dir/run.json")
    result=$(jq -r .result "$run_dir/run.json")
    stage=$(jq -r .stage "$run_dir/run.json")
    pr_url=$(jq -r '.pr_url // ""' "$run_dir/run.json")
    images=$(jq -c '.images // []' "$run_dir/run.json")
    charts=$(jq -c '.charts // []' "$run_dir/run.json")
    cf=$(dpf_state_get "$DPF_STATE_FILE" consecutive_failures)
    [ -n "$cf" ] || cf=0
    local prev_sha
    prev_sha=$(dpf_state_get "$DPF_STATE_FILE" last_built_sha)
    if [ -n "$prev_sha" ] && [ "$prev_sha" != "$sha" ]; then
        cf=0
    fi
    new_result=$result
    new_stage=$stage
    case "$result" in
        ok)
            if [ "$stage" = pr ] || [ "$stage" = publish ]; then
                new_result=success
                new_stage=report
                cf=0
            fi
            ;;
        failed | needs-adaptation)
            new_result=failed
            cf=$((cf + 1))
            ;;
        dry-run) new_result='dry-run' ;;
    esac
    jq -n --arg sha "$sha" --arg sha12 "$sha12" --arg tag "$tag" --argjson n "$n" \
        --arg patch "$patch" --arg result "$new_result" --arg stage "$new_stage" \
        --arg pr "$pr_url" --argjson images "$images" --argjson charts "$charts" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson cf "$cf" \
        '{last_built_sha:$sha, sha12:$sha12, tag:$tag, n:$n, patch_sha256:$patch,
          result:$result, stage:$stage, pr_url:$pr, images:$images, charts:$charts,
          last_run_at:$now, consecutive_failures:$cf,
          built_at:(if $result == "success" then $now else "" end)}' \
        >"$DPF_STATE_FILE.tmp" && mv "$DPF_STATE_FILE.tmp" "$DPF_STATE_FILE"
    printf 'RESULT %s tag=%s sha=%s pr=%s failures=%s\n' \
        "$new_result" "$tag" "$sha12" "${pr_url:-none}" "$cf"
}

cmd_cleanup() {
    local run_dir="" d
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --run-dir) run_dir=${2:-}; shift 2 ;;
            *) dpf_die "cleanup: unknown flag $1" ;;
        esac
    done
    if [ -n "$run_dir" ]; then
        if [ "$(jq -r .result "$run_dir/run.json" 2>/dev/null)" = ok ] &&
            jq -e '.stages_done | index("publish")' "$run_dir/run.json" >/dev/null 2>&1; then
            rm -f "$run_dir"/images/*.oci.tar
            dpf_log INFO "cleanup: removed published OCI archives from $run_dir"
        else
            dpf_log WARN "cleanup: $run_dir is not a verified publish; keeping archives"
        fi
        return 0
    fi
    # Prune runs older than 14 days and their source worktrees.
    for d in "$DPF_ARTIFACTS_ROOT"/dpf-daily-*; do
        [ -d "$d" ] || continue
        if [ -n "$(find "$d" -maxdepth 0 -mtime +14 2>/dev/null)" ]; then
            rm -rf "$d"
            dpf_log INFO "cleanup: pruned $d"
        fi
    done
    if [ -d "$DPF_SOURCE_REPO/.git" ]; then
        for d in "$DPF_WORKTREES_ROOT"/dpf-daily-*; do
            [ -d "$d" ] || continue
            case "$d" in
                */dpf-daily-openshift-dpf-* | */dpf-manifests | */dpf-refresh-scripts) continue ;;
            esac
            if [ -n "$(find "$d" -maxdepth 0 -mtime +14 2>/dev/null)" ]; then
                git -C "$DPF_SOURCE_REPO" worktree remove --force "$d" >/dev/null 2>&1 || rm -rf "$d"
                dpf_log INFO "cleanup: pruned worktree $d"
            fi
        done
    fi
    if [ -d "$DPF_OPENSHIFT_DPF/.git" ]; then
        for d in "$DPF_WORKTREES_ROOT"/dpf-daily-openshift-dpf-* "$DPF_WORKTREES_ROOT"/dpf-manifests; do
            [ -d "$d" ] || continue
            if [ -n "$(find "$d" -maxdepth 0 -mtime +14 2>/dev/null)" ]; then
                git -C "$DPF_OPENSHIFT_DPF" worktree remove --force "$d" >/dev/null 2>&1 || rm -rf "$d"
                dpf_log INFO "cleanup: pruned worktree $d"
            fi
        done
    fi
}

cmd_run() {
    local dry=0 sha="" rebuild=0 patches="" run_dir rc=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1; shift ;;
            --sha) sha=${2:-}; shift 2 ;;
            --rebuild) rebuild=1; shift ;;
            --patches) patches=${2:-}; shift 2 ;;
            *) dpf_die "run: unknown flag $1" ;;
        esac
    done
    mkdir -p "$DPF_RUN_ROOT/state"
    if ! dpf_lock_acquire; then
        printf 'BUSY\n'
        return 0
    fi
    trap 'dpf_lock_release' EXIT
    local out
    out=$(cmd_check) || {
        printf '%s\n' "$out"
        return 1
    }
    case "$out" in
        SKIP*)
            printf '%s\n' "$out"
            return 0
            ;;
        ERROR*)
            printf '%s\n' "$out"
            return 1
            ;;
    esac

    [ -n "$sha" ] || sha=$(dpf_upstream_sha)
    [ -n "$sha" ] || dpf_die "run: cannot resolve the upstream commit"
    if [ -z "$patches" ]; then
        patches=$(dpf_patches_from_rolling) || patches=""
    fi
    local patch_hash
    patch_hash=$(dpf_patch_hash "${patches:-$HERE/workarounds}")

    local existing
    if existing=$(dpf_find_run_for_sha "$sha") &&
        [ "$(jq -r '.patch_sha256 // ""' "$existing/run.json")" = "$patch_hash" ] &&
        jq -e '.stages_done | index("prepare")' "$existing/run.json" >/dev/null 2>&1; then
        run_dir=$existing
        dpf_log INFO "run: resuming $run_dir"
    else
        if [ -n "$patches" ] && [ "$rebuild" = 1 ]; then
            run_dir=$("$REFRESH" prepare --sha "$sha" --rebuild --patches "$patches") || rc=$?
        elif [ -n "$patches" ]; then
            run_dir=$("$REFRESH" prepare --sha "$sha" --patches "$patches") || rc=$?
        elif [ "$rebuild" = 1 ]; then
            run_dir=$("$REFRESH" prepare --sha "$sha" --rebuild) || rc=$?
        else
            run_dir=$("$REFRESH" prepare --sha "$sha") || rc=$?
        fi
        if [ "$rc" -ne 0 ]; then
            existing=$(dpf_find_run_for_sha "$sha") || true
            [ -n "$existing" ] && cmd_report --run-dir "$existing" >/dev/null 2>&1
            return "$rc"
        fi
    fi

    if ! jq -e '.stages_done | index("build")' "$run_dir/run.json" >/dev/null 2>&1; then
        "$REFRESH" build --run-dir "$run_dir" || rc=$?
        if [ "$rc" -ne 0 ]; then
            cmd_report --run-dir "$run_dir" >/dev/null 2>&1
            return "$rc"
        fi
    fi
    if ! jq -e '.stages_done | index("verify")' "$run_dir/run.json" >/dev/null 2>&1; then
        "$REFRESH" verify --run-dir "$run_dir" || rc=$?
        if [ "$rc" -ne 0 ]; then
            cmd_report --run-dir "$run_dir" >/dev/null 2>&1
            return "$rc"
        fi
    fi
    if [ "$dry" = 1 ]; then
        jq '.result = "dry-run" | .stage = "verify"' "$run_dir/run.json" >"$run_dir/run.json.tmp" &&
            mv "$run_dir/run.json.tmp" "$run_dir/run.json"
        cmd_report --run-dir "$run_dir"
        return 0
    fi
    if ! jq -e '.stages_done | index("publish")' "$run_dir/run.json" >/dev/null 2>&1; then
        "$REFRESH" publish --run-dir "$run_dir" || rc=$?
        if [ "$rc" -ne 0 ]; then
            cmd_report --run-dir "$run_dir" >/dev/null 2>&1
            return "$rc"
        fi
    fi
    if ! jq -e '.stages_done | index("pr")' "$run_dir/run.json" >/dev/null 2>&1; then
        local pr_patches=""
        if [ "$(dpf_patch_hash "$run_dir/patches")" != "$(dpf_patch_hash "$HERE/workarounds")" ]; then
            pr_patches=$run_dir/patches
        fi
        if [ -n "$pr_patches" ]; then
            "$REFRESH" pr --run-dir "$run_dir" --patches "$pr_patches" || rc=$?
        else
            "$REFRESH" pr --run-dir "$run_dir" || rc=$?
        fi
        if [ "$rc" -ne 0 ]; then
            cmd_report --run-dir "$run_dir" >/dev/null 2>&1
            return "$rc"
        fi
    fi
    cmd_report --run-dir "$run_dir"
    cmd_cleanup --run-dir "$run_dir" || true
    cmd_cleanup || true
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
    local sha="" rebuild=0 patches=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --sha) sha=${2:-}; shift 2 ;;
            --rebuild) rebuild=1; shift ;;
            --patches) patches=${2:-}; shift 2 ;;
            *) dpf_die "prepare: unknown flag $1" ;;
        esac
    done
    dpf_require_cmd git jq shasum
    [ -d "$DPF_SOURCE_REPO/.git" ] || dpf_die "prepare: $DPF_SOURCE_REPO is not a git repository"
    git -C "$DPF_SOURCE_REPO" fetch -q "$DPF_UPSTREAM_REMOTE" "$DPF_UPSTREAM_BRANCH" >/dev/null 2>&1 ||
        dpf_die "prepare: fetch of $DPF_UPSTREAM_REMOTE/$DPF_UPSTREAM_BRANCH failed"
    [ -n "$sha" ] || sha=$(git -C "$DPF_SOURCE_REPO" rev-parse \
        "refs/remotes/$DPF_UPSTREAM_REMOTE/$DPF_UPSTREAM_BRANCH")
    sha=$(git -C "$DPF_SOURCE_REPO" rev-parse "${sha}^{commit}" 2>/dev/null) ||
        dpf_die "prepare: unknown commit $sha"

    local patch_dir="$HERE/workarounds"
    if [ -n "$patches" ]; then
        [ -d "$patches" ] || dpf_die "prepare: --patches $patches is not a directory"
        patch_dir=$patches
    fi
    local sha12 patch_hash prefix previous_tag n tag run_dir worktree branch cdate
    sha12=${sha:0:12}
    patch_hash=$(dpf_patch_hash "$patch_dir")
    [ -n "$patch_hash" ] || dpf_die "prepare: no workaround patches found in $patch_dir"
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
    mkdir -p "$run_dir/patches"
    if [ ! -e "$run_dir/patches/0001-hostdriver-jsonfix-overlay.patch" ]; then
        cp "$patch_dir"/*.patch "$run_dir/patches/" 2>/dev/null || true
    fi

    if [ -e "$worktree" ] && ! git -C "$worktree" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        rm -rf "$worktree"
    fi
    if [ -d "$worktree" ]; then
        git -C "$worktree" reset --hard -q && git -C "$worktree" clean -fdq
        git -C "$worktree" checkout -q --detach "$sha" || dpf_die "prepare: cannot check out $sha"
    elif git -C "$DPF_SOURCE_REPO" show-ref --verify --quiet "refs/heads/$branch"; then
        git -C "$DPF_SOURCE_REPO" worktree add -q "$worktree" "$branch" >/dev/null 2>&1 ||
            dpf_die "prepare: cannot add worktree $worktree"
        git -C "$worktree" reset --hard -q "$sha" && git -C "$worktree" clean -fdq
    else
        git -C "$DPF_SOURCE_REPO" worktree add -q -b "$branch" "$worktree" "$sha" >/dev/null 2>&1 ||
            dpf_die "prepare: cannot create worktree $worktree"
    fi
    [ "$(git -C "$worktree" rev-parse HEAD)" = "$sha" ] ||
        dpf_die "prepare: worktree $worktree is not based on $sha"

    local p
    for p in "$patch_dir"/*.patch; do
        if ! git -C "$worktree" apply --3way "$p" >/dev/null 2>&1; then
            dpf_write_run_json "$run_dir" "$sha" "$sha12" "$tag" "$prefix" "$n" "$patch_hash" \
                "$worktree" needs-adaptation prepare
            dpf_log ERROR "prepare: patch conflict in $(basename "$p"); conflict markers kept in $worktree"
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

    cdate=$(git -C "$DPF_SOURCE_REPO" show -s --format=%cI "$sha")
    export GIT_AUTHOR_DATE="$cdate" GIT_COMMITTER_DATE="$cdate"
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
