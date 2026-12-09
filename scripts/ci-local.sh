#!/usr/bin/env bash
# scripts/ci-local.sh -- the quality gate of hatch-cli without GitHub Actions minutes (h-6v610.3).
#
# Runs on Forge. Every command of .github/workflows/ci.yml runs on hatch01, in two hatch-run
# allocations started one after the other (side by side with CI_LOCAL_PARALLEL=1), on the exact
# tree of the checkout:
#
#   test       the Go tests of the `test` job (`go test ./... -race -v`) and the parity test of
#              this very script
#   workflows  the `Lint workflows (actionlint)` step of the `test` job, on every workflow of
#              .github/workflows (release.yml included)
#
# No code of the tested tree runs on Forge: this script only reads git and starts hatch-run.
# merge-gate runs it through the city's bin/ci-local-run, which takes the script from
# origin/main (never from the PR) and runs it in a detached worktree at the PR head merged onto
# origin/main. docs/ci.md says how the result reaches merge-gate and the PR.
#
#   scripts/ci-local.sh [--repo DIR] [--only test,workflows] [--dry-run]
#   scripts/ci-local.sh --print-script <part>   the script one allocation runs (no git needed;
#                                               scripts/test_ci_local.sh)
#
# Every step of a part runs, whatever the previous ones gave, so a red run names every failing
# step. Each step ends with a line "@@@ci-local step <part> <step> exit=<n> <s>s".
#
# The allocation gets a `git archive` of a commit: no .git, no history, while actionlint looks for
# the repository it lints (it walks up to the first `.git`) and the tests may run git. So the
# commit handed to hatch-run is HEAD's tree (plus the changes of a dirty checkout) with one more
# file, .ci-local/base.patch, the diff from the merge-base with origin/main. The allocation
# rebuilds two commits from it: origin/main (the tree with the patch reversed) and HEAD on top of
# it, the repository a runner of GitHub would have had. The commit is written to the object store
# of the checkout, like `hatch-run --arbre` does; no ref points at it.
#
# Exit codes: 0 green | 1 a step failed | 2 usage error, or a part came back without its
# verdict (hatch-run infrastructure, lost log): neither green nor red, run it again
# | 130/143 INT/TERM. The last stdout line is "ci-local: GREEN <sha> in <duration>",
# "ci-local: RED <part>:<step>,... <sha>", "ci-local: ERROR <reason> <sha>", or
# "ci-local: PARTIAL ..." when --only left a part out (never a merge gate).
#
# Environment:
#   CI_LOCAL_HATCH_RUN   hatch-run executable (default /Users/cstar/portharbour/bin/hatch-run)
#   CI_LOCAL_RIG         the --rig of hatch-run (default hatch/cli: hatch-run looks the path of a
#                        rig that is not in the city's site.toml up in /Users/cstar/rigs/<rig>,
#                        and hatch-cli is the checkout rigs/hatch/cli)
#   CI_LOCAL_IMAGE       image of the allocations, pinned by digest (default: see IMAGE below)
#   CI_LOCAL_LOG_DIR     where the job logs are kept (default: a temporary directory, removed at
#                        the end; the logs are printed to stdout anyway)
#   CI_LOCAL_TIMEOUT     hatch-run --timeout of each part (default 15m, see docs/ci.md; the two
#                        parts one after the other stay under the 57 min after which the city's
#                        ci-local-run stops a timeout_min=60 run)
#   CI_LOCAL_CPU         hatch-run --cpu in MHz (default 4000, hatch-run caps it at 8000)
#   CI_LOCAL_MEMORY      hatch-run --memory in MB (default 6144, hatch-run caps it at 12288)
#   CI_LOCAL_PARALLEL=1  start the allocations side by side. Off by default: hatch01 has no cap
#                        on simultaneous jobs and other rigs use it too (charpentier, 2026-12-09)
set -u -o pipefail

RIG=${CI_LOCAL_RIG:-hatch/cli}
# golang:1.26.1-bookworm, the index digest read from Docker Hub on 2026-12-09 (the image of
# hatch-control's gate). go.mod says `go 1.25.3`, which Go 1.26.1 satisfies without downloading a
# toolchain. Debian bookworm brings bash, git and gcc, which `go test -race` needs.
IMAGE=${CI_LOCAL_IMAGE:-golang:1.26.1-bookworm@sha256:ab3d6955bbc813a0f3fdf220c1d817dd89c0b3f283777db8ece4a32fe7858edd}
HATCH_RUN=${CI_LOCAL_HATCH_RUN:-/Users/cstar/portharbour/bin/hatch-run}
TIMEOUT=${CI_LOCAL_TIMEOUT:-15m}
CPU=${CI_LOCAL_CPU:-4000}
MEMORY=${CI_LOCAL_MEMORY:-6144}
PARALLEL=${CI_LOCAL_PARALLEL:-0}
ALL_PARTS=(test workflows)
PATCH_PATH=.ci-local/base.patch

