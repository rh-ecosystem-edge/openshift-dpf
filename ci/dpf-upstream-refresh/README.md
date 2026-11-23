# DPF upstream refresh

Daily automation that tracks NVIDIA `doca-platform` `public-main`, re-applies
the two DPF workarounds (hostdriver JSON installer overlay and the hostagent
`dms-cli` → `mlxconfig` fallback), builds and publishes the 7 images + 3 charts
to `quay.io/itsoiref`, verifies them, and maintains one rolling draft PR in
`openshift-dpf`.

- Design: `docs/superpowers/specs/2026-11-23-dpf-upstream-refresh-design.md`
- Plan: `docs/superpowers/plans/2026-11-23-dpf-upstream-refresh.md`
- Tests: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`

## Manual use

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh   # unit tests (no network)
ci/dpf-upstream-refresh/refresh.sh check          # is upstream ahead?
ci/dpf-upstream-refresh/refresh.sh run --dry-run  # prepare/build/verify only
ci/dpf-upstream-refresh/refresh.sh run            # full run incl. publish and PR
```

## State and artifacts

- State: `~/work/pi-projects/DPF/state/dpf-daily.json`
- Runs: `~/work/pi-projects/DPF/artifacts/dpf-daily-<sha12>-jsonfix.<N>/`
- Source worktrees: `~/work/pi-projects/DPF/.worktrees/`
- Hostdriver overlay inputs: `~/work/pi-projects/DPF/jsonfix-inputs/`

## Scheduled task

The T3 scheduled task is created paused and enabled after the first supervised
run (see the plan, Tasks 11–12). Its id is recorded here once created.
