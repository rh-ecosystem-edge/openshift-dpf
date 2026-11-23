# DPF Upstream Refresh Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A daily T3-scheduled agent job that tracks NVIDIA `doca-platform public-main`, re-applies the DPF JSON-fix and dms-cli workarounds, builds/publishes the 7 images + 3 charts to `quay.io/itsoiref`, verifies them, and keeps one rolling draft PR in `openshift-dpf` current.

**Architecture:** A deterministic shell orchestrator (`refresh.sh` + `lib.sh`) owns every stateful step (fetch, worktree, patch, build, verify, publish, PR) and records state in JSON; a short repo-local skill tells the scheduled agent when to intervene (patch adaptation, PR prose) and what is forbidden. The agent never runs the build inline: long steps are background commands it awaits.

**Tech Stack:** bash (macOS 3.2-compatible), git, docker buildx + QEMU, skopeo, helm, gh, jq, python3 (verification ports).

**Spec:** `docs/superpowers/specs/2026-11-23-dpf-upstream-refresh-design.md`

## Global Constraints

- Every script: `#!/usr/bin/env bash`, `set -euo pipefail`, no `mapfile`, no associative arrays (macOS bash 3.2), `shellcheck -S warning` clean.
- Registry: `quay.io/itsoiref`; Helm prefix `oci://itsoiref` → `oci://quay.io/itsoiref`.
- Immutable tag: `v<PREFIX>-main.<sha12>.jsonfix.<N>`, `PREFIX` resolved from upstream's highest `v<X.Y.Z>-latest-stable` tag (`v30.1.0` today), `N` starts at 1 per SHA and increments only for a changed patch set / deliberate rebuild.
- Aliases: images `jsonfix-latest`; charts `<PREFIX without v>-jsonfix-latest` (e.g. `30.1.0-jsonfix-latest`). Aliases are the only mutable tags.
- Never overwrite a differing immutable manifest; never merge, force-push `main`, or push to NVIDIA.
- Workroot: `~/work/pi-projects/DPF` (`state/`, `artifacts/`, `.worktrees/`); inputs: `~/work/pi-projects/DPF/jsonfix-inputs/`.
- `doca-platform` clone: `~/work/go/src/github.com/doca-platform`, remote `upstream` = NVIDIA, branch `public-main`.
- `openshift-dpf`: `origin` = `tsorya/openshift-dpf`, `upstream` = `rh-ecosystem-edge/openshift-dpf`, PR base `main`, branch `dpf/upstream-refresh`.
- No secrets or pull-secret contents in logs, state, docs or PR bodies.
- Commits: add `--no-gpg-sign` to every `git commit` (signing passphrase is unavailable here).
- No file outside `ci/dpf-upstream-refresh/`, `.agents/skills/dpf-upstream-refresh/`, `docs/dpf-development-stack.md`, `ci/env.defaults` may be modified by the automation at runtime **in `openshift-dpf`**; the `doca-platform` build worktree is expected to carry generated release-prep files and the workaround commits.
- Exact hashes (do not retype or change): doca-installer `16200f28d105b0409be59fb6d2ad91718bbf2380ee919abaac817f290144ef4d`; deployment helper `bbb3d184b647cf619551dd2056bc39ba71d1c10c916c51c889d754f7c74da56d`; baseline upstream `d83dfab90dddcb38adf83595264828fc3d7a6bbf`; previous tag `v26.11.0-main.d83dfab.jsonfix.3`.
- Pinned DOCA bases (exact refs): `BASE_IMAGE=nvcr.io/nvidia/doca/dpf_containers:1.0.2-ubuntu22.04-distroless@sha256:a24dc748d0acc58bb878e4eb327f5430617fa6d426345fac52a5af60991a9edc`; `HOSTDRIVER_BASE_IMAGE=nvcr.io/nvidia/doca/doca:full-rt-3.5.0-host@sha256:3a87a20e79068821700b60fba30b439fe571afdde60738c9c200f24bc4c2a19f`.

## Review Focus

- **Upstream branch moved or was rewritten between fetch and build.** The run must build the SHA it fetched and recorded; a later movement is reported, never silently swapped.
- **Immutable tag exists with a different digest.** Publish aborts before any write; the run reports the conflicting ref and exits non-zero.
- **Same upstream SHA, changed workaround patches.** The run must rebuild as `N+1`, move the aliases and the PR — not skip as "already built".
- **Run killed mid-build or mid-publish.** The next run reuses verified archives, skips identical published digests, rebuilds the rest, and is not blocked by a stale lock.
- **Helm rejects the chart alias tag.** The chart alias is dropped with a warning; the run continues with image aliases and immutable tags.

---

### Task 0: Worktree and branch

**Files:** none (git only)

**Interfaces:**
- Produces: branch `feat/dpf-upstream-refresh` in a dedicated worktree; all later tasks commit there.

- [ ] **Step 1: Create an isolated worktree from upstream main**

Run:
```bash
cd /Users/itsoiref/work/go/src/github.com/openshift-dpf
git fetch upstream main
git worktree add ~/work/pi-projects/DPF/.worktrees/openshift-dpf-upstream-refresh \
  -b feat/dpf-upstream-refresh upstream/main
```

- [ ] **Step 2: Verify the worktree is clean and based on upstream main**