usage() {
  sed -n '2,/^set -u/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
}

die() { printf 'ci-local: %s\n' "$*" >&2; exit 2; }

REPO=""
ONLY=""
DRY_RUN=0
PRINT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ $# -ge 2 ] || die "--repo needs a directory"; REPO=$2; shift 2 ;;
    --repo=*) REPO=${1#--repo=}; shift ;;
    --only) [ $# -ge 2 ] || die "--only needs a list"; ONLY=$2; shift 2 ;;
    --only=*) ONLY=${1#--only=}; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --print-script) [ $# -ge 2 ] || die "--print-script needs a part"; PRINT=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1 (--help)" ;;
  esac
done

# The allocation side. $1 = part, $2 = the commit under test. cwd is the tree (/src).
# shellcheck disable=SC2016 # expanded in the allocation, not here
PRELUDE='set -u
PART=$1
export CI=true GITHUB_SHA=$2
failed=()
step() {
  local name=$1 t0=$SECONDS status=0
  shift
  printf "\n=== ci-local %s: %s ===\n" "$PART" "$name"
  "$@" || status=$?
  printf "@@@ci-local step %s %s exit=%s %ss\n" "$PART" "$name" "$status" "$((SECONDS - t0))"
  [ "$status" = 0 ] || failed+=("$name")
}
# /src is a `git archive`: no repository. actionlint finds the project it lints by walking up to
# the first `.git`, and a runner of GitHub checks the repository out. Rebuild the two commits that
# matter from .ci-local/base.patch, the diff from the merge-base with origin/main: origin/main is
# the tree with the patch reversed, HEAD (the tree as it is) sits on top of it. No patch: HEAD is
# origin/main.
setup_git() {
  local patch tree_head tree_base base head
  patch=$(mktemp) || return
  export GIT_AUTHOR_NAME=ci-local GIT_AUTHOR_EMAIL=ci-local@hatch01 GIT_COMMITTER_NAME=ci-local GIT_COMMITTER_EMAIL=ci-local@hatch01
  if [ -f '"$PATCH_PATH"' ]; then
    mv -f '"$PATCH_PATH"' "$patch" && rmdir .ci-local || return
  fi
  git init -q -b main . || return
  # hatch-run gives the image a HOME of /src/.hatch-home when it has none: not part of the tree.
  printf "/.hatch-home/\n" >>.git/info/exclude
  git add -f -A -- . ":(exclude).hatch-home" && tree_head=$(git write-tree) || return
  if [ -s "$patch" ]; then
    git apply -R --index "$patch" || return
    tree_base=$(git write-tree) || return
    base=$(git commit-tree "$tree_base" -m "ci-local: origin/main") || return
    head=$(git commit-tree "$tree_head" -p "$base" -m "ci-local: head") || return
  else
    head=$(git commit-tree "$tree_head" -m "ci-local: head") || return
    base=$head
  fi
  git update-ref refs/remotes/origin/main "$base" && git reset -q --hard "$head"
}
echo "@@@ci-local part $PART start $(date -u +%FT%TZ) tree $(pwd) $(go version)"
'

# The `go test` step of the `test` job of ci.yml, then the parity test of this script, which reds
# the gate when a command of ci.yml is missing from it.
# shellcheck disable=SC2016
PART_TEST='step git-setup setup_git
step go-test go test ./... -race -v
step ci-local-parity bash scripts/test_ci_local.sh
'

# The `Lint workflows (actionlint)` step of the `test` job of ci.yml. actionlint is built and run
# by `go run` with the image's Go, which replaces actions/setup-go.
# shellcheck disable=SC2016
PART_WORKFLOWS='step git-setup setup_git
step actionlint go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12
'

# shellcheck disable=SC2016
EPILOGUE='if [ ${#failed[@]} -eq 0 ]; then
  echo "@@@ci-local part $PART GREEN"
else
  echo "@@@ci-local part $PART RED ${failed[*]}"
  exit 1
fi
'

part_body() {
  case "$1" in
    test) printf '%s' "$PART_TEST" ;;
    workflows) printf '%s' "$PART_WORKFLOWS" ;;
  esac
}

# The whole script of one allocation. Printed, not built with $(part_body): a command
# substitution drops the trailing newline of the last step, which would glue it to the epilogue.
alloc_script() {
  printf '%s\n%s\n%s' "$PRELUDE" "$(part_body "$1")" "$EPILOGUE"
}

