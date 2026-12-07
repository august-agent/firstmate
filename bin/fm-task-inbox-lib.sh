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
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>\t<since-epoch>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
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
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without submission. With config/task-inbox-busy-bound present,
# the watcher instead waits for BUSY_TURN_MAX_SECS since the first consecutive
# busy-deferred due check; the reason includes elapsed seconds and deferral count.
# An allowed due check or acknowledgement resets both the count and start time.
# Legacy two-field busy records start their time bound on the next busy check.
# fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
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
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below) and
# bin/fm-busy-lib.sh's classifier (sourced on first use); the other helpers are
# dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh, and tests. No
# side effects on source beyond its sourced libraries.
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
# The control plane's verified interrupt tables (key, repeat, backend key
# capability) for the agy queued-wedge recovery below. That library is pure
# tables and predicates with no side effects on source, so this direction
# cannot cycle: nothing in the control plane sources the inbox.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-control-lib.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5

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

# Persist before returning "<count> <since-epoch>", so a fresh watcher continues
# the same bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count since now
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count since < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || { count=0; since=; }
  case "${count:-}" in ''|*[!0-9]*) count=0; since= ;; esac
  [ -f "$3" ] || { printf '0 0'; return 0; }
  now=$(date +%s)
  case "${since:-}" in ''|*[!0-9]*) since=$now ;; esac
  if [ "${#since}" -gt 10 ] || [ "$since" -eq 0 ] || [ "$since" -gt "$now" ]; then
    since=$now
  fi
  since=$((10#$since))
  count=$((count + 1))
  if ! { printf '%s\t%s\t%s\n' "$base" "$count" "$since" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0 0'; return 0; }
    return 1
  fi
  printf '%s %s' "$count" "$since"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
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

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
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
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then mv each into its handled/." \
    "$quoted"
}

# Separate-Enter doorbell settle: seconds between the literal doorbell send
# and the separate Enter on the shared path below. Every harness on that path
# evaluates an Enter sent in the same tick as the typed text against a
# still-empty composer and ignores it, so the text must be visible plus
# settled before Enter goes out. One settle covers every harness on the path.
FM_TASK_INBOX_MUSE_SETTLE_DEFAULT=1

fm_task_inbox_muse_settle_secs() {
  local s=${FM_TASK_INBOX_MUSE_SETTLE_SECS:-$FM_TASK_INBOX_MUSE_SETTLE_DEFAULT}
  case "$s" in ''|*[!0-9]*) s=$FM_TASK_INBOX_MUSE_SETTLE_DEFAULT ;; esac
  printf '%s' "$s"
}

# A muse literal that may already have landed: the sequence basename of the
# record whose literal send was accepted but never verified visible, kept in
# <inbox-dir>/.muse-pending with the send outcome after a TAB: nothing for an
# accepted send, `failed` for one that reported failure. A lagging capture is
# not proof the send was lost, so a later ring for the same record reconciles
# this mark without retyping: when the text reads back it submits, while it
# stays unreadable the ring defers again. A failed mark retypes only onto a
# proven empty composer - likely nothing landed - and at most once: the retry
# is marked accepted, so a still-unverifiable line defers from there. That
# bounds a post-commit failure under a frozen capture to two literals before
# the ladder escalates. A ring for any other record ignores a stale mark,
# and the empty-inbox ladder reset drops
# it, so an acknowledged record never blocks a later one. The resulting
# guarantee is at-most-once per unverified delivery: a ring retypes only for
# a record with no mark on a proven empty composer, where the text is
# provably gone. The mark is best-effort bookkeeping: losing it only risks
# the duplication it exists to prevent, never delivery itself - a stuck mark
# still escalates through the ordinary ladder, which names its age.
fm_task_inbox_muse_mark_pending() {  # <inbox-dir> <record-path> [failed|submitted|retried]
  case "${3:-}" in
    failed) printf '%s\tfailed\n' "${2##*/}" > "$1/.muse-pending" 2>/dev/null ;;
    submitted) printf '%s\tsubmitted\n' "${2##*/}" > "$1/.muse-pending" 2>/dev/null ;;
    retried) printf '%s\tretried\n' "${2##*/}" > "$1/.muse-pending" 2>/dev/null ;;
    *) printf '%s\n' "${2##*/}" > "$1/.muse-pending" 2>/dev/null ;;
  esac
}

