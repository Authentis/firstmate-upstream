#!/usr/bin/env bash
# tests/fm-spawn-beads-db.test.sh - a ship or scout lane whose worktree carries
# a .beads tracker must start with BEADS_DB at that worktree's own database, so a
# bare `br` in the lane never writes the primary clone's tracker export. A lane
# without .beads must never inherit a BEADS_DB from the spawning environment.
#
# The assertions drive the real spawn against a fake pane and a real isolated git
# worktree, then EXECUTE the pane exports and the launch the pane received with
# the harness replaced by a probe, so what is checked is what the agent saw.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-beads-db)

# make_case <name> <id> <beads: none|dir|br>; sets the CASE_* globals.
# "dir" puts a bare .beads directory in the lane; "br" makes a primary with a
# real, committed br workspace and the lane a git worktree of it.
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
  if [ "$beads" = br ]; then
    fm_git_init_commit "$PROJ_DIR"
    fm_git_add_origin "$PROJ_DIR" "$PROJ_DIR.origin.git"
    ( cd "$PROJ_DIR" && br init --prefix tst >/dev/null 2>&1 \
        && br create "seed issue" >/dev/null 2>&1 \
        && br sync --flush-only >/dev/null 2>&1 \
        && git add .beads \
        && git -c user.name=fm-test -c user.email=fm-test@example.invalid commit -q -m beads \
        && git push -q origin HEAD )
    git -C "$PROJ_DIR" worktree add --quiet -b "wt-$name" "$WT_DIR"
  else
    fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
    [ "$beads" != dir ] || mkdir -p "$WT_DIR/.beads"
  fi
  fm_test_spawn_brief "$HOME_DIR" "$id"
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
}

run_spawn() {  # <id>
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$1" "$PROJ_DIR" --mode no-mistakes --yolo off
}

# Replay <pane-log>'s exports and <launch-log>'s launch in a synthetic pane that
# carries AMBIENT as BEADS_DB when non-empty; <probe-cmd> runs as the agent.
replay() {  # <fakebin> <launch-log> <pane-log> <ambient> -- extra env assignments run via env
  local fakebin=$1 launchlog=$2 panelog=$3 ambient=$4 launch preamble
  launch=$(cat "$launchlog")
  preamble=$(grep -E '^(export|unset) ' "$panelog")
  if [ -n "$ambient" ]; then
    env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm \
      TMUX=synthetic-pane BEADS_DB="$ambient" /bin/sh -c "$preamble
$launch"
  else
    env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm \
      TMUX=synthetic-pane /bin/sh -c "$preamble
$launch"
  fi
}

install_probe() {  # <fakebin>
  # shellcheck disable=SC2016
  printf '#!/bin/sh\nprintf "%%s\\n" "${BEADS_DB-unset}"\n' > "$1/codex"
  chmod +x "$1/codex"
}

