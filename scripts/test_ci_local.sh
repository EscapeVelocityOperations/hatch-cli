#!/usr/bin/env bash
# Test harness for scripts/ci-local.sh, the gate that replaces GitHub Actions (h-6v610.3).
#
#   1. parity: every `run:` command of .github/workflows/ci.yml is a step of the gate, and every
#      `uses:` of the workflow is one this test knows how the gate replaces. A command or an
#      action added to ci.yml without the gate gives a red gate here, so the two cannot drift.
#   2. the whole script against a fixture repository and a fake hatch-run: the verdict logic
#      (GREEN, RED, no verdict, hatch-run's own exit code, --only, a part named twice in --only),
#      and the allocation side, run for real on the `git archive` of the commit the script hands
#      to hatch-run: .git rebuilt, origin/main = the tree with the base patch reversed (same tree
#      id as the fixture's base), HEAD on top, binary and mode changes included, a dirty checkout
#      snapshotted, the checkout itself left untouched.
#
# `go` is a shim here (it checks the repository the allocation rebuilt); nothing heavy runs.
# Part of the `test` part of the gate.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CI_LOCAL="$ROOT/scripts/ci-local.sh"
WORKFLOW="$ROOT/.github/workflows/ci.yml"

PASS=0
FAIL=0

ok()   { PASS=$((PASS+1)); echo "ok   - $1"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

GIT=(git -c user.email=t@t -c user.name=t)

# --- parity ----------------------------------------------------------------------------------

# Actions of ci.yml and what replaces them in the gate: the checkout and the Go toolchain are the
# archive of the commit and the image.
KNOWN_USES="actions/checkout actions/setup-go"

test_parity_run_commands() {
  local gate cmd missing="" n=0
  gate="$(for part in test workflows; do bash "$CI_LOCAL" --print-script "$part"; done)"
  while IFS= read -r cmd; do
    n=$((n+1))
    case "$cmd" in
      '|'* | '>'*) missing="$missing [multi-line run: not handled by this test]"; continue ;;
    esac
    if ! printf '%s\n' "$gate" | awk -v c="$cmd" '$1 == "step" { n = index($0, $2) + length($2) + 1; if (substr($0, n) == c) f = 1 } END { exit !f }'; then
      missing="$missing [$cmd]"
    fi
  done < <(sed -n 's/^[[:space:]]*run:[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*$/\1/p' "$WORKFLOW")
  if [ "$n" = 0 ]; then
    fail "no run: command found in ci.yml: the parity check reads nothing"
  elif [ -z "$missing" ]; then
    ok "every run: command of ci.yml ($n) is a step of the gate"
  else
    fail "run: commands of ci.yml missing from scripts/ci-local.sh:$missing"
  fi
}

test_parity_uses() {
  local action unknown=""
  while IFS= read -r action; do
    case " $KNOWN_USES " in
      *" ${action%@*} "*) ;;
      *) unknown="$unknown [$action]" ;;
    esac
  done < <(sed -n 's/^[[:space:]]*-[[:space:]]*uses:[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$WORKFLOW")
  if [ -z "$unknown" ]; then
    ok "every action of ci.yml is one the gate replaces"
  else
    fail "actions of ci.yml the gate does not replace:$unknown"
  fi
}

test_parity_every_part_has_steps() {
  local part bad=""
  for part in test workflows; do
    bash "$CI_LOCAL" --print-script "$part" | grep -q '^step ' || bad="$bad $part"
  done
  if [ -z "$bad" ]; then ok "every part has steps"; else fail "parts without steps:$bad"; fi
}

# ci.yml is the list the gate is held to, and runs by hand only: a trigger on push or on a pull
# request would spend GitHub Actions minutes again (h-6v610).
test_ci_yml_is_manual() {
  local on
  on="$(awk '/^on:/ { on = 1; next } on && /^[^[:space:]#]/ { exit } on' "$WORKFLOW" | grep -v '^[[:space:]]*#' | tr -d ' \n')"
  if [ "$on" = "workflow_dispatch:" ]; then
    ok "ci.yml runs on workflow_dispatch only"
  else
    fail "ci.yml triggers: '$on' (want workflow_dispatch: only, docs/ci.md)"
  fi
}

