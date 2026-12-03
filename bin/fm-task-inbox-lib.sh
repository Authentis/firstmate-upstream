#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the backend endpoint carries
# only a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of acknowledgement and reaches bounded retry or stale recovery.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Secondmate batch classification: coalesce only an identical waiting-record
# snapshot for the same backend, target, label, harness, and endpoint metadata,
# after a successful transport submission and a proven empty composer on a
# live endpoint, with kind=secondmate proven by the inbox's sibling .meta file. Every new record or partial drain changes the
# snapshot and rings immediately, irrespective of its body (including asks,
# decisions, blockers, rulings and captain instructions). Unknown metadata,
# failed/refused sends and bookkeeping failures retain ordinary delivery.
# This is notification deduplication, never acknowledgement or delivery proof:
# the watcher still spends its existing attempt budget and surfaces stale
# recovery for any unacknowledged record. No status/check/outcome wake changes.
# .doorbell-batch stores the last submitted snapshot; .doorbell-batch.lock
# serializes ring attempts without waiting (contention falls back to ringing).
# .doorbell-coalesced is the cumulative doorbells_coalesced counter, retained
# across acknowledgements and printed to stderr whenever a ring is coalesced.
# The snapshot is taken before submission so a concurrent arrival cannot be
# accidentally covered by a notification sent before that arrival.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the move of a record here IS the acknowledgement,
#                              made by bin/fm-inbox-ack.sh (fm_task_inbox_acknowledge)
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.busy-escalated  oldest-message name escalated as stuck-busy
#                              and still owed its one post-busy ring
#                              (fm_task_inbox_record_busy_escalated)
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   body-terminator=1          present on records written with a synthetic final newline
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Acknowledgement (fm_task_inbox_acknowledge): moves one record into handled/ and
# drops the ladder, escalation, and retry bookkeeping that names it, so a
# handled record never rings, escalates, or retries again. bin/fm-inbox-ack.sh
# is the worker-facing entrypoint (its header owns usage); a raw move into
# handled/ still acknowledges, and the ladder's own empty-inbox and missing-record
# resets reconcile the bookkeeping on the next poll.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without typing. A non-busy due check or acknowledgement resets
# this budget. A stuck-busy escalation also owes the record one post-busy ring
# (due action `postbusy`): the caller rings it the first time it observes the
# lane non-busy, never while busy, and spends the mark by that attempt, so a
# busy lane that goes idle still receives the doorbell its busy turn swallowed.
# fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively dead or
# missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below); the
# other helpers are dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh,
# and tests. No side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_MAX     default 2; consecutive busy-deferred due polls before escalation

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=30

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning the new count, so a fresh watcher continues the same
# bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || count=0
  case "${count:-}" in ''|*[!0-9]*) count=0 ;; esac
  [ -f "$3" ] || { printf '0'; return 0; }
  count=$((count + 1))
  if ! { printf '%s\t%s\n' "$base" "$count" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0'; return 0; }
    return 1
  fi
  printf '%s' "$count"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

# State directory that holds a task's steering inbox: the ordinary state dir,
# or its parent-route/ subdirectory, where a secondmate's own inbox lives
# (written by bin/fm-remote-secondmate-control.sh). The ordinary location wins;
# when neither exists the ordinary one is returned so callers report an absent
# inbox against it.
fm_task_inbox_state_for() {  # <state-dir> <task-id>
  if [ -e "$1/$2.inbox" ] || [ -L "$1/$2.inbox" ] || [ ! -e "$1/parent-route/$2.inbox" ]; then
    printf '%s' "$1"
  else
    printf '%s/parent-route' "$1"
  fi
}

# Serializes a local inbox enqueue with parking the same task.
fm_task_inbox_delivery_lock_path() {  # <state-dir> <task-id>
  printf '%s/.%s.inbox-delivery.lock' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$text" in
      *$'\n') : ;;
      *) printf 'body-terminator=1\n' ;;
    esac
    [ "$delivery_mode" != fire-and-forget ] || printf 'delivery=fire-and-forget\n'
    printf -- '--\n'
    case "$text" in
      *$'\n') printf '%s' "$text" ;;
      *) printf '%s\n' "$text" ;;
    esac
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# A secondmate marked dormant (state/parent-route/<task-id>.dormant, schema in
# docs/configuration.md) accepts no new dispatch: a write to its inbox would sit
# unread behind an exited endpoint and later be replayed. Acknowledgements and
# handled-record moves never go through the writers below, so they stay allowed.
# FM_ALLOW_DORMANT_DISPATCH=1 is the explicit captain/chief bypass.
fm_task_inbox_is_dormant() {  # <state-dir> <task-id>
  [ "${FM_ALLOW_DORMANT_DISPATCH:-0}" = 1 ] && return 1
  [ -e "$1/parent-route/$2.dormant" ]
}

