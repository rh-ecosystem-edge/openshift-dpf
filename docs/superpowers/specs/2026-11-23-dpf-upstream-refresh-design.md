# DPF upstream refresh — daily agent job

## Intent and why

The `DPF_VERSION=v26.11.0-main.d83dfab.jsonfix.3` stack in this repo is a
source-built DPF 26.11 release: NVIDIA `doca-platform` `public-main` at
`d83dfab90` plus two local workarounds. It was produced by hand and is pinned in
`ci/env.defaults`; keeping it current with upstream `public-main` is a manual,
hours-long chore.

We want a T3 scheduled agent that runs once a day at 10:00 local time, notices
when `NVIDIA/doca-platform public-main` has moved, re-applies the two
workarounds to the new baseline, builds and publishes the full release set
(7 images + 3 charts) to `quay.io/itsoiref`, verifies it, and opens one draft PR
in `openshift-dpf` bumping the pinned version. When upstream has not moved, the
run is a quiet no-op.

## Current state (verified 2026-11-23)

- Release source: `~/work/pi-projects/DPF/.worktrees/doca-platform-public-main-d83dfab-release-jsonfix`,
  branch `build/public-main-d83dfab-release-jsonfix`, 5 commits on top of
  `NVIDIA/doca-platform public-main` @ `d83dfab90` (2026-11-16).
- Workaround 1 — **JSON fix** (hostdriver only): `hostdriver-jsonfix/` directory
  plus a `Dockerfile.hostdriver` block. It preserves the package installer at
  `/usr/bin/doca-installer.before-jsonfix`, overlays doca-installer 2.2.3
  (source `50d51038…`, SHA256 `16200f28…`) and the saved
  `dpu-deployment-tool` (SHA256 `bbb3d184…`), checks both hashes in the build,
  and adds provenance files + OCI labels. The two executable inputs are
  git-ignored (~14 MB and ~36 KB).
- Workaround 2 — **dms-cli fix**: `internal/provisioning/hostagent/util/dpu_mode.go`
  plus its unit test. `dms-cli` stays the primary reader; when it cannot read a
  DPU mode the code falls back to
  `mlxconfig -d <BDF> -e q INTERNAL_CPU_OFFLOAD_ENGINE` (Current column).
  Values outside `dpu`/`nic` are still rejected; both errors are reported.
- Release prep commits only rewrite the release tag/image refs:
  `internal/release/manifests/defaults.yaml`, `deploy/charts/dpu-networking/charts/*/values.yaml|README.md`,
  `dpuservices/storage/chart/{values.yaml,README.md}`, and the tag lines in
  `hostdriver-jsonfix/README.md`.
- Publishing: 7 images (`dpf-system` amd64+arm64, `hostdriver` amd64,
  `storage-system`, `storage-host`, `bfb-registry`, `dpf-keepalived`
  amd64+arm64, `dpf-cni-installer` arm64) and 3 OCI charts (`dpf-operator`,
  `dpu-networking`, `dpf-storage`) under `quay.io/itsoiref/<name>:<tag>`.
- Build: Docker buildx + QEMU on this Apple Silicon Mac; the 2026-11-20 run took
  ~45 minutes and produced 3.4 GB of OCI archives.
- Upstream has already renamed the release train and moved its build inputs:
  commit `921a62a28` switched to semver ("26.10.0 becomes 30.0.0"), the current
  baselines are tagged `v30.0.0-latest-stable` / `v30.1.0-latest-stable` (the
  latter is our `d83dfab90`), `go.mod` now asks for toolchain `go1.26.11`
  (we pinned 1.26.10), and the upstream hostdriver base default is
  `doca:full-rt-3.6.0-host` (we pinned 3.5.0). The first run must handle the
  toolchain and may legitimately fail against the pinned 3.5.0 base; the dms-cli
  workaround may also be unnecessary on DOCA 3.6.0. Those are reported, not
  guessed.
- `openshift-dpf` pins the tag in exactly two files: `ci/env.defaults` (one
  line plus its comment) and the development-stack doc (4 mentions plus prose).
  The doc is renamed once to the train-neutral `docs/dpf-development-stack.md`
  so it stops going stale with each series.
- `upstream/public-main` has already advanced past `d83dfab90`, so the first run
  will build something new.
- T3 has no scheduled tasks yet; quay.io credentials are in
  `~/.config/containers/auth.json` (skopeo) and `gh` is authenticated as
  `tsorya`. `origin` is `tsorya/openshift-dpf`.

## Goals

1. Detect once a day whether `NVIDIA/doca-platform public-main` moved; exit 0
   with a short "no new commits" report when it has not.