fm_task_inbox_muse_has_pending() {  # <inbox-dir> <record-path>
  [ -d "$1" ] || return 1
  [ "$(cut -f1 "$1/.muse-pending" 2>/dev/null || true)" = "${2##*/}" ]
}

# A pending mark that still owes one retry: a failed send, or a submitted one
# whose Enter went out but was never verified. An accepted-but-unverified
# send (plain mark) does not qualify: retyping it risks duplicating a line
# that only the capture has not caught up with yet. A spent retry (retried
# mark) never qualifies again, so one retry cannot re-arm itself.
fm_task_inbox_muse_mark_retryable() {  # <inbox-dir> <record-path>
  local kind
  fm_task_inbox_muse_has_pending "$1" "$2" || return 1
  kind=$(cut -f2 -s "$1/.muse-pending" 2>/dev/null || true)
  [ "$kind" = failed ] || [ "$kind" = submitted ]
}

# Mark a send outcome unless the record's retry is already spent: a spent
# retry stays spent through submit, reconcile, and Enter failures, so one
# retry never re-arms itself into a literal per ring.
fm_task_inbox_muse_mark_unless_spent() {  # <inbox-dir> <record-path> <kind>
  [ "$(cut -f2 -s "$1/.muse-pending" 2>/dev/null || true)" = retried ] && return 0
  fm_task_inbox_muse_mark_pending "$1" "$2" "$3"
}

# The sequence number a pending mark names, or nothing when no mark is set.
fm_task_inbox_muse_pending_seq() {  # <inbox-dir>
  local seq
  [ -f "$1/.muse-pending" ] || return 1
  seq=$(cut -f1 "$1/.muse-pending" 2>/dev/null || true)
  seq=${seq%.msg}
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$seq"
}

# Reconcile another record's unresolved literal instead of typing over it.
# Enqueue-time rings target the newest record while an older one may still be
# unverified, so a pending mark for a different sequence bars this ring from
# typing: the older record reconciles through the same submit path, and the
# ring defers when its line no longer reads back. Call only when the marked
# record is still unhandled; a stale mark is cleared by the caller so it
# cannot block later records. Returns 0 submitted, 1 deferred, 2 when an
# Enter keystroke itself failed.
fm_task_inbox_muse_reconcile_other() {  # <inbox-dir> <record-seq> <backend> <target> [expected-label]
  local dir=$1 seq=$2 backend=$3 target=$4 label=${5:-} other line
  other="$dir/$seq.msg"
  line=$(fm_task_inbox_doorbell_line "$other") || return 1
  fm_task_inbox_muse_reconcile "$dir" "$other" "$backend" "$target" "$line" "$label"
}

fm_task_inbox_muse_clear_pending() {  # <inbox-dir>
  rm -f "$1/.muse-pending" 2>/dev/null
}

