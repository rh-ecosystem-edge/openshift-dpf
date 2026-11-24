---
name: dpf-upstream-refresh
description: Keep the source-built DPF development stack current with NVIDIA doca-platform public-main, including the two workarounds, images/charts and the rolling draft PR.
---

# DPF upstream refresh

Use this workflow when asked to refresh the DPF development stack, or when the
daily T3 task runs it. The deterministic work lives in
`ci/dpf-upstream-refresh/refresh.sh`; this skill only covers the judgment calls.

Scripts and patches are always taken from `upstream/main` (never from the
rolling `dpf/upstream-refresh` branch, and never from the checked-out branch).

## Run

```bash
WF=$HOME/work/pi-projects/DPF/.worktrees/dpf-refresh-scripts
git -C /Users/itsoiref/work/go/src/github.com/openshift-dpf fetch upstream main
if [ -d "$WF" ]; then
    git -C "$WF" reset --hard -q upstream/main
else
    git -C /Users/itsoiref/work/go/src/github.com/openshift-dpf worktree add --detach "$WF" upstream/main
fi
bash "$WF"/ci/dpf-upstream-refresh/refresh.sh check
bash "$WF"/ci/dpf-upstream-refresh/refresh.sh run
```

Long steps (build, publish) run as background commands with a timeout well
above 60 minutes, and are awaited. Never wait on a human approval prompt; if a
command would prompt, stop and report.

Exit codes: 0 success/skip/busy, 1 preflight, 2 patch conflict
(`needs-adaptation`), 3 release-prep, 4 build, 5 verify, 6 publish, 7 PR,
8 unexpected PR paths.

## The only judgment calls

1. **Patch conflict (exit 2).** The source worktree is kept at
   `$DPF_ARTIFACTS_ROOT/dpf-daily-<sha12>-jsonfix.<N>` (see `run.json`), and the
   two patch files are in `<run-dir>/patches/`. Edit the Go source / overlay in
   that worktree until the change is correct, regenerate both patches against
   the new upstream SHA, put them in `<run-dir>/patches/`, and re-run
   `refresh.sh prepare`. Then continue with `build`, `verify`, `publish`, and
   `pr --patches <run-dir>/patches`. If you cannot make the workaround apply
   and pass verification, stop, leave the worktree, and report.
2. **PR prose.** Before `pr`, you may write `<run-dir>/pr-body.md` and pass
   `--body`. Say plainly when the workaround patches changed and why. Never
   invent digests, versions or verification results.
3. **Nothing else.** Do not change tags, the registry, the file allowlist,
   digests, or the scripts.

## Forbidden

- Merging any PR, force-pushing `main`, pushing to NVIDIA or any `upstream`
  remote.
- Editing `.agents/skills/dpf-upstream-refresh/` or
  `ci/dpf-upstream-refresh/*.sh` as part of a run.
- Overwriting, deleting or retagging a published immutable tag.
- Printing credentials, pull-secret contents or registry auth JSON.
- Continuing after a verification failure.

## Report

On success: the new tag, the upstream SHA, the PR URL, and the seven image
digests. On failure: the exit code, the failing stage, one line on why, and the
log path. Send a push notification either way. A run that found no new upstream
commit reports the `SKIP` line and stops.