2. Re-apply both workarounds to the new baseline. If upstream changed the
   touched files, the agent adapts the workarounds, regenerates the checked-in
   patch files, verifies and publishes the result, and carries the patch change
   in the same draft PR (approved behaviour; see "Decisions").
3. Build and publish all 7 images and 3 charts under an immutable tag derived
   from the new upstream SHA, plus a moving `jsonfix-latest` alias.
4. Verify before publishing: focused unit tests, image smokes, chart
   lint/render, and digest pullback after publish.
5. Keep the repo default current with exactly one rolling draft PR per
   unmerged baseline, containing the pin bump, the regenerated docs page and the
   audit data (digests, verification summary).
6. Run unattended, reliably, without touching the user's working checkout.

## Non-goals

- No hardware or cluster E2E validation (no DPU, no OpenShift install).
- No automatic merge, no force-push to `main`, no push to NVIDIA repositories.
- No GitHub issue creation on failure; failures go to the T3 run thread and a
  push notification.
- No VPC/private, test-helper, HCP, OVN or HBN image rebuilds (same scope as
  `jsonfix.3`).
- No changes to the user's working clone's branches or index.

## Anti-goals (a run that does these has failed even if it exits 0)

- Overwriting, deleting or retagging an existing image/chart manifest with a
  different digest.
- Publishing images or charts that did not pass verification.
- Leaving more than one open daily-refresh PR at a time.
- Editing files in `openshift-dpf` outside the two pinned files, the doc rename,
  and — only when a workaround was adapted —
  `ci/dpf-upstream-refresh/workarounds/*.patch`.
- Never modifying `ci/dpf-upstream-refresh/*.sh`, `.agents/skills/…` or any
  other automation file; the job always runs the workflow from `upstream/main`,
  so it cannot modify its own future instructions.
- Stopping mid-run to wait for a human approval; an unattended run must either
  finish or fail cleanly with a report.
- Leaving secrets or pull-secret contents in logs or the PR body.

## Constraints

- Runs on this Mac: Docker Desktop buildx + QEMU (`arm64,amd64`), ~45–60 min,
  ~3.4 GB archives per run; abort preflight below 20 GB free.
- `doca-platform` clone is `~/work/go/src/github.com/doca-platform` with
  `upstream` = `https://github.com/NVIDIA/doca-platform.git`.
- Hostdriver overlay executables are not in git. They are kept in a stable
  local inputs directory and hash-verified on every run.
- The global rule "never push without asking" is satisfied by a **durable,
  scoped authorization recorded in this design**: the workflow may push the
  branch `dpf/upstream-refresh` to `origin`, open/update draft PRs in
  `rh-ecosystem-edge/openshift-dpf`, and push the release artifacts to
  `quay.io/itsoiref`. Nothing else.
- T3 must be running on the Mac for the schedule to fire. Scheduled runs must
  have enough autonomy that no command prompts for approval; verify with a dry
  run after creation.

## Approaches considered

1. **Floating `latest` only, no PR (rejected).** Zero PR noise, but a changed
   tag is not re-pulled on nodes with the default `imagePullPolicy`, rollback
   and audit are lost, and the repo default would stay at `jsonfix.3` forever.
   This also breaks the "no tag overwritten / digests are the audit trail"
   invariant the current docs promise.
2. **Immutable tag, no PR (rejected).** Keeps reproducibility, but the repo
   default silently drifts from the newest build; the user asked for A, which
   keeps the default current.
3. **GitHub Actions instead of T3 (rejected).** The user chose T3. The
   workarounds need judgment when upstream moves, and the hostdriver executables
   live only locally.
4. **Immutable tag + moving alias + rolling draft PR (chosen).** Reproducible
   pins, a convenience alias for manual testing, and a reviewable, auditable
   PR that keeps the default current. One rolling PR avoids daily PR pile-up.
5. **Workarounds as patch files in the repo vs rebasing a local branch
   (chosen: patch files).** Patch files are reviewable, versioned with the
   automation, and a conflict is an explicit signal for the agent to adapt.
   A local branch as the source of truth is invisible to reviewers and easy to
   lose.

## How it works

### Components