# The agy queued-wedge check: 0 when this ring must interrupt instead of
# submitting, 1 when there is no wedge and the caller proceeds, 2 when a
# wedge was found but its interrupt key could not be delivered. Only the agy
# harness in this exact queued state ever returns 0: a positively live agent
# whose pane positively shows our doorbell queued behind no running turn -
# the exact queued text is rendered, our line reads back in the composer,
# the pinned idle row is proven with no background task count, and the
# rendered busy read is idle.
# A healthy running turn reads busy and is never interrupted, and a worker
# legitimately waiting on its own background job keeps its task-count row
# and is never interrupted either. This is the one deliberate exception to
# the no-automatic-interrupt rule for re-rings, ordered for this state by
# the fork owner. The interrupt is the control plane's own verified single
# Escape for agy (no clear key), resolved through its tables so a vendor
# change there moves this recovery with it - and it goes out alone: never
# the doorbell text and never Enter in the same step. The pending mark is
# left untouched, so the next ring reconciles and submits through the
# ordinary path.
fm_task_inbox_agy_queued_wedge() {  # <backend> <target> <line> [expected-label]
  local backend=$1 target=$2 line=$3 label=${4:-} capture rendered key repeat i=0
  [ "${FM_COMPOSER_HARNESS:-}" = agy ] || return 1
  # Source in the main shell (not in a substitution) so the composer helpers
  # below resolve, matching fm_task_inbox_composer_holds.
  fm_backend_source "$backend" || return 1
  # Only a positively live agent is ever interrupted: a dead shell keeps no
  # composer, so nothing here could be a wedge, and an unreadable endpoint
  # proves nothing either way.
  [ "$(fm_backend_agent_alive "$backend" "$target" 2>/dev/null)" = alive ] || return 1
  capture=$(fm_backend_capture "$backend" "$target" "${FM_COMPOSER_CAPTURE_LINES:-20}" "$label" 2>/dev/null) || return 1
  printf '%s\n' "$capture" | fm_composer_strip_ansi | grep -qF -- "$FM_COMPOSER_AGY_QUEUED_TEXT" || return 1
  fm_composer_agy_idle_proven "$capture" || return 1
  fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 1
  rendered=$(fm_backend_rendered_busy_state "$backend" "$target" agy 2>/dev/null) || rendered=unknown
  [ "$rendered" = idle ] || return 1
  key=$(fm_control_interrupt_key agy) || return 1
  repeat=$(fm_control_interrupt_repeat agy) || return 1
  fm_control_backend_supports_key "$backend" "$key" || return 1
  while [ "$i" -lt "$repeat" ]; do
    fm_backend_send_key "$backend" "$target" "$key" "$label" >/dev/null 2>&1 || return 2
    i=$((i + 1))
  done
  return 0
}

# Submit a separate-Enter doorbell line: settle first, then one Enter only
# when the line reads back visible, then a second only when it is still
# sitting there unchanged and the worker is not busy. The pre-Enter settle owns the
# visibility contract for every caller - reconcile paths, failed sends,
# and fresh deliveries alike submit through here, so no Enter goes out in
# the same tick as the typed text. The submission attempt is tracked in the
# pending mark: it becomes "submitted" before the first Enter goes out, is
# cleared on a verified-empty composer or a completed second Enter, and
# becomes "failed" when an Enter keystroke itself fails. A composer that changed under the first
# Enter - a restored prompt landing late, a draft appearing, an unreadable
# capture - is never retried into: it reports a deferral with the mark left
# in "submitted" form, so the next ring retries the attempt instead of
# typing a duplicate line. A completed submission - a verified-empty composer
# or both Enters sent - clears the mark: from there the acknowledgement move
# is the delivery proof and the ladder owns the rest. A spent retry stays
# spent: the submit path never writes over a "retried" mark except to clear
# it on success. A worker that turns busy before the second Enter goes out
# keeps the mark and defers: a half-submitted line is not a submission.
# Returns 0 submitted, 1 deferred on an unverified or changed composer or a
# worker that turned busy mid-submit, 2 when an Enter keystroke itself failed.
fm_task_inbox_muse_submit() {  # <inbox-dir> <record-path> <backend> <target> <line> [expected-label]
  local dir=$1 rec=$2 backend=$3 target=$4 line=$5 label=${6:-} cstate settle wedge_rc
  settle=$(fm_task_inbox_muse_settle_secs)
  sleep "$settle"
  fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 1
  [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] || return 1
  # An agy pane holding our line queued behind no running turn is wedged,
  # not busy: interrupt alone through the verified control key and defer, so
  # the next ring submits through the ordinary path. The wedge helper owns
  # the agy-only gate and the interrupt-or-nothing discipline, and the mark
  # below is untouched on this path, so every other harness - and every
  # non-wedged agy ring - reaches the mark unchanged.
  fm_task_inbox_agy_queued_wedge "$backend" "$target" "$line" "$label"
  wedge_rc=$?
  case "$wedge_rc" in
    0) return 1 ;;
    2) return 2 ;;
  esac
  # Persistence before submission, matching the fresh-send guard: when the
  # attempt cannot be recorded, no Enter may go out untracked.
  fm_task_inbox_muse_mark_unless_spent "$dir" "$rec" submitted || return 2
  fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || {
    fm_task_inbox_muse_mark_unless_spent "$dir" "$rec" failed
    return 2
  }
  sleep 0.3
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    empty)
      fm_task_inbox_muse_clear_pending "$dir"
      return 0
      ;;
    pending)
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 1
      if [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" = busy ]; then
        # The second Enter never went out and the line is still sitting
        # there, so this is not a submission: keep the mark and defer
        # rather than reporting success on a half-submitted line.
        return 1
      fi
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || {
        fm_task_inbox_muse_mark_unless_spent "$dir" "$rec" failed
        return 2
      }
      fm_task_inbox_muse_clear_pending "$dir"
      return 0
      ;;
    *) return 1 ;;
  esac
}