Run: `git -C ~/work/pi-projects/DPF/.worktrees/openshift-dpf-upstream-refresh status -sb`
Expected: `## feat/dpf-upstream-refresh...upstream/main` and no file changes.

---

### Task 1: Orchestrator scaffold, config, and pure state/tag functions

**Files:**
- Create: `ci/dpf-upstream-refresh/config.env`
- Create: `ci/dpf-upstream-refresh/lib.sh`
- Create: `ci/dpf-upstream-refresh/refresh.sh`
- Create: `ci/dpf-upstream-refresh/tests/run-tests.sh`
- Create: `ci/dpf-upstream-refresh/README.md`

**Interfaces:**
- Produces (all in `lib.sh`, called by every later task):
  - `dpf_log LEVEL MSG` — prints `[LEVEL] MSG` to stderr; `DEBUG` only when `DPF_DEBUG=true`.
  - `dpf_die MSG` — logs ERROR and exits 1.
  - `dpf_require_cmd CMD...` — exits 1 naming the first missing command.
  - `dpf_state_read FILE` — prints the file's JSON, or `{}` when absent.
  - `dpf_state_write FILE JSON` — atomic write (temp file + `mv`).
  - `dpf_state_get FILE KEY` — `jq -r` lookup, prints empty string when absent.
  - `dpf_patch_hash PATCH_DIR` — sha256 of `name<TAB>sha256sum` lines over sorted `*.patch`.
  - `dpf_train_prefix` — reads `git ls-remote` tag lines on stdin; prints `v<X.Y.Z>` of the highest semver matching `^v[0-9]+\.[0-9]+\.[0-9]+-latest-stable$`, or empty.
  - `dpf_compute_tag PREFIX SHA12 N` — prints `PREFIX-main.SHA12.jsonfix.N`.
  - `dpf_next_n STATE_FILE SHA12 PATCH_HASH [FORCE_N]` — prints `1` when the state's SHA differs; `state.n` when the SHA and patch hash match (a retry resumes the same immutable tag); `state.n + 1` when the patch hash differs or `FORCE_N=1`.
  - `dpf_should_skip STATE_FILE SHA12 PATCH_HASH` — exit 0 (skip) only when state SHA equals, `result == success`, `stage == report`, and patch hash equals; prints the reason either way.
  - `dpf_preflight` — requires ≥20 GB free, `docker info`, `skopeo`, `helm`, `gh`, `jq`, and a quay credential; exits 1 with one reason.
- Produces (in `refresh.sh`): `refresh.sh help` and `refresh.sh --help` print the subcommand list and exit 0.
- Consumes: nothing.

- [ ] **Step 1: Write the failing tests**

Create `ci/dpf-upstream-refresh/tests/run-tests.sh` with a `fail()` helper and these cases (each a function `test_<name>`, run in sequence, printing `PASS <name>`):

```bash
# 1) highest stable train wins, ignoring prerelease-free tags and other refs
printf '%s\n' refs/tags/v26.11.0-latest-stable refs/tags/v30.0.0-latest-stable \
  refs/tags/v30.1.0-latest-stable refs/tags/v30.1.0 refs/tags/v26.10.0-latest-stable \
  | dpf_train_prefix        # expect: v30.1.0
# 2) no matching tag -> empty output, rc 0
printf '%s\n' refs/tags/v1 refs/tags/v26.4-TEST-latest-stable | dpf_train_prefix  # expect: ""
# 3) tag composition
dpf_compute_tag v30.1.0 abc123def456 2   # expect: v30.1.0-main.abc123def456.jsonfix.2
# 4) N is stable on retry, resets on a new SHA, increments on a changed patch set
dpf_next_n "$state_same_build_success" "$SHA" "$PATCH"   # expect: 2 (same SHA+patch retries tag .2)
dpf_next_n "$state_same_build_success" "$SHA" "$PATCH" 1 # expect: 3 (FORCE_N rebuild)
dpf_next_n "$state_other_sha"          "$SHA" "$PATCH"   # expect: 1
dpf_next_n "$state_same_sha_new_patch" "$SHA" "deadbeef" # expect: 3
# 5) skip gating matrix
dpf_should_skip "$state_same_build_success" "$SHA" "$PATCH"          # expect rc 0
dpf_should_skip "$state_same_build_failed"  "$SHA" "$PATCH"          # expect rc 1
dpf_should_skip "$state_same_sha_stage_publish" "$SHA" "$PATCH"      # expect rc 1
dpf_should_skip "$state_same_sha_new_patch" "$SHA" "$PATCH"          # expect rc 1
# 6) patch hash is order- and mtime-independent
# two files named a.patch/b.patch hashed in reverse creation order -> same value
```

The test file creates its fixtures under `$(mktemp -d)` and traps removal.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL — `lib.sh` or functions not found.

- [ ] **Step 3: Implement `lib.sh`, `config.env`, and the `refresh.sh` help**

`config.env` (plain `KEY=value` lines, sourced by `refresh.sh`; every value overridable from the environment):