fm_task_inbox_refuse_dormant() {  # <state-dir> <task-id>
  local marker="$1/parent-route/$2.dormant" note
  fm_task_inbox_is_dormant "$1" "$2" || return 0
  note=$(sed -n '1p' "$marker" 2>/dev/null || true)
  echo "error: $2 is dormant (marker $marker${note:+: $note}); new dispatch refused. Route the work through bosgame-control (the netcup secondmate, over ssh), or set FM_ALLOW_DORMANT_DISPATCH=1 to bypass as captain or chief." >&2
  return 1
}

# A secondmate whose agent is positively gone (the backend classifies the
# endpoint `dead` or `missing`) accepts no new dispatch either: the record would
# only wait for a relaunch and then replay. An uncertain classifier result
# (ambiguous, unreadable, unverified) never counts as an exit. Same
# FM_ALLOW_DORMANT_DISPATCH=1 bypass as the dormant marker.
# fm_task_inbox_exited_refusal prints the refusal text and returns 0 iff it
# applies, so a caller can hand it to a writer as FM_TASK_INBOX_REFUSE_CREATE.
fm_task_inbox_exited_refusal() {  # <backend> <target> <task-id>
  [ "${FM_ALLOW_DORMANT_DISPATCH:-0}" = 1 ] && return 1
  case "$(fm_backend_agent_state "$1" "$2" 2>/dev/null || true)" in
    dead|missing) ;;
    *) return 1 ;;
  esac
  printf "error: %s's agent has exited (%s); new dispatch refused. Relaunch it, route the work elsewhere, or set FM_ALLOW_DORMANT_DISPATCH=1 to bypass as captain or chief." "$3" "$2"
}

fm_task_inbox_refuse_exited() {  # <backend> <target> <task-id>
  local msg
  msg=$(fm_task_inbox_exited_refusal "$@") || return 0
  echo "$msg" >&2
  return 1
}