# Reconcile a marked muse literal without typing: when the line reads back
# and the worker is idle it submits through the shared submit path - which
# owns the pending mark from there - and otherwise it defers with the mark
# intact. The submit status propagates verbatim - 0 submitted, 1 deferred on
# a changed composer, 2 when an Enter keystroke itself failed - so callers
# never mistake a deferral for a send failure.
fm_task_inbox_muse_reconcile() {  # <inbox-dir> <record-path> <backend> <target> <line> [expected-label]
  local dir=$1 rec=$2 backend=$3 target=$4 line=$5 label=${6:-}
  if fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
    && [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ]; then
    fm_task_inbox_muse_submit "$dir" "$rec" "$backend" "$target" "$line" "$label"
    return
  fi
  return 1
}

# The per-record ring lock: <inbox-dir>/.muse-ring.lock, held across one
# whole ring delivery by the dispatcher so two racing rings cannot interleave
# a check and a type. A waiter blocks for the bounded lock wait; when it
# gets the lock it re-reads state under mutual exclusion and usually finds
# the winner's mark and reconciles, or a clean composer and types exactly
# once. When the wait expires it defers to the next grace. A lock orphaned
# by a killed ring fails safe the same way: the holder check reclaims locks
# whose owner is dead, and anything still held only delays the next attempt.
# Returns 0 with the lock held, 1 when it is held elsewhere or cannot be
# taken; the caller releases with fm_lock_release.
fm_task_inbox_muse_take_ring_lock() {  # <inbox-dir>
  fm_task_inbox_lock_acquire "$1/.muse-ring.lock" || return 1
}

# A stuck muse literal named for the supervisor: when a record with a pending
# mark escalates, the mark's age says how long the line went unverified. Empty
# when there is no mark or it is younger than the ladder's own budget horizon
# (ring attempts times grace), so only a mark that outlived every delivery
# attempt it could have reconciled annotates the escalation.
fm_task_inbox_muse_stale_note() {  # <state-dir> <task-id>
  local dir mark age horizon
  dir=$(fm_task_inbox_dir "$1" "$2")
  mark="$dir/.muse-pending"
  [ -f "$mark" ] || return 1
  age=$(fm_path_age "$mark") || return 1
  horizon=$(( $(fm_task_inbox_ring_max) * $(fm_task_inbox_grace_secs) ))
  [ "$age" -ge "$horizon" ] || return 1
  printf ' (its doorbell literal went unverified for %ss; the composer may never have shown it)' "$age"
}