```bash
DPF_RUN_ROOT=${DPF_RUN_ROOT:-$HOME/work/pi-projects/DPF}
DPF_SOURCE_REPO=${DPF_SOURCE_REPO:-$HOME/work/go/src/github.com/doca-platform}
DPF_UPSTREAM_REMOTE=${DPF_UPSTREAM_REMOTE:-upstream}
DPF_UPSTREAM_BRANCH=${DPF_UPSTREAM_BRANCH:-public-main}
DPF_INPUTS_DIR=${DPF_INPUTS_DIR:-$DPF_RUN_ROOT/jsonfix-inputs}
DPF_STATE_FILE=${DPF_STATE_FILE:-$DPF_RUN_ROOT/state/dpf-daily.json}
DPF_ARTIFACTS_ROOT=${DPF_ARTIFACTS_ROOT:-$DPF_RUN_ROOT/artifacts}
DPF_WORKTREES_ROOT=${DPF_WORKTREES_ROOT:-$DPF_RUN_ROOT/.worktrees}
DPF_REGISTRY=${DPF_REGISTRY:-quay.io/itsoiref}
DPF_HELM_REGISTRY=${DPF_HELM_REGISTRY:-oci://quay.io/itsoiref}
DPF_IMAGE_ALIAS=${DPF_IMAGE_ALIAS:-jsonfix-latest}
DPF_CHART_ALIAS_SUFFIX=${DPF_CHART_ALIAS_SUFFIX:-jsonfix-latest}
DPF_OPENSHIFT_DPF=${DPF_OPENSHIFT_DPF:-/Users/itsoiref/work/go/src/github.com/openshift-dpf}
DPF_PR_REPO=${DPF_PR_REPO:-rh-ecosystem-edge/openshift-dpf}
DPF_PR_BASE=${DPF_PR_BASE:-main}
DPF_PR_BRANCH=${DPF_PR_BRANCH:-dpf/upstream-refresh}
DPF_PR_OWNER=${DPF_PR_OWNER:-tsorya}
DPF_PUSH_REMOTE=${DPF_PUSH_REMOTE:-origin}
DPF_DOC=${DPF_DOC:-docs/dpf-development-stack.md}
DPF_ENV_DEFAULTS=${DPF_ENV_DEFAULTS:-ci/env.defaults}
DPF_MIN_FREE_GB=${DPF_MIN_FREE_GB:-20}
DPF_DOCA_INSTALLER_SHA256=16200f28d105b0409be59fb6d2ad91718bbf2380ee919abaac817f290144ef4d
DPF_DEPLOYMENT_TOOL_SHA256=bbb3d184b647cf619551dd2056bc39ba71d1c10c916c51c889d754f7c74da56d
DPF_BASE_IMAGE=${DPF_BASE_IMAGE:-nvcr.io/nvidia/doca/dpf_containers:1.0.2-ubuntu22.04-distroless@sha256:a24dc748d0acc58bb878e4eb327f5430617fa6d426345fac52a5af60991a9edc}
DPF_HOSTDRIVER_BASE_IMAGE=${DPF_HOSTDRIVER_BASE_IMAGE:-nvcr.io/nvidia/doca/doca:full-rt-3.5.0-host@sha256:3a87a20e79068821700b60fba30b439fe571afdde60738c9c200f24bc4c2a19f}
```

