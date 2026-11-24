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

The T3 scheduled task fires daily at 10:00 local, starts paused, and is enabled
after the first supervised run (plan Tasks 11–12). It reads
`.agents/skills/dpf-upstream-refresh/SKILL.md` from a worktree pinned to
`upstream/main`, so the workflow does not depend on the checked-out branch.
Task id: `scheduled-task:4b70063b-fcdb-4c3d-98ac-e49e4dcd2b16`.

## Failure handling

Exit codes: 0 success/skip/busy, 1 preflight, 2 patch conflict, 3 release-prep,
4 build, 5 verify, 6 publish, 7 PR, 8 unexpected PR paths. A failed run keeps
its worktree and logs; the next run retries the same upstream SHA, reuses
verified archives and charts, and resumes the same run directory. `publish`
refuses a run whose verification was skipped.