if [ -n "$PRINT" ]; then
  case " ${ALL_PARTS[*]} " in *" $PRINT "*) ;; *) die "unknown part: $PRINT (${ALL_PARTS[*]})" ;; esac
  alloc_script "$PRINT"
  exit 0
fi

if [ -z "$REPO" ]; then
  REPO=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel 2>/dev/null) || die "no --repo and no git checkout around $0"
fi
if [ ! -f "$REPO/go.mod" ] || [ ! -f "$REPO/.github/workflows/ci.yml" ] || ! grep -q '^module github.com/EscapeVelocityOperations/hatch-cli$' "$REPO/go.mod"; then
  die "$REPO is not a hatch-cli checkout"
fi

# The parts to run, in the order of ALL_PARTS, each once: a part named twice in --only
# (`--only test,test`) is one part, so a list that only looks as long as ALL_PARTS is never
# taken for the whole gate (h-6v610.6: it gave a false GREEN).
PARTS=("${ALL_PARTS[@]}")
if [ -n "$ONLY" ]; then
  PARTS=()
  IFS=, read -r -a wanted <<<"$ONLY"
  for part in "${ALL_PARTS[@]}"; do
    for w in "${wanted[@]}"; do
      if [ "$w" = "$part" ]; then
        PARTS+=("$part")
        break
      fi
    done
  done
  for w in "${wanted[@]}"; do
    case " ${ALL_PARTS[*]} " in *" $w "*) ;; *) die "unknown part: $w (${ALL_PARTS[*]})" ;; esac
  done
fi

SHA=$(git -C "$REPO" rev-parse HEAD) || die "git rev-parse HEAD failed in $REPO"
git -C "$REPO" rev-parse --verify -q 'origin/main^{commit}' >/dev/null || die "origin/main not found in $REPO (git fetch origin)"
BASE=$(git -C "$REPO" merge-base origin/main HEAD) || die "no merge-base of HEAD and origin/main in $REPO"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ci-local-hatch-cli.XXXXXX") || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

# The commit hatch-run archives: HEAD's tree, plus the changes of a dirty checkout (what
# `hatch-run --arbre` snapshots, .gitignore respected), plus .ci-local/base.patch when the tree
# differs from the merge-base with origin/main. Built in a throwaway index: HEAD, the branch and
# the index of the checkout are untouched. Sets SOURCE_COMMIT and SOURCE_NOTE.
build_source() {
  local idx=$WORK/index tree
  GIT_INDEX_FILE=$idx git -C "$REPO" read-tree HEAD || die "git read-tree HEAD failed"
  GIT_INDEX_FILE=$idx git -C "$REPO" add -A || die "git add -A failed"
  GIT_INDEX_FILE=$idx git -C "$REPO" diff --cached --binary --full-index --no-color --no-ext-diff --no-textconv \
    --src-prefix=a/ --dst-prefix=b/ "$BASE" >"$WORK/base.patch" || die "git diff $BASE failed"
  if [ -s "$WORK/base.patch" ]; then
    local blob
    blob=$(git -C "$REPO" hash-object -w "$WORK/base.patch") || die "git hash-object failed"
    GIT_INDEX_FILE=$idx git -C "$REPO" update-index --add --cacheinfo "100644,$blob,$PATCH_PATH" || die "git update-index failed"
  fi
  tree=$(GIT_INDEX_FILE=$idx git -C "$REPO" write-tree) || die "git write-tree failed"
  if [ "$tree" = "$(git -C "$REPO" rev-parse 'HEAD^{tree}')" ]; then
    SOURCE_COMMIT=$SHA
    SOURCE_NOTE="commit $SHA, identical to origin/main (no base patch)"
  else
    SOURCE_COMMIT=$(GIT_AUTHOR_NAME=ci-local GIT_AUTHOR_EMAIL=ci-local@forge GIT_COMMITTER_NAME=ci-local GIT_COMMITTER_EMAIL=ci-local@forge \
      git -C "$REPO" commit-tree "$tree" -p "$SHA" -m "ci-local: tree of $SHA with $PATCH_PATH") || die "git commit-tree failed"
    SOURCE_NOTE="tree of $SHA ($(wc -c <"$WORK/base.patch") bytes of patch from $BASE), commit $SOURCE_COMMIT"
  fi
}
build_source

part_argv() {
  local part=$1
  printf '%s\0' "$HATCH_RUN" --rig "$RIG" --commit "$SOURCE_COMMIT" --image "$IMAGE" --cpu "$CPU" --memory "$MEMORY" \
    --timeout "$TIMEOUT" -- bash -c "$(alloc_script "$part")" "ci-local-$part" "$part" "$SHA"
}

if [ "$DRY_RUN" = 1 ]; then
  for part in "${PARTS[@]}"; do
    echo "--- $part"
    part_argv "$part" | xargs -0 printf '%q '
    echo
  done
  exit 0
