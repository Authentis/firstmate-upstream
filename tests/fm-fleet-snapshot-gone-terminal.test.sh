#!/usr/bin/env bash
# Behavior tests for the snapshot's gone-endpoint shortcut: a task whose endpoint
# is gone and whose status log ended in done or paused reuses its last status
# line instead of being observed live. Free-text "merged pr=" wording is not trusted.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT=${FM_SNAPSHOT_UNDER_TEST:-$ROOT/bin/fm-fleet-snapshot.sh}
TMP_ROOT=$(fm_test_tmproot fm-snapshot-gone)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

make_fakebin() {  # <dir>
  local fb
  fb=$(fm_fakebin "$1")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/no-mistakes"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) cat "${FM_HOME:?}/live-windows" 2>/dev/null ;;
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux"
  printf '%s\n' "$fb"
}

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  : > "$home/live-windows"
  printf '%s\n' "$home"
}

add_task() {  # <home> <id> <kind> <status-line> <live: 1|0>
  local home=$1 id=$2 kind=$3 line=$4 live=$5
  mkdir -p "$home/projects/$id"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$home/projects/$id" \
    "project=alpha" \
    "harness=claude" \
    "kind=$kind" \
    "mode=ship"
  printf '%s\n' "$line" > "$home/state/$id.status"
  if [ "$live" = 1 ]; then printf 'fm-%s\n' "$id" >> "$home/live-windows"; fi
}

test_gone_terminal_reuses_status_line() {
  local home fakebin out
  home=$(make_home terminal)
  add_task "$home" gone-done ship 'done: shipped it' 0
  add_task "$home" gone-paused ship 'paused: waiting on vendor' 0
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json) || fail "snapshot failed"
  printf '%s' "$out" | jq -e '
    def task($id): (.tasks[] | select(.id == $id));
    task("gone-done").current_state.state == "done"
      and task("gone-done").current_state.source == "status"
      and task("gone-done").current_state.detail == "shipped it"
      and task("gone-paused").current_state.state == "paused"
      and task("gone-paused").current_state.source == "status"
  ' >/dev/null || fail "gone terminal tasks must reuse their last status line: $out"
  pass "gone endpoint with done/paused status reuses the last status line"
}

test_gone_live_record_is_still_observed() {
  local home fakebin out
  home=$(make_home live-record)
  add_task "$home" gone-working ship 'working: still going' 0
  add_task "$home" gone-decision ship 'needs-decision: pick one' 0
  add_task "$home" gone-unmerged ship 'working: on pr=42, still unmerged' 0
  add_task "$home" gone-expr ship 'working: expr=foo, merged docs' 0
  add_task "$home" gone-flag ship 'working: pr=7 merged=false' 0
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json) || fail "snapshot failed"
  # crew-state itself ran: it reports the gone target rather than the status line.
  printf '%s' "$out" | jq -e '
    def task($id): (.tasks[] | select(.id == $id));
    (task("gone-working").current_state.detail | startswith("backend target gone"))
      and (task("gone-decision").current_state.detail | startswith("backend target gone"))
      and (task("gone-unmerged").current_state.detail | startswith("backend target gone"))
      and (task("gone-expr").current_state.detail | startswith("backend target gone"))
      and (task("gone-flag").current_state.detail | startswith("backend target gone"))
  ' >/dev/null || fail "a live record with a gone endpoint must still be observed: $out"
  pass "gone endpoint with a live status record is still observed"
}

test_live_endpoint_and_secondmate_unaffected() {
  local home fakebin out
  home=$(make_home unaffected)
  add_task "$home" live-done ship 'done: shipped it' 1
  add_task "$home" gone-mate secondmate 'done: idle' 0
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json) || fail "snapshot failed"
  printf '%s' "$out" | jq -e '
    def task($id): (.tasks[] | select(.id == $id));
    task("live-done").current_state.source == "pane"
      and (task("gone-mate").current_state.detail | startswith("backend target gone"))
  ' >/dev/null || fail "live endpoints and secondmates must keep live observation: $out"
  pass "live endpoint and secondmate keep live observation"
}

test_gone_terminal_reuses_status_line
test_gone_live_record_is_still_observed
test_live_endpoint_and_secondmate_unaffected