| Path | Role |
| --- | --- |
| `.agents/skills/dpf-upstream-refresh/SKILL.md` | Agent workflow: what to run, when to adapt, what to report, what is forbidden. |
| `ci/dpf-upstream-refresh/refresh.sh` | Orchestrator with subcommands `check`, `prepare`, `build`, `verify`, `publish`, `pr`, `report`, `run`, `dry-run`. |
| `ci/dpf-upstream-refresh/lib.sh` | Shared helpers: logging, tag computation, locks, preflight, state. |
| `ci/dpf-upstream-refresh/workarounds/0001-hostdriver-jsonfix-overlay.patch` | JSON fix (overlay, Dockerfile block, provenance files, .gitignore). |
| `ci/dpf-upstream-refresh/workarounds/0002-hostagent-mlxconfig-fallback.patch` | dms-cli fallback and its test. |
| `ci/dpf-upstream-refresh/verify-images.py`, `verify-charts.py` | Ports of the proven one-off verification scripts, parameterized. |
| `ci/dpf-upstream-refresh/README.md` | Operator notes: inputs seeding, running manually, recovering. |
| T3 scheduled task | Fires daily 10:00 local, runs the agent against `upstream/main` content. |

### Tag scheme

- Immutable: `v26.11.0-main.<sha12>.jsonfix.<N>` — `<sha12>` is the upstream
  `public-main` commit, `N` starts at 1 for a new SHA and increments only for a
  deliberate rebuild of the same SHA (for example after a workaround change).
  Same string for all 7 images and 3 charts, matching `jsonfix.3`.
- Train prefix: derived at run time from upstream's highest
  `v<X.Y.Z>-latest-stable` semver tag (`git ls-remote --tags upstream`), which
  is currently `v30.1.0`. NVIDIA renamed the train in `921a62a28` ("26.10.0
  becomes 30.0.0"), and the current baseline `d83dfab90` is itself tagged
  `v30.1.0-latest-stable`. So the next tag is
  `v30.1.0-main.<sha12>.jsonfix.<N>`, not `v26.12.0` (no such train exists).
  The job never invents a series and never goes backwards; if detection fails
  it reuses the previous tag's prefix and reports.
- Alias (images only): `jsonfix-latest`, pushed as a registry-level manifest
  copy of each immutable image (digests preserved), for manual testing. Charts
  get a semver-valid prerelease alias, `26.11.0-jsonfix-latest`, copied the
  same way and confirmed with `helm pull`; if Helm rejects the tag, the chart
  alias is dropped and only the image alias remains. The repo default never
  references an alias.
- No overwrite: the publish step inspects each destination first. Missing
  immutable tag → pushed; identical digest → skipped; different digest →
  aborts the whole publish before any write. The two alias tags are the only
  deliberate exception; they move forward and are re-verified after each copy.

### Pipeline

`refresh.sh run` chains these stages, recording state after each:

1. **check** — `git fetch upstream public-main`; compare `HEAD` with the state
   file's `last_built_sha` (fallback: parse the upstream SHA out of
   `DPF_VERSION`). The run is skipped only when the SHA matches **and** the
   state's `result` is `success` **and** no stage is incomplete; a failed,
   partial or `needs-adaptation` state retries the same SHA next day. A change
   in the workaround patch hashes forces a rebuild of the same SHA with `N+1`.
   Also aborts preflight on low disk, missing credentials, or Docker down.
2. **prepare** — resolve the workaround source: patches from
   `upstream/main` normally; if `origin/dpf/upstream-refresh` exists and its
   `ci/dpf-upstream-refresh/workarounds/` differs, use that copy (the last
   adapted patches, reviewed in that PR). Create a detached worktree
   `~/work/pi-projects/DPF/.worktrees/dpf-daily-<sha12>` from
   `upstream/public-main`; branch `build/dpf-daily-<sha12>`; copy the two
   hostdriver executables from the inputs directory and verify SHA256; apply
   both patches with `git apply --3way`. On conflict the **agent** adapts the
   source, regenerates the patch files and re-runs `prepare`–`verify`; the
   adaptation is recorded in the PR body and the patch files are committed to
   the rolling branch. Scripts and skill are always taken from `upstream/main`
   and are never self-modified.
3. **release-prep (inside prepare)** — substitute the previous tag with the new
   tag in the release-prep file set listed under "Current state"; run
   `make generate`; commit both with a provenance message naming the upstream
   SHA, the tag and the patch SHAs.
4. **build** — 7 OCI image archives + 3 chart packages into
   `~/work/pi-projects/DPF/artifacts/dpf-daily-<sha12>-jsonfix.<N>/`. Run in the
   background (45–60 min) with the proven `make docker-build-<target>` flags.
   An archive that already exists and matches its recorded SHA256 is reused;
   anything missing or mismatched is rebuilt. The run is keyed by the upstream
   SHA + patch hashes + tag, so a retry never rebuilds a good archive.
5. **verify** — focused `dpu_mode` tests on linux/amd64, hostagent/provisioning
   help smokes on the built images, installer version + helper `bash -n` +
   package inventory, chart lint and offline renders for both trust modes,
   air-gapped BOM check, and local digest inventory.
