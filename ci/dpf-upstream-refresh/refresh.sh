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