# The separate-Enter doorbell path, shared by every harness in
# fm_task_inbox_separate_enter_harness: the worker drops a doorbell whose
# Enter lands before its text is visible, so this path types the doorbell as
# one literal send and only then sends Enter as a separate keystroke, retrying
# Enter without retyping. The one interrupt this path ever sends is the agy
# queued-wedge recovery in the submit path, which goes out alone and only in
# that positively detected state. The dispatcher holds a
# per-record lock across the whole
# delivery, so concurrent rings serialize instead of typing twice. The
# pending mark carries the send outcome, so every later ring reconciles
# before typing: an accepted but unverified send defers, while a failed send
# retypes only onto a proven empty composer and only once - the retry is
# marked accepted either way, bounding a post-commit failure under a frozen
# capture to two literals. A mark for another record bars typing: its line
# is submitted first, its failed send is retried onto an empty composer, or
# the ring defers. A lagging capture is not proof the send was lost
# and a second literal would concatenate onto the first. Only a backend with
# no literal primitive falls back to the shared path, because no input was
# attempted there. This path never clears:
# an advisory capture must not authorize a destructive operation. A composer
# proven to hold other text is skipped exactly like the generic path, and an
# unreadable composer defers without typing at all. Returns 0 rang, 1
# skipped or deferred on a protected or unverified composer, 2 the send
# failed, 3 the endpoint is positively dead or missing. Like the generic path,
# no return value proves delivery; the acknowledgement move into handled/ is
# the only delivery proof.
fm_task_inbox_ring_muse() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate dir rc RETRY seq
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  dir=${rec%/*}
  RETRY=0
  if fm_task_inbox_muse_has_pending "$dir" "$rec"; then
    fm_task_inbox_muse_reconcile "$dir" "$rec" "$backend" "$target" "$line" "$label"
    rc=$?
    case "$rc" in
      0) return 0 ;;
      2) return 2 ;;
    esac
    cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
    if [ "$cstate" = empty ] && fm_task_inbox_muse_mark_retryable "$dir" "$rec"; then
      fm_task_inbox_muse_clear_pending "$dir"
      RETRY=1
    else
      return 1
    fi
  elif seq=$(fm_task_inbox_muse_pending_seq "$dir"); then
    if [ -f "$dir/$seq.msg" ]; then
      fm_task_inbox_muse_reconcile_other "$dir" "$seq" "$backend" "$target" "$label"
      rc=$?
      case "$rc" in
        0) return 0 ;;
        2) return 2 ;;
      esac
      # Deferred on an unreadable or foreign composer: an older send that
      # failed before landing - or was submitted but never verified - still
      # owes one retry, so reconcile it the way the current record would be -
      # by switching the subject to the older record and falling through to
      # the ordinary dispatch below. An accepted-but-unverified older send
      # keeps deferring instead.
      cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
      if [ "$cstate" = empty ] && fm_task_inbox_muse_mark_retryable "$dir" "$dir/$seq.msg"; then
        fm_task_inbox_muse_clear_pending "$dir"
        RETRY=1
        rec="$dir/$seq.msg"
        if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
          return 2
        fi
      else
        return 1
      fi
    else
      fm_task_inbox_muse_clear_pending "$dir"
    fi
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      if fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        && [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ]; then
        fm_task_inbox_muse_submit "$dir" "$rec" "$backend" "$target" "$line" "$label"
        return
      fi
      return 1
      ;;
    # An ambiguous composer falls through with an empty one, but the recheck
    # below only authorizes typing onto a proven empty composer: anything
    # else reconciles without typing, so an unreadable composer defers
    # instead of risking input onto a draft nobody can see.
    empty|*) : ;;
  esac
  # The dispatcher serializes rings across this window, so no second ring can
  # interleave its own check and type: re-check under the held lock anyway,
  # because the composer may have changed since the first read.
  if fm_task_inbox_muse_has_pending "$dir" "$rec"; then
    fm_task_inbox_muse_reconcile "$dir" "$rec" "$backend" "$target" "$line" "$label"
    return
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  if [ "$cstate" != empty ]; then
    fm_task_inbox_muse_reconcile "$dir" "$rec" "$backend" "$target" "$line" "$label"
    return
  fi
  # Persistence before input: when the mark cannot be written, sending
  # proceeds without the state that prevents retyping, so refuse instead.
  # A stuck writer escalates through the ordinary ladder rather than
  # duplicating silently on every re-ring. A retry records its spent
  # allowance the same way, so a later deferral never re-arms it.
  if [ "$RETRY" = 1 ]; then
    fm_task_inbox_muse_mark_pending "$dir" "$rec" retried || return 2
  elif ! fm_task_inbox_muse_mark_pending "$dir" "$rec"; then
    return 2
  fi
  fm_backend_send_literal "$backend" "$target" "$line" "$label" >/dev/null 2>&1
  case "$?" in
    0) : ;;
    # Unsupported, with no input attempted: the shared submit path is safe.
    2)
      fm_task_inbox_muse_clear_pending "$dir"
      fm_task_inbox_ring_submit "$backend" "$target" "$rec" "$label"
      return
      ;;
    # Failed: the attempt is uncertain, so record the outcome and look before
    # deciding: a first failure marks the record failed, while a retry that
    # fails leaves the plain mark the retry's own type wrote. When the line
    # reads back it landed despite the failure, it joins the ordinary
    # settle-and-verify path below - which owns the mark from there - so the
    # text earns no exemption from the settle. This deliberately retypes after
    # a failed send on a proven empty composer: a clean failure - by far the
    # common case, where nothing landed - then recovers on the next ring,
    # while a post-commit failure under a frozen capture duplicates at most
    # once and escalates with the line intact for the supervisor. Never
    # retyping would trade that recovery for a quieter lockout; the ladder
    # bounds either outcome to an escalation.
    *)
      [ "$RETRY" = 1 ] || fm_task_inbox_muse_mark_pending "$dir" "$rec" failed
      if ! fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        || [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" = busy ]; then
        return 2
      fi
      ;;
  esac
  # The submit path owns the settle-and-verify sequence - and the pending
  # mark from here - so every Enter, fresh, reconciled, or retried, waits
  # out the same settle first.
  fm_task_inbox_muse_submit "$dir" "$rec" "$backend" "$target" "$line" "$label"
  return
}

# Recorded delivery attempts for one record: the count in .ring-state, or 0
# when this record has no recorded attempt yet. Lets the watcher tell a first
# delivery from a re-ring without reparsing the ladder.
fm_task_inbox_ring_count() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  printf '%s' "$count"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped because the composer PROVENLY holds pending text
# other than our own doorbell (the watcher re-rings later), 2 the backend send
# failed, 3 skipped because the endpoint is positively dead or missing (nothing
# typed; recovery owns the record). No return value is delivery proof; the
# acknowledgement move is the only delivery signal.
# The skip is deliberately narrow: only an exact `pending` verdict can defer,
# because there our Enter could submit someone's real half-typed content.
# `pending-unproven` and `unknown` still ring - the worst outcome is a garbled
# CONSTANT line the worker recovers semantically, while skipping on ambiguous
# verdicts would starve a harness whose idle screen the classifier cannot
# positively identify (that classifier is advisory here by design).
# A pending composer holding exactly our own doorbell line is a previous ring
# whose Enter never landed, so on an agent not reported busy it is submitted
# rather than skipped; skipping it would block every later ring. On both paths
# a lost first Enter gets one confirmed retry. "Busy" there needs a native busy
# verdict that the recorded task's shared classifier does not overrule
# (fm_task_inbox_ring_busy).
fm_task_inbox_ring_submit() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        && ! fm_task_inbox_ring_busy "$backend" "$target" "$rec" "$label" \
        || return 1
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      sleep 0.3
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 0
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      return 0
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>/dev/null); then
    return 2
  fi
  # The verdict is read only to report a failed keystroke; every other value
  # (empty, pending, unknown, ...) is deliberately ignored, never proof.
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Harnesses whose workers drop a doorbell Enter sent in the same tick as its
# text share the literal-then-separate-Enter ring path below: muse (verified
# in the reliability fix) and agy, whose typed-but-unsubmitted doorbells
# stacked in the composer until one manual Enter submitted them all. Every
# other harness keeps the shared submit path unchanged.
fm_task_inbox_separate_enter_harness() {  # [harness]
  case "${1:-${FM_COMPOSER_HARNESS:-}}" in muse|agy) return 0 ;; esac
  return 1
}

# Ring the doorbell, best-effort, through the harness-scoped delivery path.
# A separate-Enter harness (see above) rings through fm_task_inbox_ring_muse
# (one literal plus a separate Enter, never a clear); every other harness
# keeps the shared submit path unchanged. The only interrupt any ring sends
# is the agy queued-wedge recovery inside the submit path below, which owns
# its agy-only gate and its interrupt-or-nothing discipline. A separate-Enter
# ring holds the per-record ring lock across the whole delivery so two rings
# racing the same empty composer cannot both type: the loser waits out the
# winner's window and reconciles instead.
# A lock the winner orphaned by dying fails safe: the waiter times out,
# defers, and the ladder escalates on schedule.
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local dir rc
  if ! fm_task_inbox_separate_enter_harness; then
    fm_task_inbox_ring_submit "$@"
    return
  fi
  dir=${3%/*}
  if [ ! -d "$dir" ]; then
    fm_task_inbox_ring_muse "$@"
    return
  fi
  # Liveness before locking: a positively dead or missing endpoint reports
  # unavailable even when another ring holds the lock, so the caller never
  # mistakes contention for delivery and never spends a retry meant for a
  # skipped or failed send.
  case "$(fm_backend_agent_state "$1" "$2" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  fm_task_inbox_muse_take_ring_lock "$dir" || return 1
  fm_task_inbox_ring_muse "$@"
  rc=$?
  fm_lock_release "$dir/.muse-ring.lock"
  return "$rc"
}

# Whether the ring's target is busy: the backend's native verdict is busy and,
# when the record's task has metadata, fm-busy-lib.sh's classifier agrees. A
# native read that is not busy never defers, so a stale recorded busy (a manual
# interrupt fires no Stop hook) cannot strand our doorbell. A native busy alone
# does not defer either: a Herdr `working` left over a Claude pane whose hooks
# report idle would keep skipping our doorbell while the watcher's guard calls
# the pane idle and spends the ladder toward a false escalation. The classifier
# gets the same 40-line tail the watcher passes, so its launch-prompt and
# launch-auth checks apply here too. Without metadata the native verdict stands.
fm_task_inbox_ring_busy() {  # <backend> <target> <record-path> [expected-label]
  local dir=${3%/*} state task harness tail40
  [ "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)" = busy ] || return 1
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  state=${dir%/*}
  [ -n "$task" ] && [ -f "$state/$task.meta" ] || return 0
  if ! declare -F fm_busy_is_busy >/dev/null; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-busy-lib.sh" || return 0
  fi
  harness=$(fm_meta_get "$state/$task.meta" harness)
  tail40=$(fm_backend_capture "$1" "$2" 40 "${4:-}" 2>/dev/null) || tail40=
  fm_busy_is_busy "$1" "$2" "$harness" "$task" "$state" "$tail40" 2>/dev/null
}

# Whether the composer's content, ignoring line wrapping, is exactly <line>.
fm_task_inbox_composer_holds() {  # <backend> <target> <line> [expected-label]
  local cap held
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  held=$(fm_composer_extract_selected_content styled=0 "$cap") || return 1
  [ -n "$held" ] && [ "$(printf '%s' "$held" | tr -d '[:space:]')" = "$(printf '%s' "$3" | tr -d '[:space:]')" ]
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
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last mark mark_seq
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    # Normally all absent; test first so an idle poll forks no rm per task.
    for mark in "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state"; do
      if [ -e "$mark" ] || [ -L "$mark" ]; then rm -f "$mark" 2>/dev/null || true; fi
    done
    # A pending mark outlives this reset while its record is still unhandled:
    # oldest_unhandled skips fire-and-forget records, so an empty ladder here
    # does not mean the inbox is empty, and dropping the mark would let the
    # fire-and-forget retry below retype onto an unverified literal. The
    # check and removal run under the ring lock so a concurrent ring cannot
    # publish a new mark in between; on contention the cleanup waits for the
    # next poll.
    if FM_TASK_INBOX_LOCK_WAIT_SECS=0 fm_task_inbox_muse_take_ring_lock "$dir" 2>/dev/null; then
      if ! mark_seq=$(fm_task_inbox_muse_pending_seq "$dir" 2>/dev/null) \
        || [ ! -f "$dir/$mark_seq.msg" ]; then
        rm -f "$dir/.muse-pending" 2>/dev/null || true
      fi
      fm_lock_release "$dir/.muse-ring.lock"
    fi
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