# --- fixture and fakes -----------------------------------------------------------------------

mkdir -p "$TMP/shim"
# `go test` and `go run` (actionlint) stand for the two parts: each checks the repository the
# allocation rebuilt, as actionlint and the tests see it: a toplevel, origin/main, the merge-base
# with it.
cat >"$TMP/shim/go" <<'EOF'
#!/usr/bin/env bash
set -u
check_tree() {
  local fail=0
  note() { echo "go shim: $*"; fail=1; }
  cd "$(git rev-parse --show-toplevel)" || return 1
  [ "$(git rev-parse 'origin/main^{tree}')" = "$EXPECT_BASE_TREE" ] || note "origin/main tree is $(git rev-parse 'origin/main^{tree}'), want $EXPECT_BASE_TREE"
  [ "$(git merge-base origin/main HEAD)" = "$(git rev-parse origin/main)" ] || note "merge-base of HEAD and origin/main is not origin/main"
  [ "$(git diff --name-only origin/main HEAD | tr '\n' ' ')" = "$EXPECT_DIFF" ] || note "diff names: '$(git diff --name-only origin/main HEAD | tr '\n' ' ')', want '$EXPECT_DIFF'"
  [ -z "$(git status --porcelain)" ] || note "worktree not clean: $(git status --porcelain | tr '\n' ' ')"
  [ ! -e .ci-local ] || note ".ci-local left in the tree"
  [ -z "$(git ls-files | grep hatch-home)" ] || note ".hatch-home is in the tree"
  echo "go shim: origin/main $(git rev-parse --short origin/main), HEAD $(git rev-parse --short HEAD), done with $fail"
  return "$fail"
}
case "${1:-}" in
  version) echo "go version go1.26.1 fake/amd64" ;;
  test) echo "fake go $*"; check_tree || exit 1; exit "${FAKE_GO_TEST_RC:-0}" ;;
  run) echo "fake go $*"; check_tree || exit 1; exit "${FAKE_GO_RUN_RC:-0}" ;;
  *) echo "fake go $*" ;;
esac
EOF
chmod +x "$TMP/shim/go"

# What hatch-run does, minus Nomad: checks its arguments, extracts the commit as `git archive`
# does and runs the command in that tree with HOME inside it (hatch-run's /src/.hatch-home).
cat >"$TMP/hatch-run" <<'EOF'
#!/usr/bin/env bash
set -u
rig="" commit="" image=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rig) rig=$2; shift 2 ;;
    --commit) commit=$2; shift 2 ;;
    --image) image=$2; shift 2 ;;
    --cpu | --memory | --timeout) shift 2 ;;
    --) shift; break ;;
    *) echo "fake hatch-run: unexpected argument $1" >&2; exit 2 ;;
  esac
done
echo "rig=$rig commit=$commit image=$image" >>"$FAKE_LOG"
[ "$rig" = hatch/cli ] || { echo "fake hatch-run: rig $rig" >&2; exit 2; }
case "$image" in
  *@sha256:????????????????????????????????????????????????????????????????) ;;
  *) echo "fake hatch-run: image not pinned: $image" >&2; exit 2 ;;
esac
[ "${FAKE_MODE:-}" = lost ] && exit 125
dir=$(mktemp -d "$FAKE_TMP/alloc.XXXXXX")
git -C "$FAKE_REPO" archive --format=tar "$commit" | tar -x -C "$dir" || exit 125
cd "$dir" || exit 125
mkdir -p .hatch-home && echo cache >.hatch-home/cache
export HOME="$dir/.hatch-home" PATH="$FAKE_SHIM:$PATH"
"$@"
rc=$?
[ "${FAKE_MODE:-}" = rc3 ] && exit 3
exit $rc
EOF
chmod +x "$TMP/hatch-run"