Implement the functions with the exact signatures above. `dpf_train_prefix` may sort with `sed`+`sort -V` over extracted `v<X.Y.Z>` values; drop anything that is not `^v[0-9]+\.[0-9]+\.[0-9]+-latest-stable$`. `dpf_should_skip` compares with `jq -r` and must not create the state file.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh && shellcheck -S warning ci/dpf-upstream-refresh/*.sh ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: every `PASS <name>`, then no shellcheck output, rc 0.

- [ ] **Step 5: Commit**

```bash
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): add orchestrator scaffold and state helpers"
```

---

### Task 2: Workaround patches, input seeding, and `prepare`

**Files:**
- Create: `ci/dpf-upstream-refresh/workarounds/0001-hostdriver-jsonfix-overlay.patch`
- Create: `ci/dpf-upstream-refresh/workarounds/0002-hostagent-mlxconfig-fallback.patch`
- Modify: `ci/dpf-upstream-refresh/refresh.sh` (add `seed-inputs`, `prepare`)
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: `dpf_log`, `dpf_die`, `dpf_require_cmd`, `dpf_patch_hash` from Task 1.
- Produces:
  - `refresh.sh seed-inputs --from DIR` — copies `doca-installer` and `dpu-deployment-tool` into `$DPF_INPUTS_DIR`, writes `SHA256SUMS`, verifies both against the two constraints, exits 0.
  - `refresh.sh prepare --sha SHA [--rebuild]` — creates `$DPF_WORKTREES_ROOT/dpf-daily-<sha12>` from `origin`-independent `upstream/public-main` at exactly `SHA`, checks out branch `build/dpf-daily-<sha12>`, applies both patches, writes `$DPF_ARTIFACTS_ROOT/dpf-daily-<sha12>-jsonfix.<N>/run.json`, prints the run dir on stdout. `--rebuild` forces `N+1` for the same SHA and patch set.
  - `run.json` keys used by every later task: `sha`, `sha12`, `tag`, `prefix`, `n`, `patch_sha256`, `run_dir`, `worktree`, `result`, `stage`, `stages_done` (array).
- Testable failure contract: a patch conflict exits 2 (not 1) after writing `{"result":"needs-adaptation","stage":"prepare"}` into `run.json`.

- [ ] **Step 1: Generate the two patches from the existing jsonfix.3 worktree**

Run:
```bash
S=~/work/pi-projects/DPF/.worktrees/doca-platform-public-main-d83dfab-release-jsonfix
cd "$S"
git diff d83dfab90 9b927e548 -- .gitignore Dockerfile.hostdriver hostdriver-jsonfix \
  > <repo>/ci/dpf-upstream-refresh/workarounds/0001-hostdriver-jsonfix-overlay.patch
git diff d83dfab90 9b927e548 -- internal/provisioning/hostagent/util/dpu_mode.go \
  internal/provisioning/hostagent/util/dpu_mode_test.go \
  > <repo>/ci/dpf-upstream-refresh/workarounds/0002-hostagent-mlxconfig-fallback.patch
```

Verify each patch contains only the intended paths:
```bash
grep '^diff --git' ci/dpf-upstream-refresh/workarounds/*.patch
```
Expected: patch 1 lists `.gitignore`, `Dockerfile.hostdriver` and `hostdriver-jsonfix/*`; patch 2 lists only the two Go files.

- [ ] **Step 2: Write the failing tests**

Add to `tests/run-tests.sh`:
- `test_prepare_applies_cleanly`: in a temp clone of the local `doca-platform` (`git clone --no-checkout`, `git checkout d83dfab90`), run `prepare`; assert `hostdriver-jsonfix/README.md` and `Dockerfile.hostdriver` contain the overlay block, `internal/provisioning/hostagent/util/dpu_mode.go` contains `mlxconfig`, and the two files in `$DPF_INPUTS_DIR` match the seeded hashes. This test may use the local clone path and skip with `SKIP` when absent.
- `test_prepare_conflict_rc`: apply patch 1 to a tree where `Dockerfile.hostdriver` has been replaced with `echo changed`; assert rc 2 and `jq -r .result run.json` = `needs-adaptation`.
- `test_seed_inputs_hashes`: seed from a temp dir containing two dummy files whose hashes are overridden via env (`DPF_DOCA_INSTALLER_SHA256=...`), assert `SHA256SUMS` has two lines; seed again with a wrong hash and assert rc 1.
- `test_prepare_pins_sha`: in a temp repo with two commits on `public-main`, call `prepare --sha <first>`; after the branch advances, assert `git -C <worktree> rev-parse HEAD` equals the requested SHA and `run.json.sha` records it.

- [ ] **Step 3: Run the tests to verify they fail**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL — `prepare`/`seed-inputs` unknown.

- [ ] **Step 4: Implement `seed-inputs` and `prepare`**

`prepare` steps, in order: `git -C "$DPF_SOURCE_REPO" fetch "$DPF_UPSTREAM_REMOTE" "$DPF_UPSTREAM_BRANCH"`; verify `git rev-parse <SHA>`; create the worktree with `git -C "$DPF_SOURCE_REPO" worktree add -b build/dpf-daily-<sha12> <dir> <SHA>` (reuse it when it already exists and is clean); resolve the prefix with `git ls-remote --tags "$DPF_UPSTREAM_REMOTE" | sed 's#.*refs/tags/##' | dpf_train_prefix`, falling back to the previous tag's prefix; compute `N` with `dpf_next_n`; copy the two inputs and run `shasum -a 256 -c` on a generated `SHA256SUMS`; `git apply --3way --check` both patches, then apply; on failure write `needs-adaptation` and exit 2.

- [ ] **Step 5: Run the tests to verify they pass, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): add workaround patches, input seeding, prepare"
```

---

### Task 3: Release-prep generation

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh` (extend `prepare`)
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: the prepared worktree from Task 2.
- Produces: inside the worktree, a commit with message `build: prepare <tag> from public-main <sha12>` whose diff contains only:
  - `internal/release/manifests/defaults.yaml`
  - `dpuservices/storage/chart/values.yaml`
  - `deploy/charts/**/values.yaml` and `**/README.md` that previously carried the old tag
  - `hostdriver-jsonfix/README.md` (tag mentions only)
  - `build/defaults.yaml` when tracked (it is gitignored; must stay untracked)
- Produces: `run.json` gains `source_commit` (the new worktree HEAD).

- [ ] **Step 1: Write the failing test**

Add `test_release_prep_allowlist`: in the temp clone from Task 2 (patches applied), run the release-prep function with a fake `make` first on `PATH` that only creates `internal/release/manifests/defaults.yaml` with `quay.io/itsoiref/dpf-system:<tag>`; assert (a) the old tag string no longer appears under `deploy/charts dpuservices/storage/chart hostdriver-jsonfix/README.md`, (b) `git diff --name-only HEAD` is a subset of the allowlist, (c) rc 0. Add `test_release_prep_rejects_extra_files`: the fake `make` also writes `unexpected.txt`; assert rc 3 and nothing committed.

- [ ] **Step 2: Run the test to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL — release-prep function missing.

- [ ] **Step 3: Implement `dpf_release_prep` in `refresh.sh`**

Run inside the worktree:
```bash
make -j1 REGISTRY=quay.io/itsoiref UPSTREAM_REGISTRY=quay.io/itsoiref \
  HELM_REGISTRY=oci://quay.io/itsoiref UPSTREAM_HELM_REGISTRY=oci://quay.io/itsoiref \
  TAG=<tag> generate