fi

[ -x "$HATCH_RUN" ] || die "hatch-run not found: $HATCH_RUN"

LOG_DIR=${CI_LOCAL_LOG_DIR:-$WORK/logs}
mkdir -p "$LOG_DIR" || die "cannot create $LOG_DIR"

declare -A PID=()
# shellcheck disable=SC2317 # reached through the traps
stop_parts() {
  local pid
  for pid in "${PID[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
  for pid in "${PID[@]}"; do wait "$pid" 2>/dev/null || true; done
}
trap 'stop_parts; exit 130' INT
trap 'stop_parts; exit 143' TERM

T0=$SECONDS
echo "ci-local: $RIG ${SHA} (${SOURCE_NOTE}) parts ${PARTS[*]}$([ "$PARALLEL" = 1 ] && echo ' side by side'), image ${IMAGE##*@}, logs $LOG_DIR"
declare -A RC=()
for part in "${PARTS[@]}"; do
  mapfile -d '' -t argv < <(part_argv "$part")
  "${argv[@]}" >"$LOG_DIR/$part.log" 2>&1 &
  PID[$part]=$!
  if [ "$PARALLEL" != 1 ]; then
    rc=0
    wait "${PID[$part]}" || rc=$?
    RC[$part]=$rc
  fi
done
for part in "${PARTS[@]}"; do
  [ -z "${RC[$part]+set}" ] || continue
  rc=0
  wait "${PID[$part]}" || rc=$?
  RC[$part]=$rc
done
trap - INT TERM

red=()
lost=()
summary=()
for part in "${PARTS[@]}"; do
  log=$LOG_DIR/$part.log
  printf '\n######## part %s (hatch-run exit %s) ########\n' "$part" "${RC[$part]}"
  cat "$log"
  verdict=$(grep -E "^@@@ci-local part $part (GREEN|RED)" "$log" | tail -n 1)
  steps=$(grep -cE "^@@@ci-local step $part " "$log")
  if [ -z "$verdict" ]; then
    lost+=("$part")
    summary+=("$(printf '  %-10s LOST  hatch-run exit %s, no verdict line (%s steps reported)' "$part" "${RC[$part]}" "$steps")")
  elif [[ $verdict == *GREEN ]] && [ "${RC[$part]}" = 0 ]; then
    summary+=("$(printf '  %-10s GREEN %s steps' "$part" "$steps")")
  else
    failing=$(grep -E "^@@@ci-local step $part [^ ]+ exit=[1-9]" "$log" | awk '{print $4 "(" $5 ")"}' | paste -sd ' ' -)
    [ -n "$failing" ] || failing="hatch-run exit ${RC[$part]}"
    red+=("$(grep -E "^@@@ci-local step $part [^ ]+ exit=[1-9]" "$log" | awk -v p="$part" '{print p ":" $4}' | paste -sd , -)")
    [ -n "${red[${#red[@]}-1]}" ] || red[${#red[@]}-1]="$part:hatch-run-exit-${RC[$part]}"
    summary+=("$(printf '  %-10s RED   %s' "$part" "$failing")")
  fi
done

if [ ${#red[@]} -gt 0 ]; then
  printf '\n######## failing steps (last 60 lines of each) ########\n'
  for part in "${PARTS[@]}"; do
    while read -r name; do
      printf -- '--- %s: %s\n' "$part" "$name"
      awk -v start="=== ci-local $part: $name ===" -v stop="@@@ci-local step $part $name exit=" \
        'index($0, start) == 1 { on = 1; next } index($0, stop) == 1 { on = 0 } on' "$LOG_DIR/$part.log" | tail -n 60
    done < <(grep -E "^@@@ci-local step $part [^ ]+ exit=[1-9]" "$LOG_DIR/$part.log" | awk '{print $4}')
  done
fi

elapsed=$((SECONDS - T0))
duration=$(printf '%dm%02ds' $((elapsed / 60)) $((elapsed % 60)))
printf '\nci-local summary, %s %s in %s:\n' "$RIG" "$SHA" "$duration"
printf '%s\n' "${summary[@]}"

if [ ${#red[@]} -gt 0 ]; then
  echo "ci-local: RED $(IFS=,; echo "${red[*]}") $SHA"
  exit 1
fi
if [ ${#lost[@]} -gt 0 ]; then
  echo "ci-local: ERROR no verdict from ${lost[*]} (hatch-run) $SHA"
  exit 2
fi
if [ ${#PARTS[@]} -ne ${#ALL_PARTS[@]} ]; then
  echo "ci-local: PARTIAL ${PARTS[*]} green $SHA in $duration"
  exit 0
fi
echo "ci-local: GREEN $SHA in $duration"