# A repository with origin/main = "base" and HEAD = one commit that modifies, adds, deletes,
# changes a binary file and a mode.
make_fixture() {
  local d=$FIXTURE
  rm -rf "$d"
  mkdir -p "$d/.github/workflows" "$d/scripts" "$d/internal"
  git -C "$d" init -q -b main
  cp "$WORKFLOW" "$d/.github/workflows/ci.yml"
  printf 'module github.com/EscapeVelocityOperations/hatch-cli\n\ngo 1.25.3\n' >"$d/go.mod"
  printf '#!/usr/bin/env bash\necho "stub test_ci_local"\n' >"$d/scripts/test_ci_local.sh"
  printf 'package a\n\nconst X = 1\n' >"$d/internal/a.go"
  printf 'to delete\n' >"$d/old.txt"
  head -c 3000 /dev/urandom >"$d/blob.bin"
  printf '#!/bin/sh\n' >"$d/run.sh"
  chmod 755 "$d/run.sh"
  "${GIT[@]}" -C "$d" add -A
  "${GIT[@]}" -C "$d" commit -q -m base
  git -C "$d" update-ref refs/remotes/origin/main HEAD
  EXPECT_BASE_TREE="$(git -C "$d" rev-parse 'HEAD^{tree}')"
  git -C "$d" checkout -q -b work
  printf 'package a\n\nconst X = 2\n' >"$d/internal/a.go"
  printf 'package b\n' >"$d/internal/b.go"
  rm "$d/old.txt"
  head -c 3000 /dev/urandom >"$d/blob.bin"
  chmod 644 "$d/run.sh"
  "${GIT[@]}" -C "$d" add -A
  "${GIT[@]}" -C "$d" commit -q -m work
  export EXPECT_BASE_TREE
}

FIXTURE="$TMP/fixture"
make_fixture
export FAKE_REPO="$FIXTURE" FAKE_TMP="$TMP" FAKE_SHIM="$TMP/shim" FAKE_LOG="$TMP/hatch-run.log"
export CI_LOCAL_HATCH_RUN="$TMP/hatch-run"
WORK_DIFF="blob.bin internal/a.go internal/b.go old.txt run.sh "

# Runs the gate on the fixture; OUT is its stdout and stderr, RC its exit code.
run_gate() {
  : >"$FAKE_LOG"
  OUT="$(bash "$CI_LOCAL" --repo "$FIXTURE" "$@" 2>&1)"
  RC=$?
}

last_line() { printf '%s\n' "$OUT" | tail -n 1; }

test_green_on_a_branch() {
  local sha status_before status_after
  sha="$(git -C "$FIXTURE" rev-parse HEAD)"
  status_before="$(git -C "$FIXTURE" status --porcelain)"
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run run_gate
  status_after="$(git -C "$FIXTURE" status --porcelain)"
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: GREEN $sha in "* ]]; then
    ok "a branch: both parts green, base rebuilt (tree, merge-base, diff of the whole change)"
  else
    fail "a branch: rc=$RC last='$(last_line)'"; printf '%s\n' "$OUT" | tail -n 40
  fi
  if [ "$(wc -l <"$FAKE_LOG")" = 2 ]; then ok "one hatch-run per part"; else fail "hatch-run calls: $(wc -l <"$FAKE_LOG")"; fi
  if [ "$status_before" = "$status_after" ] && [ "$(git -C "$FIXTURE" rev-parse HEAD)" = "$sha" ]; then
    ok "the checkout is left as it was"
  else
    fail "the checkout changed"
  fi
  # the commit handed to hatch-run is HEAD's tree plus the patch, and has HEAD as its parent
  local commit
  commit="$(sed -n '1s/.* commit=\([0-9a-f]*\) .*/\1/p' "$FAKE_LOG")"
  if [ -n "$commit" ] && [ "$commit" != "$sha" ] && [ "$(git -C "$FIXTURE" rev-parse "$commit^")" = "$sha" ] \
    && git -C "$FIXTURE" cat-file -e "$commit:.ci-local/base.patch" \
    && [ "$(git -C "$FIXTURE" diff --name-only "$sha" "$commit")" = ".ci-local/base.patch" ]; then
    ok "the commit given to hatch-run is HEAD's tree plus .ci-local/base.patch only"
  else
    fail "unexpected commit given to hatch-run: $commit"
  fi
}