6. **publish** — skopeo copy each archive by digest; pull back every platform
   by immutable digest and compare; then push the `jsonfix-latest` aliases.
7. **pr** — create a detached `openshift-dpf` worktree at `upstream/main`
   under `~/work/pi-projects/DPF/.worktrees/dpf-daily-openshift-dpf-<sha12>`;
   update `ci/env.defaults` and `docs/dpf-development-stack.md` (renamed from
   `dpf-26.11-development-stack.md` in the first PR; the comment above
   `DPF_VERSION` is updated too); when a
   workaround was adapted, also write the regenerated patch files under
   `ci/dpf-upstream-refresh/workarounds/`; commit; force-push
   `HEAD:refs/heads/dpf/upstream-refresh` to `origin`; create the draft PR
   against `rh-ecosystem-edge/openshift-dpf:main`, or update the existing
   `dpf/upstream-refresh` PR in place (reset the branch to the new commit and
   regenerate the body). The PR body lists the upstream SHA, tag, digests,
   verification results, and a prominent note when workaround patches changed.
8. **report** — write state, print a summary (SHA, tag, digests, verification,
   PR URL), send a push notification.

### State

`~/work/pi-projects/DPF/state/dpf-daily.json`:

```json
{"last_built_sha":"…","tag":"…","built_at":"…",
 "result":"success|failed|partial|needs-adaptation",
 "stage":"check|prepare|build|verify|publish|pr|report",
 "patch_sha256":{"0001…":"…","0002…":"…"},
 "pr_url":"…","images":{"name":{"digest":"…","ref":"…"}},"charts":{…},
 "last_run_at":"…","consecutive_failures":0}
```

Local by design: the repo audit trail is the PR and its digests; the file only
prevents duplicate builds between runs. Missing state falls back to
`DPF_VERSION`.

### Failure handling

| Failure | Behaviour |
| --- | --- |
| No new upstream commit | Exit 0, one-line report. |
| Patch conflict | Agent adapts source, regenerates patches, re-runs. If adaptation fails, stop at `needs-adaptation`, keep worktree and logs, notify. |
| Build or verify failure | Nothing published, no PR, logs kept, state `failed`, notify. Retries the same SHA next day. |
| Publish partial failure | Immutable digests make resume safe; next run reuses verified archives and skips identical manifests, never overwriting differing ones. |
| Alias push failure | Immutable tag stays valid; report the alias error, retry next run. |
| PR push failure | Artifacts remain published and verified; state records the tag; report the PR error. |
| Two consecutive failures on the same SHA | Same as above, plus the run report explicitly asks for attention. No GitHub issue. |
| Low disk / Docker down / no creds | Preflight aborts before any mutation. |

### Authorization (durable, scoped)

This design authorizes the unattended workflow to:

- push the branch `dpf/upstream-refresh` to `origin`
  (`tsorya/openshift-dpf`) and open/update **draft** PRs in
  `rh-ecosystem-edge/openshift-dpf`;
- include regenerated workaround patch files in that PR when adaptation was
  required;
- push the release images and charts to `quay.io/itsoiref`;
- create git worktrees and branches under `~/work/pi-projects/DPF/.worktrees/`.

It does not authorize merging, force-pushing `main`, pushing to NVIDIA or
`upstream` repos, overwriting tags, or deleting published artifacts.

### T3 scheduled task