# FM_TASK_INBOX_REFUSE_CREATE=<text> makes a writer refuse to CREATE a record
# (printing the text) while an exact duplicate of an existing record is still
# confirmed by the idempotent writer. Set by a caller whose refusal reason is
# known before the write (exited agent, parent-side dormant marker).
fm_task_inbox_refuse_create() {
  [ -n "${FM_TASK_INBOX_REFUSE_CREATE:-}" ] || return 0
  echo "$FM_TASK_INBOX_REFUSE_CREATE" >&2
  return 1
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  fm_task_inbox_refuse_dormant "$state" "$task" || return 1
  fm_task_inbox_refuse_create || return 1
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body and delivery mode already exists, unhandled or acknowledged in handled/,
# no new record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  local first_line=${3%%$'\n'*} scan_dir
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want"; then
      # One grep per directory replaces per-record parsing of unrelated history.
      # Header/other-line hits are harmless: mode and exact body still decide.
      # Empty bodies also match the separator, including empty legacy records.
      [ -n "$text" ] || first_line=--
      while IFS= read -r -d '' f; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        if [ "$delivery_mode" = fire-and-forget ]; then
          fm_task_inbox_is_fire_and_forget "$f" || continue
        elif fm_task_inbox_is_fire_and_forget "$f"; then
          continue
        fi
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done < <(
        # Expand handled/ only AFTER scanning pending records: an acknowledgement
        # racing grep must remain visible even if its original path disappeared.
        for scan_dir in "$dir" "$dir/handled"; do
          # A read/argument-limit error must not turn an exact retry into a new
          # request. Fall back to the original scan only on error, not no-match.
          LC_ALL=C grep -lFx --null -- "$first_line" "$scan_dir"/*.msg 2>/dev/null || {
            [ "$?" -eq 1 ] || printf '%s\0' "$scan_dir"/*.msg
          }
        done
      )
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  # A duplicate of an existing record is confirmation, not a new dispatch, so
  # only a record that would be created is refused for a dormant mate.
  if [ "$status" -eq 0 ] && [ -z "$rec" ] && { ! fm_task_inbox_refuse_dormant "$state" "$task" || ! fm_task_inbox_refuse_create; }; then
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local meta body_offset synthetic total count
  [ -f "$1" ] || return 1
  meta=$(LC_ALL=C awk '
    $0 == "body-terminator=1" { synthetic=1 }
    { bytes += length($0) + 1 }
    $0 == "--" { printf "%d\t%d\n", bytes, synthetic; exit }
  ' "$1") || return 1
  IFS=$(printf '\t') read -r body_offset synthetic <<EOF
$meta
EOF
  case "$body_offset" in ''|*[!0-9]*) return 1 ;; esac
  total=$(wc -c < "$1") || return 1
  count=$((total - body_offset))
  if [ "$synthetic" = 1 ]; then
    [ "$count" -gt 0 ] || return 1
    count=$((count - 1))
  fi
  dd if="$1" bs=1 skip="$body_offset" count="$count" 2>/dev/null
}

# The constant self-describing doorbell line for the inbox containing a record.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The short `<task>.inbox` name follows as the fallback for a worker launched
# before that export, whose brief carries the full path (bin/fm-dod-lib.sh
# role contract, bin/fm-brief.sh inbox section). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. For the same reason the
# acknowledgement is named as the sanctioned bin/fm-inbox-ack.sh command by its
# script name and task id only, never a raw move, which command guards refuse;
# the brief carries the full command path. The command is one single-quoted
# word, so its `<seq>` placeholder is never a redirection. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted task LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  task=${quoted%.inbox}
  printf ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then ack with 'fm-inbox-ack.sh %s --all-handled-through <seq>'." \
    "$quoted" "$task"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped (nothing typed, nothing edited; the watcher re-rings
# later) because the harness is unknown or the send guard refused the screen:
# anything but a positively recognised plain empty prompt, including an open
# menu or picker and a foreign draft; the reason goes to stderr. 2 the backend
# send failed, 3 skipped because the endpoint is positively dead or missing
# (nothing typed; recovery owns the record). No return value is delivery proof;
# the acknowledgement move is the only delivery signal.
# A pending composer holding our own doorbell line is a previous ring whose
# Enter never landed, so on an agent not reported busy it is submitted rather
# than skipped; skipping it would block every later ring. A strict prefix of
# the line is treated the same way (fm_task_inbox_composer_holds owns the
# minimum length and the limits of that match): Claude Code can leave the
# line cut at a wrapped row. A lost first
# Enter gets one confirmed retry, and a line still unsubmitted after it is
# reported on stderr with return 2 rather than retried again. This is the only
# screen the ring alters, and a draft that is anything else is never cleared,
# only refused.
_fm_task_inbox_ring_submit() {  # <backend> <target> <record-path> [expected-label] [harness]
  local backend=$1 target=$2 rec=$3 label=${4:-} harness=${5:-} line cstate verdict errf
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  # A ring never edits a screen it does not own: no harness, no ring, and an
  # open picker, menu, or foreign draft is refused untouched below.
  if [ -z "$harness" ]; then
    echo "fm-ring: doorbell refused for $target: the harness is not known, so the prompt cannot be proven empty; the steer stays durably recorded at $rec and will be re-rung" >&2
    return 1
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      if fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label"; then
        [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] || return 1
        fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
        sleep 0.3
        fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 0
        fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
        sleep 0.3
        if fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label"; then
          echo "fm-ring: doorbell still unsubmitted in $target after Enter and one retry; the steer stays durably recorded at $rec and will be re-rung" >&2
          return 2
        fi
        return 0
      fi
      echo "fm-ring: doorbell refused for $target: the prompt already holds a draft that is not ours; the steer stays durably recorded at $rec and will be re-rung" >&2
      return 1
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  errf=$(mktemp "${TMPDIR:-/tmp}/fm-ring-err.XXXXXX") || return 2
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" "$harness" 2>"$errf"); then
    # A screen the guard refuses (open menu, draft, unreadable claude prompt)
    # typed nothing: skip like a pending composer so the watcher re-rings, and
    # name the reason on stderr, which the watcher logs.
    if grep -q '^error: blocked on a prompt: ' "$errf" 2>/dev/null; then
      echo "fm-ring: doorbell refused for $target: $(sed -n 's/^error: blocked on a prompt: //p' "$errf" | head -n 1); the steer stays durably recorded at $rec and will be re-rung" >&2
      rm -f "$errf"
      return 1
    fi
    rm -f "$errf"
    return 2
  fi
  rm -f "$errf"
  # The verdict is read only to report a failed keystroke; every other value
  # (empty, pending, unknown, ...) is deliberately ignored, never proof.
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Shared by local enqueue, remote idempotent enqueue and watcher re-rings.
# A subshell confines the lock-release trap to this ring attempt.
fm_task_inbox_ring() (  # <backend> <target> <record-path> [expected-label] [harness]
  local dir=${3%/*} meta snapshot previous count tmp rc=0 f
  meta="${dir%.inbox}.meta"
  if [ "$(fm_meta_get "$meta" kind 2>/dev/null)" != secondmate ] \
    || [ ! -f "$3" ] \
    || [ "$(fm_backend_agent_state "$1" "$2" 2>/dev/null)" != alive ] \
    || ! fm_lock_try_acquire "$dir/.doorbell-batch.lock"; then
    rm -f "$dir/.doorbell-batch" 2>/dev/null || true
    _fm_task_inbox_ring_submit "$@"
    return $?
  fi
  trap 'fm_lock_release "$dir/.doorbell-batch.lock"' EXIT
  # Include all arguments and metadata, so endpoint replacement cannot inherit
  # another endpoint's submitted notification. Message records are immutable.
  snapshot=$(printf '%s\n' "$1" "$2" "${4:-}" "${5:-}"; cat "$meta" || exit 1; for f in "$dir"/*.msg; do
    [ ! -f "$f" ] || printf '%s\n' "${f##*/}"
  done) || { _fm_task_inbox_ring_submit "$@"; return $?; }
  # The caller's record is not part of the notification identity: every record
  # in a waiting snapshot is covered by the same inbox-wide doorbell.
  previous=$(cat "$dir/.doorbell-batch" 2>/dev/null) || previous=
  if [ -n "$previous" ] && [ "$snapshot" = "$previous" ] \
    && [ "$(fm_backend_composer_state "$1" "$2" "${4:-}" 2>/dev/null)" = empty ]; then
    count=$(cat "$dir/.doorbell-coalesced" 2>/dev/null) || count=0
    case "$count" in ''|*[!0-9]*) count=invalid-counter ;; esac
    # Refuse to suppress if the counter cannot be durably recorded.
    if [ "${#count}" -lt 15 ]; then
      tmp=$(mktemp "$dir/.coalesced.XXXXXX") || tmp=
      if [ -n "$tmp" ] && printf '%s\n' "$((10#$count + 1))" > "$tmp" \
        && [ ! -d "$dir/.doorbell-coalesced" ] \
        && mv "$tmp" "$dir/.doorbell-coalesced"; then
        printf 'fm-ring: doorbells_coalesced=%s store=%s/.doorbell-coalesced\n' "$((10#$count + 1))" "$dir" >&2
        return 0
      fi
      [ -z "$tmp" ] || rm -f "$tmp"
    fi
  fi
  # A failed fresh submission must invalidate earlier transport evidence.
  rm -f "$dir/.doorbell-batch" 2>/dev/null || true
  _fm_task_inbox_ring_submit "$@" || rc=$?
  if [ "$rc" -eq 0 ] \
    && [ "$(fm_backend_composer_state "$1" "$2" "${4:-}" 2>/dev/null)" = empty ]; then
    tmp=$(mktemp "$dir/.batch.XXXXXX") || tmp=
    if [ -n "$tmp" ]; then
      { printf '%s\n' "$snapshot" > "$tmp" \
        && [ ! -d "$dir/.doorbell-batch" ] && mv "$tmp" "$dir/.doorbell-batch"; } \
        || rm -f "$tmp"
    fi
  fi
  return "$rc"
)