test_beads_worktree_gets_export() {
  local setting out status seen want
  for setting in absent allowlisted; do
    make_case "beads-$setting" "beads-$setting-a1" dir
    [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_spawn "beads-$setting-a1"); status=$?
    expect_code 0 "$status" "spawn ($setting) should succeed: $out"
    want="$(cd "$WT_DIR" && pwd -P)/.beads/beads.db"
    install_probe "$FAKEBIN_DIR"
    seen=$(replay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG" "/elsewhere/primary/.beads/beads.db") \
      || fail "$setting: emitted launch failed to run"
    assert_equals "$want" "$seen" "$setting: lane with .beads must start with BEADS_DB at its own worktree database, not an ambient one"
  done
  pass "a lane worktree with .beads exports its absolute BEADS_DB, with and without an allowlist"
}

# An ambient BEADS_DB (here the primary's) must not reach a lane without .beads,
# including under the allowlist floor that would otherwise forward it.
test_no_beads_worktree_ignores_ambient() {
  local setting out status seen
  for setting in absent allowlisted; do
    make_case "no-beads-$setting" "no-beads-$setting-a1" none
    [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
    out=$(run_spawn "no-beads-$setting-a1"); status=$?
    expect_code 0 "$status" "spawn without .beads ($setting) should succeed: $out"
    if grep -q '^export BEADS_DB=' "$PANE_LOG"; then fail "a worktree without .beads must get no BEADS_DB export"; fi
    install_probe "$FAKEBIN_DIR"
    seen=$(replay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG" "$PROJ_DIR/.beads/beads.db") \
      || fail "$setting: emitted launch failed to run"
    assert_equals unset "$seen" "$setting: a lane without .beads must not see the ambient BEADS_DB"
    seen=$(replay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG" "") \
      || fail "$setting: emitted launch failed to run with no ambient value"
    assert_equals unset "$seen" "$setting: a lane without .beads and no ambient value stays unset"
  done
  pass "a worktree without .beads is unaffected and never inherits an ambient BEADS_DB"
}

# End to end with the real br. The lane is a real git worktree of a primary whose
# .beads is committed; BEADS_DB is taken from what the spawn-emitted pane
# produced, then a BARE `br create` (no inline BEADS_DB) runs from a subdirectory.
test_br_writes_lane_jsonl() {
  local out status lane_db sub before after pjsonl ljsonl
  if ! command -v br >/dev/null 2>&1; then
    echo "SKIP: br is not installed; bare-br isolation not exercised"
    return 0
  fi
  make_case br-e2e br-e2e-a1 br
  [ -f "$PROJ_DIR/.beads/issues.jsonl" ] || fail "setup: primary br workspace has no JSONL"
  [ -f "$WT_DIR/.beads/issues.jsonl" ] || fail "setup: lane worktree did not receive the committed .beads"
  out=$(run_spawn br-e2e-a1); status=$?
  expect_code 0 "$status" "spawn for the br lane should succeed: $out"
  pjsonl="$PROJ_DIR/.beads/issues.jsonl"
  ljsonl="$WT_DIR/.beads/issues.jsonl"
  sub="$WT_DIR/sub/dir"
  mkdir -p "$sub"

  # The BEADS_DB the agent would see, from the spawn-emitted pane, not hand-set.
  install_probe "$FAKEBIN_DIR"
  lane_db=$(replay "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG" "") \
    || fail "emitted launch failed to run"
  assert_equals "$(cd "$WT_DIR" && pwd -P)/.beads/beads.db" "$lane_db" \
    "the spawn-emitted environment must name the lane database"

  # Negative control: the same bare br WITHOUT the export lands in the primary,
  # so the assertions below cannot pass vacuously.
  before=$(md5sum "$pjsonl" | cut -d' ' -f1)
  ( cd "$sub" && env -u BEADS_DB br create "control issue" >/dev/null 2>&1 \
      && env -u BEADS_DB br sync --flush-only >/dev/null 2>&1 ) \
    || fail "negative control: bare br in the lane failed to run"
  after=$(md5sum "$pjsonl" | cut -d' ' -f1)
  [ "$before" != "$after" ] \
    || fail "negative control: a bare br in the lane without BEADS_DB should have changed the primary JSONL (the test would be vacuous)"
  grep -q 'control issue' "$pjsonl" || fail "negative control: the primary JSONL should hold the control issue"

  # With the spawn-provided BEADS_DB: bare br from the subdirectory writes the lane.
  before=$(md5sum "$pjsonl" | cut -d' ' -f1)
  ( cd "$sub" && export BEADS_DB="$lane_db" \
      && br create "lane issue" >/dev/null 2>&1 \
      && br sync --flush-only >/dev/null 2>&1 ) \
    || fail "bare br with the spawn-provided BEADS_DB failed to run"
  after=$(md5sum "$pjsonl" | cut -d' ' -f1)
  assert_equals "$before" "$after" "the primary JSONL must be unchanged by a lane br create"
  grep -q 'lane issue' "$ljsonl" \
    || fail "the lane JSONL should contain the issue created from a subdirectory"
  if grep -q 'lane issue' "$pjsonl"; then fail "the lane issue must not appear in the primary JSONL"; fi
  pass "a bare br create from a subdirectory writes the lane JSONL, leaves the primary unchanged, and the control proves it can differ"
}

# --- relaunch ---------------------------------------------------------------
# fm-control relaunch rebuilds the launch through fm-spawn --relaunch; the stub
# models just enough pane lifecycle for that transaction.
make_relaunch_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || payload=$(cat "$staged")
          ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command" ;;
        *'encode launch-brief'*) printf 'codex' > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/sleep"
  chmod +x "$fb/sleep"
}

test_relaunch_reexports() {
  local variant dir home proj wt id out status seen launch preamble want
  for variant in beads nobeads; do
    id="relaunch-$variant-a1"
    dir="$TMP_ROOT/relaunch-$variant"
    home="$dir/home"
    proj="$dir/proj"
    wt="$dir/wt"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
    touch "$home/state/.last-watcher-beat"
    : > "$home/config/launch-env-allowlist"
    make_relaunch_stub "$dir"
    fm_git_worktree "$proj" "$wt" "wt-relaunch-$variant"
    [ "$variant" = nobeads ] || mkdir -p "$wt/.beads"
    fm_test_spawn_brief "$home" "$id"
    : > "$dir/fake/literal"
    : > "$dir/fake/keys"
    printf 'codex' > "$dir/fake/command"
    printf '%s\n' "fm-$id" > "$dir/fake/windows"
    printf '%s' "$wt" > "$dir/fake/cwd"
    {
      echo "window=fmses:fm-$id"
      echo "endpoint_task_id=$id"
      echo "worktree=$wt"
      echo "project=$proj"
      echo "harness=codex"
      echo "kind=ship"
      echo "mode=no-mistakes"
      echo "yolo=off"
      echo "tasktmp=$dir/tasktmp"
      echo "model=default"
      echo "effort=default"
    } > "$home/state/$id.meta"

    out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
      HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
      FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
      "$CONTROL" "$id" relaunch --note 'replacement continues the same task' 2>&1)
    status=$?
    expect_code 0 "$status" "relaunch ($variant) should succeed: $out"

    # FM_TASK_ID parity: the relaunch re-sends the task marker through the same
    # pane channel, so BEADS_DB riding beside it is re-sent too.
    grep -qx "export FM_TASK_ID=$id" "$dir/fake/keys" \
      || fail "relaunch ($variant) did not re-export FM_TASK_ID (parity baseline)"
    launch=$(grep 'encode launch-brief' "$dir/fake/literal" | tail -1)
    [ -n "$launch" ] || fail "relaunch ($variant) sent no replacement launch command"
    install_probe "$dir/fakebin"
    preamble=$(grep -E '^(export|unset) ' "$dir/fake/keys")
    seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm \
      TMUX=synthetic-pane BEADS_DB=/elsewhere/primary/.beads/beads.db \
      /bin/sh -c "$preamble
$launch") || fail "relaunch ($variant): the replacement launch failed to run"
    if [ "$variant" = beads ]; then
      want="$(cd "$wt" && pwd -P)/.beads/beads.db"
    else
      want="unset"
    fi
    assert_equals "$want" "$seen" "relaunch ($variant): replacement agent must see the lane's BEADS_DB state"
  done
  pass "relaunch re-exports BEADS_DB (or unsets it) exactly as a fresh spawn does"
}

test_beads_worktree_gets_export
test_no_beads_worktree_ignores_ambient
test_br_writes_lane_jsonl
test_relaunch_reexports