```
Then, for each path in the allowlist, replace the previous tag string with the new tag using `perl -pi -e` (macOS-safe) and remove an empty `build/` from the index if tracked. Compute `git diff --name-only`; if any path is outside the allowlist, `git checkout -- .`, write `result=failed, stage=release-prep`, and exit 3. Commit with `--no-gpg-sign`. Record `source_commit` in `run.json`.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): generate release-prep commit with allowlist guard"
```

---

### Task 4: `check` and preflight

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: `dpf_should_skip`, `dpf_state_read`, `dpf_preflight`.
- Produces: `refresh.sh check` — fetches `upstream/public-main`, prints exactly one line:
  - `SKIP no new commits: <sha12> already built as <tag>` (exit 0)
  - `NEW <sha12> (previous <oldsha12|none>)` (exit 0)
  - `ERROR <reason>` (exit 1) for fetch failure, missing credentials, low disk, docker down.

- [ ] **Step 1: Write the failing test**

Add `test_check_skip_and_new`: create a bare remote, push a `public-main` branch with one commit, and set `DPF_SOURCE_REPO` to a clone with that remote as `upstream`; write a state file matching it (`result=success`, `stage=report`, same patch hash); assert `check` prints `SKIP` and rc 0. Add a commit and push; assert `NEW` and rc 0. Point `DPF_SOURCE_REPO` at a non-repo; assert `ERROR` and rc 1.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL — `check` unknown.

- [ ] **Step 3: Implement `check`**

Call `dpf_preflight`, then fetch and resolve `HEAD`. Use `dpf_should_skip`; on skip print the exact `SKIP` line. Otherwise print `NEW`. Never create state here.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): add check and preflight"
```

---

### Task 5: `build` (images + charts)

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Create: `ci/dpf-upstream-refresh/tests/fake-bin/make`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: `run.json` from Task 2/3 (`worktree`, `tag`, `run_dir`).
- Produces: `refresh.sh build [--only TARGETS]` — for each target in `hostdriver dpf-system storage-system storage-host bfb-registry keepalived cni-installer`, creates `<run_dir>/images/<target>.oci.tar` and `<target>-build-metadata.json` if absent or if its recorded SHA256 does not match; then packages the three charts into `<run_dir>/charts/`. Writes `<run_dir>/local-image-inventory.json` and `<run_dir>/local-chart-inventory.json` with `[{target,name,ref,archive_sha256,digest}]` and `[{name,version,archive_sha256}]`. Exit 4 on any build failure, recording `stage=build`, `result=failed`.
- Produces: `run.json` gains `images`, `charts` and `build_image` (the digest-pinned golang build image, reused by `verify`).

- [ ] **Step 1: Write the failing test**

Add `test_build_command_and_reuse`: with `PATH=tests/fake-bin:$PATH` and the fake `make` echoing its argv to a log and touching the expected archive path, run `build --only keepalived` twice; assert the first invocation contains `docker-build-keepalived`, `CACHE_ONLY=true`, `TAG=<tag>`, and `--output=type=oci`; assert the second invocation made no new call (archive reuse) when the recorded SHA matches, and did call when the archive is modified.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL.

- [ ] **Step 3: Implement `build`**

Images: `make -j1 -o docker-buildx-setup "DATE=<UTC ISO-8601>" REGISTRY=... UPSTREAM_REGISTRY=... HELM_REGISTRY=... UPSTREAM_HELM_REGISTRY=... TAG=<tag> BUILD_VPC=false PACKAGE_SOURCES=true PUSH=false CACHE_ONLY=true ARTIFACTS_DIR=<run_dir> CHARTSDIR=<run_dir>/charts RELEASE_MANIFEST_ENABLED=false BASE_IMAGE=<DPF_BASE_IMAGE> BUILD_IMAGE=<resolved golang digest> HOSTDRIVER_BASE_IMAGE=<DPF_HOSTDRIVER_BASE_IMAGE> "DOCKER_OUTPUT=--output=type=oci,dest=<archive> --metadata-file=<meta>" docker-build-<target>`. Resolve `BUILD_IMAGE` by reading `toolchain` from the worktree's `go.mod`, then `docker buildx imagetools inspect --format '{{json .Manifest}}' golang:<version>` for the digest; record both in `run.json.build_image`. Charts: `make helm-package-operator helm-package-dpu-networking helm-package-storage` with the same registry/tag env plus `CHARTSDIR=<run_dir>/charts`, `FULL_COMMIT=$(git -C <worktree> rev-parse HEAD)` and `DATE=<UTC ISO-8601>` (both are required by `hack/scripts/release-helm-package.sh`). Inventory via `jq` over the metadata files and `shasum`.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): build images and charts with archive reuse"
```

---

### Task 6: `verify`

