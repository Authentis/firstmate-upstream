#!/usr/bin/env bash
# tests/fm-spawn-beads-db.test.sh - a ship or scout lane whose worktree carries
# a .beads tracker must start with BEADS_DB at that worktree's own database, so a
# bare `br` in the lane never writes the primary clone's tracker export.
#
# The assertions drive the real spawn against a fake pane and a real isolated git
# worktree, then EXECUTE the launch the pane received with the harness replaced
# by a probe that prints BEADS_DB.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-beads-db)

# make_case <name> <id> <with-beads 0|1>; sets the CASE_* globals.
make_case() {
  local name=$1 id=$2 beads=$3
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  PANE_LOG="$CASE_DIR/pane.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  [ "$beads" != 1 ] || mkdir -p "$WT_DIR/.beads"
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
}

run_spawn() {  # <id>
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$1" "$PROJ_DIR" --mode no-mistakes --yolo off
}

# Replay the pane exports and the launch under a synthetic pane and print what
# the agent process saw.
emitted_beads_db() {
  local launch preamble
  printf '#!/bin/sh\nprintf "%%s\\n" "${BEADS_DB-unset}"\n' > "$FAKEBIN_DIR/codex"
  chmod +x "$FAKEBIN_DIR/codex"
  launch=$(cat "$LAUNCH_LOG")
  preamble=$(grep '^export ' "$PANE_LOG")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
    TMUX=synthetic-pane /bin/sh -c "$preamble
$launch"
}

test_beads_worktree_gets_export() {
  local setting out status seen want
  for setting in absent allowlisted; do
    make_case "beads-$setting" "beads-$setting-a1" 1
    [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_spawn "beads-$setting-a1"); status=$?
    expect_code 0 "$status" "spawn ($setting) should succeed: $out"
    want="$(cd "$WT_DIR" && pwd -P)/.beads/beads.db"
    seen=$(emitted_beads_db) || fail "$setting: emitted launch failed to run"
    assert_equals "$want" "$seen" "$setting: lane with .beads must start with BEADS_DB at its worktree database"
  done
  pass "a lane worktree with .beads exports its absolute BEADS_DB, with and without an allowlist"
}

test_no_beads_worktree_unaffected() {
  local out status seen
  make_case no-beads no-beads-a1 0
  out=$(run_spawn no-beads-a1); status=$?
  expect_code 0 "$status" "spawn without .beads should succeed: $out"
  if grep -q 'BEADS_DB' "$PANE_LOG"; then fail "a worktree without .beads must get no BEADS_DB export"; fi
  seen=$(emitted_beads_db) || fail "emitted launch failed to run"
  assert_equals unset "$seen" "a lane without .beads must not see BEADS_DB"
  pass "a worktree without .beads gets no BEADS_DB"
}

# End to end with the real br: a bare create from a subdirectory writes the
# lane's JSONL and leaves the primary's untouched.
test_br_writes_lane_jsonl() {
  local primary lane before after sub d
  if ! command -v br >/dev/null 2>&1; then
    echo "SKIP: br is not installed; bare-br isolation not exercised"
    return 0
  fi
  primary="$TMP_ROOT/br/primary"
  lane="$TMP_ROOT/br/lane"
  for d in "$primary" "$lane"; do
    mkdir -p "$d"
    git -C "$d" init -q -b main
    ( cd "$d" && br init --prefix tst >/dev/null 2>&1 ) || { echo "SKIP: br init failed"; return 0; }
  done
  sub="$lane/sub/dir"
  mkdir -p "$sub"
  before=$(md5sum "$primary/.beads/issues.jsonl" 2>/dev/null | cut -d' ' -f1)
  ( cd "$sub" && BEADS_DB="$lane/.beads/beads.db" br create "lane issue" >/dev/null 2>&1 \
      && BEADS_DB="$lane/.beads/beads.db" br sync --flush-only >/dev/null 2>&1 ) || true
  after=$(md5sum "$primary/.beads/issues.jsonl" 2>/dev/null | cut -d' ' -f1)
  assert_equals "$before" "$after" "the primary JSONL must be unchanged by a lane br create"
  grep -q 'lane issue' "$lane/.beads/issues.jsonl" \
    || fail "the lane JSONL should contain the issue created from a subdirectory"
  pass "a bare br create from a subdirectory writes the lane JSONL and leaves the primary unchanged"
}

test_beads_worktree_gets_export
test_no_beads_worktree_unaffected
test_br_writes_lane_jsonl
