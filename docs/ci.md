# Continuous integration without GitHub Actions minutes

Éric, 2026-12-09 (h-6v610): « je veux dépenser 0 sur github actions ». The quality gate of
hatch-cli runs on our own machines: Forge starts it, hatch01 runs it. GitHub Actions is not
needed for a pull request any more. The model is hatch-control's (`scripts/ci-local.sh` and
`docs/ci.md` of PR #134), itself pap-admin's (vdp-m096).

## The gate: `scripts/ci-local.sh`

`scripts/ci-local.sh` runs every command of `.github/workflows/ci.yml` in two hatch-run
allocations (the city's `~/portharbour/docs/hatch-run.md`), one after the other, on the exact tree
of the checkout, with the image `golang:1.26.1-bookworm@sha256:ab3d6955…` (Go 1.26.1, which
satisfies go.mod's `go 1.25.3`, plus bash, git and gcc, which `-race` needs):

| Part | ci.yml | Steps |
| --- | --- | --- |
| `test` | the `go test` step of job `test` | git setup, `go test ./... -race -v`, parity test of the gate (`scripts/test_ci_local.sh`) |
| `workflows` | the `Lint workflows (actionlint)` step | git setup, `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12` on every workflow of `.github/workflows` (`release.yml` included) |

Every step of a part runs, whatever the previous ones gave, so a red run names every failing
step. No code of the tested tree runs on Forge: the script only reads git and starts hatch-run.

Measured on hatch01 on 2026-12-09 (4000 MHz, 6 GiB, the defaults): `go test
./... -race -v` 35 s (72 packages, no test skipped, the modules are downloaded in the allocation),
the parity test 1 s, actionlint 4 s. The two parts one after the other took 49 s with the
allocations' start-up. Each part has a hatch-run `--timeout` of 15 min (`CI_LOCAL_TIMEOUT`), far
above what it needs and, for two parts, under the 57 min after which the city's `ci-local-run`
stops a `timeout_min` 60 run.

### Why there is a `.ci-local/base.patch`

hatch-run hands the allocation a `git archive` of a commit: no `.git`, no history. actionlint
finds the project it lints by walking up to the first `.git`, and GitHub's runner checks a
repository out. So the commit given to hatch-run is HEAD's tree plus one file,
`.ci-local/base.patch`: `git diff --binary` from the merge-base with `origin/main` to the tree.
In the allocation, `setup_git` (the first step of every part) removes the file, runs `git init`,
commits the tree, reverses the patch to get the tree of `origin/main`, and builds two commits:
`refs/remotes/origin/main` (that tree) and HEAD (the tree) on top of it. On `origin/main` itself
there is no patch and HEAD is `origin/main`.

The commit is built in a throwaway index and written to the object store of the checkout, the
way `hatch-run --arbre` does; no ref points at it, `git gc` collects it. A dirty checkout runs its
snapshot (tracked edits and untracked files, `.gitignore` respected).

### Differences with ci.yml, on purpose

- `actions/checkout` and `actions/setup-go` are the image and the archive.
- The two commands of ci.yml are in two parts, hence two allocations; ci.yml has one job. The
  workflow lint is a part of its own so that `--only workflows` iterates on a workflow file in a
  few seconds.
- The `test` part ends with `scripts/test_ci_local.sh`, which is not in ci.yml.
- The image is a plain `golang:bookworm`, without the tools a GitHub runner brings (docker, node,
  gh…); no test of this repository needs them (none was skipped in the measured run).

`scripts/test_ci_local.sh` reds the gate (so a pull request) when a `run:` command of ci.yml is
missing from the gate, when ci.yml uses an action the gate does not know how to replace, or when
ci.yml gets a trigger other than `workflow_dispatch`. It also runs the whole script against a
fixture repository with a fake hatch-run: GREEN, RED with the step named, no verdict (ERROR), a
failed hatch-run behind a green verdict line (RED), `--only` (PARTIAL; a part named twice runs
once and is not a false GREEN, h-6v610.6), `origin/main` itself (no patch), a dirty checkout, and,
in the allocation side, the rebuilt `origin/main` having the same tree id as the fixture's base
(binary and mode changes included).

```bash
scripts/ci-local.sh                         # the whole gate on HEAD (a dirty tree runs its snapshot)
scripts/ci-local.sh --only workflows        # one part while iterating: PARTIAL, never a gate
scripts/ci-local.sh --print-script test     # what one allocation runs
scripts/ci-local.sh --dry-run               # the hatch-run commands, nothing started
CI_LOCAL_LOG_DIR=~/ci-logs scripts/ci-local.sh   # keep the job logs
CI_LOCAL_PARALLEL=1 scripts/ci-local.sh     # the allocations side by side
```

It needs `origin/main` in the checkout (`git fetch origin`) and runs where `bin/hatch-run` works
(Forge, with the hatch-run gate key). The last line is `ci-local: GREEN <sha> in <duration>`,
`ci-local: RED <part>:<step>,… <sha>`, `ci-local: ERROR no verdict from <part> (hatch-run) <sha>` or
`ci-local: PARTIAL …`. Exit codes: 0 green (or partial), 1 red, 2 usage error or a part that came
back without its verdict (hatch-run infrastructure: neither green nor red, run it again), 130/143
on INT/TERM. A red run ends with the last 60 lines of each failing step, above the summary.

Environment: `CI_LOCAL_HATCH_RUN`, `CI_LOCAL_RIG` (default `hatch/cli`, see below),
`CI_LOCAL_IMAGE`, `CI_LOCAL_LOG_DIR`, `CI_LOCAL_TIMEOUT`, `CI_LOCAL_CPU`, `CI_LOCAL_MEMORY`,
`CI_LOCAL_PARALLEL`.

### The rig name

hatch-run finds a rig's clone in the city's `site.toml`, or else in `/Users/cstar/rigs/<rig>`.
hatch-cli is not a rig of its own (the rig `hatch` is hatch-api); its clone is
`/Users/cstar/rigs/hatch/cli`. The script runs hatch-run with `--rig hatch/cli`, which resolves
to that clone, where the commit given to hatch-run lives.

## From the gate to the pull request and merge-gate

The city's `bin/ci-local-run` (po-7698, used by dub-studio, verdicite-pap and hatch-control) owns
the runs. For hatch-cli it needs, from the city (a change of the city, not of this repository), an
entry in its `RIGS` like hatch-control's:

```python
'hatch-cli': {'script': 'scripts/ci-local.sh', 'timeout_min': 30, 'memory': '2G', 'rig': 'hatch',
              'dir': 'hatch/cli', 'repo': 'EscapeVelocityOperations/hatch-cli',
              'status': True, 'poll': True},
```

`timeout_min` has to cover the two parts one after the other (49 s measured, 2 × 15 min at worst,
plus the 3 minutes the script keeps back); `memory` is for the script only (it waits for
hatch-run).

Once that is in service, as for hatch-control: the script is taken from `origin/main`, never from
the pull request, and runs on the PR head merged onto `origin/main` in a detached worktree; it
publishes the commit status `ci-local` on the head (`pending`, then `success` or `failure`,
`error` after a timeout; a red run leaves a PR comment with the end of its log), its timer starts
the run of each new head of an open pull request of the repository, and `bin/merge-gate` reads
`ci-local` in `statusCheckRollup` like any check.

**Until then**, no `ci-local` status is published and the workflow does not run on pull requests:
a head has **no check at all**, and merge-gate reads the CI as « absent ». Do not ask for a merge,
nor record a merge grant, for a head that has no `ci-local` SUCCESS status: run the gate on that
head first (`scripts/ci-local.sh` on a checkout of the merge of the head onto `origin/main`) and
publish its result as the commit status `ci-local`.

## GitHub Actions

`.github/workflows/ci.yml` runs on `workflow_dispatch` only: no run on `push` or on pull
requests, so no minutes. The file stays as the list of commands the parity test holds the gate
to; `gh workflow run CI --repo EscapeVelocityOperations/hatch-cli` runs it by hand (it uses
Actions minutes, to be done sparingly).

### `release.yml` is not moved, and why

`.github/workflows/release.yml` runs on the push of a tag `v*`, not on pull requests: it is not
part of the gate and costs minutes only when a version is released. It stays as it is (the gate
lints it with actionlint, `scripts/release_workflow_test.go` guards its content) because its
`darwin` jobs run on `macos-latest` on purpose: signing and notarizing the macOS binaries
(`codesign`, `security`, `ditto`, `xcrun notarytool`, h-6ewk) need macOS tools that hatch01 (Linux)
does not have. GitHub bills a macOS minute ten times a Linux one against the free quota, so a
release is the one place where this repository can still use Actions minutes.

If even that has to be 0: a release built on hatch01 (the Go binaries cross-compile with
`CGO_ENABLED=0`, the `linux` ones are done there as they are) and the two `darwin` binaries signed
and notarized on a Mac of ours, then published with `gh release create`, is a separate change of
the release process, to decide before it is done.