test_red_step() {
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run FAKE_GO_TEST_RC=1 run_gate
  if [ "$RC" = 1 ] && [[ "$(last_line)" == "ci-local: RED test:go-test "* ]] \
    && printf '%s\n' "$OUT" | grep -q '^--- test: go-test$'; then
    ok "a failing step is RED, named, with its log"
  else
    fail "red step: rc=$RC last='$(last_line)'"
  fi
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run FAKE_GO_RUN_RC=1 run_gate
  if [ "$RC" = 1 ] && [[ "$(last_line)" == "ci-local: RED workflows:actionlint "* ]]; then
    ok "a failing actionlint is RED, in the workflows part"
  else
    fail "red actionlint: rc=$RC last='$(last_line)'"
  fi
}

test_no_verdict() {
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=lost run_gate
  if [ "$RC" = 2 ] && [[ "$(last_line)" == "ci-local: ERROR no verdict from test workflows (hatch-run) "* ]]; then
    ok "a part without a verdict line is ERROR (exit 2), not green"
  else
    fail "no verdict: rc=$RC last='$(last_line)'"
  fi
}

test_hatch_run_exit_code_wins() {
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=rc3 run_gate
  if [ "$RC" = 1 ] && [[ "$(last_line)" == "ci-local: RED test:hatch-run-exit-3,workflows:hatch-run-exit-3 "* ]]; then
    ok "a green verdict line with a failed hatch-run is RED"
  else
    fail "hatch-run exit 3: rc=$RC last='$(last_line)'"
  fi
}

test_only_is_partial() {
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run run_gate --only workflows
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: PARTIAL workflows green "* ]] && [ "$(wc -l <"$FAKE_LOG")" = 1 ]; then
    ok "--only is PARTIAL, never GREEN"
  else
    fail "--only: rc=$RC last='$(last_line)'"
  fi
}

# h-6v610.6 (found in hatch-control's gate, same code): a part named twice made the list as long
# as the whole gate, which was then reported GREEN without the other parts having run.
test_only_twice_is_partial() {
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run run_gate --only test,test
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: PARTIAL test green "* ]] && [ "$(wc -l <"$FAKE_LOG")" = 1 ]; then
    ok "--only test,test runs the part once and is PARTIAL, not a false GREEN"
  else
    fail "--only test,test: rc=$RC last='$(last_line)' calls=$(wc -l <"$FAKE_LOG")"
  fi
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run run_gate --only workflows,workflows,workflows
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: PARTIAL workflows green "* ]] && [ "$(wc -l <"$FAKE_LOG")" = 1 ]; then
    ok "--only workflows,workflows,workflows: one run, PARTIAL"
  else
    fail "--only workflows x3: rc=$RC last='$(last_line)' calls=$(wc -l <"$FAKE_LOG")"
  fi
  # every part named, in another order and twice: the whole gate ran, once each, in the gate's order
  EXPECT_DIFF="$WORK_DIFF" FAKE_MODE=run run_gate --only workflows,test,workflows
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: GREEN "* ]] && [ "$(wc -l <"$FAKE_LOG")" = 2 ]; then
    ok "--only naming every part runs each once and is GREEN"
  else
    fail "--only workflows,test,workflows: rc=$RC last='$(last_line)' calls=$(wc -l <"$FAKE_LOG")"
  fi
}