**Files:**
- Create: `ci/dpf-upstream-refresh/verify-images.py`
- Create: `ci/dpf-upstream-refresh/verify-charts.py`
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: `<run_dir>/local-image-inventory.json`, `<run_dir>/local-chart-inventory.json`, the worktree.
- Produces: `refresh.sh verify` — runs, in order: focused Go tests in the pinned linux/amd64 image, image smokes, chart lint/offline render for both trust modes, `make release-check-airgap-bom`. Writes `<run_dir>/<check>.exit` for each and exits 5 on any non-zero, recording `stage=verify`.
- Both Python scripts: `python3 verify-images.py --run-dir DIR --registry REF --tag TAG` and `python3 verify-charts.py --run-dir DIR --worktree DIR --openshift-dpf DIR --tag TAG`; print `PASS ...` and exit 0/1.

- [ ] **Step 1: Port the scripts and write their failing tests**

Copy `verify-images.py` and `verify-charts.py` from `~/work/pi-projects/DPF/artifacts/dpf-public-main-d83dfab-jsonfix3-mlxconfig/`, replace the three hardcoded globals (`A`, `S`, `TAG`, and in `verify-charts.py` `P`) with argparse values. Add a test `test_verify_images_rejects_wrong_tag`: a fixture inventory whose `ref` tag differs from `--tag` must exit 1 with `wrong tag` on stderr; a correct one exits 0.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL.

- [ ] **Step 3: Implement `verify`**

Focused tests: `docker run --rm -v <worktree>:/src -w /src <run.json.build_image> go test ./internal/provisioning/hostagent/util/...`. Smokes: `provisioning --help` on both built system platforms, `hostagent --help`, `doca-installer --version`, `bash -n /usr/share/doca-installer/dpu-deployment-tool`, package inventory contains `doca-installer`. Charts: `helm lint` each `<run_dir>/charts/*.tgz`, offline `helm template` for `hostdriver` and both trust-mode `DPFOperatorConfig` renders against `$DPF_OPENSHIFT_DPF/manifests/post-installation`. BOM: `make release-check-airgap-bom` in the worktree.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): verify images, charts, tests and BOM"
```

---

### Task 7: `publish` and aliases

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Create: `ci/dpf-upstream-refresh/tests/fake-bin/skopeo`
- Create: `ci/dpf-upstream-refresh/tests/fake-bin/helm`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: verified inventories and archives.
- Produces: `refresh.sh publish` — preflights every destination immutable ref, copies archives with `skopeo copy --all --preserve-digests`, pulls each platform back by digest, then moves the image aliases and (when Helm accepts) the chart alias. Writes `<run_dir>/published-image-inventory.json` and `published-chart-inventory.json`; exit 6 on conflict or copy failure, recording `stage=publish`.
- Conflict contract: an existing immutable ref with a different manifest digest prints `CONFLICT <ref>` and aborts before any write.

- [ ] **Step 1: Write the failing tests**

With a fake `skopeo` that serves canned `inspect` output from fixture files:
- `test_publish_conflict_aborts_first`: first destination has a differing digest; assert `CONFLICT` and that no copy command was logged.
- `test_publish_skips_identical`: existing identical digest; assert the copy was skipped and the run succeeds.
- `test_alias_failure_is_warning`: fake `helm`/`skopeo` fails only the chart alias copy; assert rc 0, a `WARN chart alias` line, and the image aliases still moved.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL.

- [ ] **Step 3: Implement `publish`**

Use `docker buildx imagetools inspect --raw <ref>` for image manifests (as the manual scripts did) and `skopeo copy --all --preserve-digests docker://<immutable-ref> docker://<alias-ref>` for aliases. For charts: `helm push <tgz> oci://quay.io/itsoiref`, then registry-level alias copy via `skopeo copy --all docker://quay.io/itsoiref/<chart>:<tag> docker://quay.io/itsoiref/<chart>:<alias>`; run `helm pull oci://... --version <alias>` in the run dir; on failure log `WARN chart alias` and continue with images only. Verify pullbacks by digest.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): publish with conflict preflight and aliases"
```

---

### Task 8: `pr` — pin bump, doc, push, draft PR

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Create: `ci/dpf-upstream-refresh/templates/pr-body.md`
- Create: `ci/dpf-upstream-refresh/tests/fake-bin/gh`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: published inventories, `run.json`, `$DPF_OPENSHIFT_DPF`.
- Produces: `refresh.sh pr [--body FILE]` — creates a detached worktree of `upstream/main` at `$DPF_WORKTREES_ROOT/dpf-daily-openshift-dpf-<sha12>`; rewrites the `DPF_VERSION=` line and the `# Custom ...` comment line in `ci/env.defaults`; writes the generated block in `$DPF_DOC`; commits; force-pushes `HEAD:refs/heads/$DPF_PR_BRANCH` to `$DPF_PUSH_REMOTE`; creates or edits one draft PR. Exit 7 on push/PR failure, recording `stage=pr`.
- Doc contract: content between `<!-- BEGIN dpf-refresh:generated -->` and `<!-- END dpf-refresh:generated -->` is replaced; the prose above it is preserved.
- Produces: `run.json` gains `pr_url`.

- [ ] **Step 1: Write the failing tests**