# The shortest prefix of the doorbell line, counted without whitespace, that
# the ring still treats as its own: the constant head through the `/*.msg`
# glob, `: Firstmate instruction waiting: list "$FM_TASK_INBOX"/*.msg`. It is
# long enough to reject a shorter fragment or text that visibly differs, and
# a submitted prefix still names what to read. The prefixes seen on Claude
# Code 2.1.296 were 107 characters and up. A screen match carries no
# provenance: the composer cannot say who typed it, so a person who pastes
# exactly that head would have it submitted. That is the accepted residual.
fm_task_inbox_doorbell_min_prefix() {  # <line>
  local head=${1%%'/*.msg'*}
  [ "$head" != "$1" ] || { printf '%s' "${#1}"; return 0; }
  head=$(printf '%s/*.msg' "$head" | tr -d '[:space:]')
  printf '%s' "${#head}"
}

# Whether the composer's content, ignoring line wrapping, matches our own
# doorbell <line>: exactly it, or a strict prefix at least
# fm_task_inbox_doorbell_min_prefix long. Anything shorter, or visibly
# different from the line's own start, is a foreign draft. A match is
# screen equality only and proves nothing about who typed the text.
fm_task_inbox_composer_holds() {  # <backend> <target> <line> [expected-label]
  local cap held want min
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  held=$(fm_composer_extract_selected_content styled=0 "$cap") || return 1
  held=$(printf '%s' "$held" | tr -d '[:space:]')
  want=$(printf '%s' "$3" | tr -d '[:space:]')
  [ -n "$held" ] || return 1
  [ "$held" = "$want" ] && return 0
  min=$(fm_task_inbox_doorbell_min_prefix "$3")
  [ "${#held}" -ge "$min" ] && [ "${#held}" -lt "${#want}" ] && [ "${want:0:${#held}}" = "$held" ]
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  local rec=$1
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || return 1
  fi
  awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$rec"
}