- Schedule: `fixed_time`, `timeOfDay: "10:00"`, every day, local time.
- Unbound (each run gets its own thread); no shared session.
- Prompt: instruct the agent to fetch `upstream/main`, read
  `.agents/skills/dpf-upstream-refresh/SKILL.md` from that revision (so the
  workflow is independent of the user's checked-out branch), and run
  `refresh.sh run` end to end, running long builds as background commands and
  awaiting them. Report a concise summary and push-notify success or failure.
- Created only after the skill and scripts are merged to `main`; validated with
  `run_scheduled_task_now` in `dry-run` mode before trusting the schedule.
- Autonomy check: the scheduling API has no per-task permission mode, so the
  validation run must prove no command prompts. If the scheduled run cannot go
  unattended, the implementation stops and reports back before enabling the
  schedule; the fallback is a launchd/`claude -p` job running the same
  `refresh.sh run`, decided with the user rather than switched silently.
- The workflow is plain shell + git + skopeo, so it does not depend on which
  model the project's default thread selection uses.

### Disk and cleanup

After a successful publish + pullback: delete the 3.4 GB of OCI archives, keep
JSON metadata, logs and pullback manifests. Prune run directories and
`doca-platform` worktrees older than 14 days. Abort preflight below 20 GB free.

## Fixed inputs and provenance

- Upstream base for the workaround patches: `d83dfab90…`; previous tag
  `v26.11.0-main.d83dfab.jsonfix.3`.
- `ci/dpf-upstream-refresh/config.env` pins the DOCA bases and registry that
  the manual release used (digest-pinned `dpf_containers` and
  `doca:full-rt-3.5.0-host` images, builder name) plus the registry. The Go
  toolchain and golang build image follow upstream `go.mod` (currently
  `go1.26.11`), resolved to a digest at run time and recorded in the run
  provenance — the toolchain is upstream-determined, not a security-sensitive
  base. The DOCA bases are **not** silently re-derived: if upstream now needs a
  different DOCA base, the run fails or reports rather than switching implicitly.
  Resolved digests are recorded in the run provenance.
- Patch source of truth: the repo files under
  `ci/dpf-upstream-refresh/workarounds/`, normally read from `upstream/main`;
  the rolling `dpf/upstream-refresh` branch is the fallback when it carries a
  newer adapted copy. Scripts and the skill are never read from the rolling
  branch.
- Inputs directory: `~/work/pi-projects/DPF/jsonfix-inputs/` containing
  `doca-installer` (SHA256 `16200f28…`), `dpu-deployment-tool`
  (SHA256 `bbb3d184…`) and `SHA256SUMS`. Seeded once from the existing
  `hostdriver-jsonfix/` directory; the job re-verifies the hashes every run and
  falls back to extracting them from the last published hostdriver image if the
  directory is missing.
- The workaround patches are generated once from
  `d83dfab90..9b927e548` limited to the workaround files, and stored in the
  repo. They contain no executables.

## What is left to the builder

- Exact command lines, adapted from
  `~/work/pi-projects/DPF/artifacts/dpf-public-main-d83dfab-jsonfix3-mlxconfig/`
  (`common.sh`, `build-local-images.sh`, `publish-images.py`,
  `verify-images.py`, `verify-charts.py`), parameterized on source dir, tag and
  artifact dir.
- The exact release-prep file list, derived by diffing `d83dfab90..9b927e548`.
- The shell structure of `refresh.sh` (locking, resumability, `set -euo pipefail`).
- The docs-page prose template and PR body template.
- Notification wording and timeouts.
- The T3 prompt text.
- `config.env` contents and the train-prefix parser.
- Chart-alias mechanism: registry manifest copy; verify with `helm pull`, drop
  the alias if Helm rejects the semver prerelease tag.

## Decisions from the builder check

- **State gates retries, not just the SHA.** `last_built_sha` is the upstream
  commit. A run is a no-op only when the SHA matches, `result` is `success` and
  no stage is incomplete; failures and partial publishes retry the same SHA.
- **Rebuild is keyed by SHA + patch hashes.** A changed workaround patch forces
  `N+1` on the same upstream SHA; verified archives are reused, missing or
  mismatched ones rebuilt.
- **The moving alias is the only mutable tag.** Immutable tags are never
  overwritten; aliases are exempt and re-verified after each copy. Images get
  `jsonfix-latest`; charts get `26.11.0-jsonfix-latest` only if Helm accepts it.
- **Adaptation is autonomous** (user decision): the agent may edit the Go
  source and overlay, regenerate the patches, publish and include them in the
  draft PR. It may not modify the workflow's own scripts or skill.
- **The PR targets `rh-ecosystem-edge/openshift-dpf:main`** from
  `tsorya/dpf/upstream-refresh` (user decision).
- **The train prefix is derived from upstream**, not from the pinned version
  and certainly not hardcoded: highest `v<X.Y.Z>-latest-stable` tag at run time
  (`v30.1.0` today). The docs page is renamed train-neutral.
- **The Go toolchain follows upstream `go.mod`** (digest recorded); DOCA base
  images stay pinned and drift is reported, not guessed.

## Verifying the job itself

1. Unit-level: `shellcheck`, `bash -n`, `--help` for every subcommand.
2. `refresh.sh check` against current `upstream/public-main` (expect "new
   commits").
3. `refresh.sh dry-run` — prepare + build + verify, no publish, no PR. This is
   also the mode used for the `run_scheduled_task_now` validation.
4. First real run publishes under a new immutable tag, aliases `jsonfix-latest`,
   and opens one draft PR; confirm the PR diff touches only the two pinned
   files (plus `workarounds/*.patch` if adaptation happened).
5. Confirm a second run the same day is a no-op via the state file.