With a fake `gh` logging argv and a fixture `ci/env.defaults` + doc:
- `test_pr_env_rewrite`: after `pr`, the fixture has `DPF_VERSION=${DPF_VERSION:-v30.1.0-main.<sha12>.jsonfix.1}` and the comment contains `v30.1.0-main` and `docs/dpf-development-stack.md`.
- `test_pr_doc_block_replaced`: prose above the markers is unchanged; the block contains the tag and digests.
- `test_pr_updates_existing`: fake `gh pr list` returns a number; assert `gh pr edit <n>` is called, not `gh pr create`.
- `test_pr_only_allowed_paths`: `git diff --name-only` contains only `ci/env.defaults`, `$DPF_DOC`, and (when adaptation happened) `ci/dpf-upstream-refresh/workarounds/*.patch`; otherwise rc 8.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL.

- [ ] **Step 3: Implement `pr` and the templates**

PR body: title `DPF development stack: public-main <sha12> (<tag>)`, draft, base `main`, head `$DPF_PR_OWNER:$DPF_PR_BRANCH`; sections: Source, Release, Verification, Digests, Workarounds (with a `CHANGED` marker when patch hashes differ from the previous state), Rollback. Generate it from `run.json`; if `--body FILE` is passed, use that file instead (the agent enriches it). Use `gh pr list --repo "$DPF_PR_REPO" --head $DPF_PR_OWNER:$DPF_PR_BRANCH --state open --json number` and `gh pr edit`/`gh pr create`.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): update pin/docs and maintain one draft PR"
```

---

### Task 9: `report`, locking, `run`, `dry-run`, cleanup

**Files:**
- Modify: `ci/dpf-upstream-refresh/refresh.sh`
- Modify: `ci/dpf-upstream-refresh/tests/run-tests.sh`

**Interfaces:**
- Consumes: all prior stages.
- Produces:
  - `refresh.sh report` — writes `$DPF_STATE_FILE` atomically with `{last_built_sha, tag, built_at, result, stage, patch_sha256, pr_url, images, charts, last_run_at, consecutive_failures}` and prints a summary block.
  - `refresh.sh run [--dry-run] [--rebuild] [--sha SHA]` — takes a lock at `$DPF_RUN_ROOT/state/.lock` by creating it with the current PID inside; if the PID is alive, prints `BUSY` and exits 0; if the PID is dead, removes the stale lock and takes it; stages: `check → prepare → build → verify → publish → pr → report`; `--dry-run` stops after `verify` and writes `result=dry-run`.
  - `refresh.sh cleanup` — deletes `images/*.oci.tar` after a verified publish; prunes run dirs and worktrees older than 14 days when `result == success`.
- Produces: exit codes 0 success/skip/busy, 1 preflight, 2 needs-adaptation, 3 release-prep, 4 build, 5 verify, 6 publish, 7 pr.

- [ ] **Step 1: Write the failing tests**

- `test_lock_busy`: pre-create the lock dir with a live PID; assert `BUSY` and rc 0.
- `test_stale_lock_taken_over`: lock dir with a dead PID; assert the run proceeds and the lock is removed on exit.
- `test_dry_run_stops_after_verify`: fake stages via `PATH` stubs; assert `publish` and `pr` stubs were never called, state `result=dry-run`.
- `test_cleanup_keeps_metadata`: run dir with archives + inventories; `cleanup` removes `*.tar` but keeps `*.json`.
- `test_failure_writes_consecutive_failures`: two failed runs for the same SHA increment the counter; a success resets it.

- [ ] **Step 2: Run to verify it fails**

Run: `bash ci/dpf-upstream-refresh/tests/run-tests.sh`
Expected: FAIL.

- [ ] **Step 3: Implement the orchestration**

State writes use `dpf_state_write`; the lock is removed by a `trap EXIT`. A stage that writes `result=failed` records its exit code in state. `run` re-reads `run.json` and skips stages already completed for the same tag within the same run dir (resumability). `--dry-run` marks `stage=verify`, `result=dry-run`.

- [ ] **Step 4: Run tests, then commit**

```bash
bash ci/dpf-upstream-refresh/tests/run-tests.sh
git add ci/dpf-upstream-refresh
git commit --no-gpg-sign -m "feat(dpf-refresh): orchestrate run, dry-run, locking and cleanup"
```

---

### Task 10: Agent skill, README, and doc rename

**Files:**
- Create: `.agents/skills/dpf-upstream-refresh/SKILL.md`
- Modify: `ci/dpf-upstream-refresh/README.md`
- Modify: `ci/env.defaults` (comment + link to the renamed doc)
- Rename: `docs/dpf-26.11-development-stack.md` → `docs/dpf-development-stack.md`
- Test: `shellcheck` on the scripts; `make validate-env-files`

**Interfaces:**
- Consumes: every subcommand and exit code from Tasks 1–9.
- Produces: a provider-neutral skill that the scheduled agent reads from `upstream/main`.

- [ ] **Step 1: Write the skill**

Frontmatter: `name: dpf-upstream-refresh`, one-line `description`. Body sections:
1. When to run (`refresh.sh run`; `--dry-run` during validation).
2. The agent's judgment points, and only these: edit Go/overlay source when `prepare` exits 2, regenerate the two patch files, re-run `prepare`; write the PR prose and pass `--body`; decide nothing about tags, digests or files outside the allowed set.
3. Long steps run as background commands with `timeout` set well above 60 minutes and are awaited; never block on a prompt.
4. Forbidden: merging, force-pushing main, pushing to NVIDIA, editing `.agents/` or `ci/dpf-upstream-refresh/*.sh`, overwriting tags, printing credentials.
5. Failure reporting: exit code → one-line summary to the thread plus a push notification.
6. A note that scripts/skill are read from `upstream/main`, never the rolling branch.

- [ ] **Step 2: Rename the doc and update the pin comment**

Run:
```bash
git mv docs/dpf-26.11-development-stack.md docs/dpf-development-stack.md
```
Update the title and the `v26.11` prose to the current train (`v30.1.0`), and update the two lines in `ci/env.defaults` above `DPF_VERSION` to name the train and `docs/dpf-development-stack.md`. Wrap the release-contents/digests section in `<!-- BEGIN dpf-refresh:generated -->` and `<!-- END dpf-refresh:generated -->` markers, leaving the hand-written intent/source prose above them; from then on `refresh.sh pr` replaces only that block.

- [ ] **Step 3: Validate**

Run:
```bash
make validate-env-files
bash ci/dpf-upstream-refresh/tests/run-tests.sh
shellcheck -S warning ci/dpf-upstream-refresh/*.sh
```
Expected: all pass; `validate-env-files` prints no template/default mismatch.

- [ ] **Step 4: Commit**

```bash
git add .agents/skills/dpf-upstream-refresh ci/dpf-upstream-refresh ci/env.defaults docs
git commit --no-gpg-sign -m "feat(dpf-refresh): add agent skill, README and train-neutral doc"
```

---

### Task 11: T3 scheduled task

**Files:** none (T3 tooling)

**Interfaces:**
- Consumes: the merged skill on `upstream/main` (Task 10 merged before this task runs in production).
- Produces: one T3 scheduled task firing daily at 10:00 local.

- [ ] **Step 1: Create the scheduled task**

Call `schedule_task` with:
```json
{
  "title": "DPF upstream refresh",
  "prompt": "Run the DPF upstream refresh workflow. In /Users/itsoiref/work/go/src/github.com/openshift-dpf run `git fetch upstream main`. Materialize the workflow from upstream/main (never from the checked-out branch): if ~/work/pi-projects/DPF/.worktrees/dpf-refresh-scripts exists, run `git -C that reset --hard upstream/main`; otherwise `git worktree add --detach ~/work/pi-projects/DPF/.worktrees/dpf-refresh-scripts upstream/main`. Read `.agents/skills/dpf-upstream-refresh/SKILL.md` and run `.worktrees/dpf-refresh-scripts/ci/dpf-upstream-refresh/refresh.sh`. Run `check` first; if it prints SKIP, report that line and stop. Otherwise run `run`, executing long steps as background commands and awaiting them. If it exits 2, adapt the workaround patches per the skill and re-run once. Report a concise summary (SHA, tag, PR URL or failure reason) and send a push notification.",
  "schedule": {"type": "fixed_time", "timeOfDay": "10:00"},
  "bindToCurrentThread": false,
  "freshSession": true,
  "enabled": false
}
```

The task starts **paused**; Task 12 enables it after the first supervised run, so a schedule never fires against unmerged workflow changes.

- [ ] **Step 2: Validate with a dry run**

Call `run_scheduled_task_now` with the returned task id, then read the produced thread. Expected: the run reaches `dry-run` (no publish, no PR), or reports `SKIP`; no approval prompt appears. If a prompt appears, stop and report — do not enable the schedule silently.

- [ ] **Step 3: Record the task id**

Add the task id and its thread link to `ci/dpf-upstream-refresh/README.md` and commit.

```bash
git add ci/dpf-upstream-refresh/README.md
git commit --no-gpg-sign -m "docs(dpf-refresh): record scheduled task id"
```

---

### Task 12: First real run and PR

**Files:** none (operational validation)

**Interfaces:**
- Consumes: everything above.
- Produces: first published tag `v30.1.0-main.<sha12>.jsonfix.1`, aliases, and one draft PR.

- [ ] **Step 1: Run for real with supervision**

Run: `ci/dpf-upstream-refresh/refresh.sh run`
Expected: exit 0, `report` prints the new tag, seven image digests, three chart digests and a PR URL.

- [ ] **Step 2: Verify externally**

```bash
skopeo inspect --raw docker://quay.io/itsoiref/dpf-system:<tag> | jq -r .mediaType
skopeo inspect --raw docker://quay.io/itsoiref/dpf-system:jsonfix-latest | jq -r .mediaType
gh pr view <number> --repo rh-ecosystem-edge/openshift-dpf --json isDraft,files,title
```
Expected: both manifests resolve; the PR is a draft; `files` is exactly `ci/env.defaults`, `docs/dpf-development-stack.md`, plus `ci/dpf-upstream-refresh/workarounds/*` only if adaptation occurred.

- [ ] **Step 3: Verify idempotence**

Run: `ci/dpf-upstream-refresh/refresh.sh check`
Expected: `SKIP no new commits: <sha12> already built as <tag>`.

- [ ] **Step 4: Enable the schedule**

Call `schedule_task` with `scheduledTaskId` set to the Task 11 id and `enabled: true`. Confirm the returned next run time is the next 10:00 local.

- [ ] **Step 5: Commit any state/docs corrections and report**

If Step 2 revealed a wrong docs value, fix the generator and re-run `pr`; commit the fix with a message naming the tag.