# Oldest escalation-tracked unhandled record, or fail when none is due.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s\n' "${3##*/}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ "$(cat "$dir/.retry-ring" 2>/dev/null)" = "${3##*/}" ] || return 0
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   postbusy <record-path>    a stuck-busy escalation's one ring is owed once
#                             the lane is next observed non-busy
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last mark
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    # Normally all absent; test first so an idle poll forks no rm per task.
    for mark in "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state" "$dir/.busy-escalated"; do
      if [ -e "$mark" ] || [ -L "$mark" ]; then rm -f "$mark" 2>/dev/null || true; fi
    done
    # The one retry ring exists only while config/wait-no-turns is present.
    # Absent, a mark is left untouched and the inbox stays quiet, as before.
    if [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      base=$(cat "$dir/.retry-ring" 2>/dev/null || true)
      if ! fm_task_inbox_seq_of "$base" >/dev/null || [ ! -f "$dir/$base" ]; then
        rm -f "$dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf 'retry %s' "$dir/$base"
        return 0
      fi
    fi
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    if [ "$(cat "$dir/.busy-escalated" 2>/dev/null || true)" = "$base" ]; then
      printf 'postbusy %s' "$oldest"
      return 0
    fi
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Owe a stuck-busy-escalated record its one post-busy ring, and spend that mark
# once the ring was attempted. Both are quiet no-ops for a removed inbox.
fm_task_inbox_record_busy_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.busy-escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

fm_task_inbox_clear_busy_escalated() {  # <state-dir> <task-id>
  rm -f "$(fm_task_inbox_dir "$1" "$2")/.busy-escalated" 2>/dev/null
}

# Acknowledge one record by its numeric sequence: move <task>.inbox/NNN.msg into
# handled/ and clear the ladder, escalation, and retry marks that name it.
# Prints "handled NNN.msg" when it moved the record, "already NNN.msg" when the
# sequence is already in handled/ (idempotent success), and fails with status 1
# (message on stderr) for a malformed sequence, a missing record, an inbox or
# handled/ that is not a plain directory (a symlink could redirect the move out
# of the inbox), or a handled/ copy that would be overwritten. The move never
# clobbers.
fm_task_inbox_acknowledge() {  # <state-dir> <task-id> <seq>
  local dir handled want f n base='' mark rec_base
  case "${3-}" in ''|*[!0-9]*) echo "error: not a sequence number: ${3-}" >&2; return 1 ;; esac
  want=$((10#$3))
  dir=$(fm_task_inbox_dir "$1" "$2")
  handled=$(fm_task_inbox_handled_dir "$1" "$2")
  if [ -L "$dir" ] || [ ! -d "$dir" ]; then
    echo "error: no steering inbox for task $2" >&2
    return 1
  fi
  if [ -L "$handled" ] || { [ -e "$handled" ] && [ ! -d "$handled" ]; }; then
    echo "error: handled/ for task $2 is not a plain directory" >&2
    return 1
  fi
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    [ "$n" -eq "$want" ] || continue
    base=${f##*/}
    break
  done
  if [ -z "$base" ]; then
    for f in "$handled"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -eq "$want" ] || continue
      printf 'already %s\n' "${f##*/}"
      return 0
    done
    echo "error: task $2 has no steering message $3" >&2
    return 1
  fi
  if [ -L "$dir/$base" ] || [ ! -f "$dir/$base" ]; then
    echo "error: steering message $base of task $2 is not a regular file" >&2
    return 1
  fi
  mkdir -p "$handled" || return 1
  if [ -e "$handled/$base" ]; then
    echo "error: handled/$base already exists for task $2; refusing to overwrite it" >&2
    return 1
  fi
  mv -n "$dir/$base" "$handled/$base" || return 1
  if [ -e "$dir/$base" ]; then
    echo "error: could not move $base of task $2 into handled/" >&2
    return 1
  fi
  rec_base=$(cut -f1 "$dir/.ring-state" 2>/dev/null || true)
  [ "$rec_base" != "$base" ] || rm -f "$dir/.ring-state" 2>/dev/null || true
  for mark in .escalated .busy-escalated .retry-ring; do
    [ "$(cat "$dir/$mark" 2>/dev/null || true)" != "$base" ] || rm -f "$dir/$mark" 2>/dev/null || true
  done
  printf 'handled %s\n' "$base"
}