test_on_main_no_patch() {
  git -C "$FIXTURE" checkout -q main
  local sha
  sha="$(git -C "$FIXTURE" rev-parse HEAD)"
  EXPECT_DIFF="" FAKE_MODE=run run_gate
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: GREEN $sha in "* ]] \
    && [ "$(sed -n '1s/.* commit=\([0-9a-f]*\) .*/\1/p' "$FAKE_LOG")" = "$sha" ]; then
    ok "on origin/main: no patch, the commit itself is archived, HEAD is origin/main"
  else
    fail "on main: rc=$RC last='$(last_line)'"; printf '%s\n' "$OUT" | tail -n 20
  fi
  git -C "$FIXTURE" checkout -q work
}

test_dirty_checkout() {
  printf 'package a\n\nconst X = 3\n' >"$FIXTURE/internal/a.go"
  printf 'new\n' >"$FIXTURE/internal/c.go"
  local before after
  before="$(git -C "$FIXTURE" status --porcelain)"
  EXPECT_DIFF="blob.bin internal/a.go internal/b.go internal/c.go old.txt run.sh " FAKE_MODE=run run_gate
  after="$(git -C "$FIXTURE" status --porcelain)"
  if [ "$RC" = 0 ] && [[ "$(last_line)" == "ci-local: GREEN "* ]] && [ "$before" = "$after" ] \
    && [ "$(cat "$FIXTURE/internal/a.go")" = "$(printf 'package a\n\nconst X = 3')" ]; then
    ok "a dirty checkout runs its snapshot (tracked edit and untracked file) and stays dirty as it was"
  else
    fail "dirty: rc=$RC last='$(last_line)'"; printf '%s\n' "$OUT" | tail -n 20
  fi
  git -C "$FIXTURE" checkout -q -- internal/a.go
  rm -f "$FIXTURE/internal/c.go"
}

test_usage_errors() {
  local out rc
  out="$(bash "$CI_LOCAL" --nope 2>&1)"; rc=$?
  if [ "$rc" = 2 ]; then ok "unknown option is exit 2"; else fail "unknown option: rc=$rc $out"; fi
  out="$(bash "$CI_LOCAL" --only nothing --repo "$FIXTURE" 2>&1)"; rc=$?
  if [ "$rc" = 2 ]; then ok "unknown part is exit 2"; else fail "unknown part: rc=$rc $out"; fi
  out="$(bash "$CI_LOCAL" --only test,nothing --repo "$FIXTURE" 2>&1)"; rc=$?
  if [ "$rc" = 2 ]; then ok "an unknown part next to a known one is exit 2"; else fail "unknown part in a list: rc=$rc $out"; fi
  out="$(bash "$CI_LOCAL" --repo "$TMP" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && [[ "$out" == *"is not a hatch-cli checkout"* ]]; then ok "another directory is refused"; else fail "not a checkout: rc=$rc $out"; fi
  local lone="$TMP/lone"
  mkdir -p "$lone/.github/workflows"
  cp "$WORKFLOW" "$lone/.github/workflows/ci.yml"
  cp "$FIXTURE/go.mod" "$lone/go.mod"
  git -C "$lone" init -q -b main
  "${GIT[@]}" -C "$lone" add -A
  "${GIT[@]}" -C "$lone" commit -q -m c
  out="$(bash "$CI_LOCAL" --repo "$lone" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && [[ "$out" == *"origin/main not found"* ]]; then ok "no origin/main is exit 2 (fetch first)"; else fail "no origin/main: rc=$rc $out"; fi
}

test_parity_run_commands
test_parity_uses
test_parity_every_part_has_steps
test_ci_yml_is_manual
test_green_on_a_branch
test_red_step
test_no_verdict
test_hatch_run_exit_code_wins
test_only_is_partial
test_only_twice_is_partial
test_on_main_no_patch
test_dirty_checkout
test_usage_errors

echo "summary: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
