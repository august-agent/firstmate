#!/usr/bin/env bash
# Behavior tests for the Claude Stop-owned watcher auto-arm
# (bin/fm-claude-stop-autoarm.sh, docs/watcher-continuity.md).
#
# The hook fires as a Claude asyncRewake Stop hook. These tests run it hermetically
# as a child of a fake harness (a bash symlink named "claude") whose pid is
# written into the fixture home's state/.lock for ordinary owned-lock cases.
# Stale-owner cases instead leave a dead recorded pid for the hook to reclaim
# through the real fm-lock.sh path. The arm wrapper is a per-test fixture, so no
# real watcher, model, or fleet state is touched.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child, and grep needles are literal strings
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-autoarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

# Copy the hook and its sourced dependencies into a fixture checkout.
install_autoarm_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-claude-stop-recovery.sh" "$dir/bin/fm-claude-stop-recovery.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-omp-process-lib.sh" "$dir/bin/fm-omp-process-lib.sh"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-lease-lib.sh" "$dir/bin/fm-lease-lib.sh"
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/fm-afk-contract.sh"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/fm-classify-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh"
}

# A Claude home runs the supervision host unless config/supervision-host-off
# opts it out, so the fixture home opts out: most cases exercise the plain arm,
# and the supervision-host cases below remove the opt-out.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-autoarm-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked git worktree: the shape every crewmate/scout task worktree
# has (git-dir != git-common-dir), which must keep the hook inert.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/autoarm-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

# Run the hook as a child of the fake harness holding the fixture home's
# session lock. $1 = fixture dir. $2 = optional Stop payload, defaulting to a
# bare Claude-shaped payload with no transcript_path. Any extra env
# assignments must be exported before invocation. Captures stdout+stderr;
# exit code on stdout of the caller.
run_autoarm() {
  local dir=$1 payload=${2:-'{"session_id":"sess-autoarm","stop_hook_active":false}'} rc=0
  printf '%s\n' "$payload" \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1 || rc=$?
  printf 'RC=%s\n' "$rc" >&2
  return "$rc"
}

# Arm fixture variants, installed per test as <dir>/bin/fm-watch-arm.sh.
write_arm_fixture() {
  local dir=$1 kind=$2
  # Every fixture records the hook's foreground arms in state/arm-ran. A handling
  # successor (FM_WATCH_PREDECESSOR_ARM_PID set) is recorded apart in
  # state/successor-ran so attempt counts stay about the foreground; it confirms
  # a started watcher and exits, parks while state/successor-park exists, or
  # fails while state/successor-fail exists.
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'arm=%s predecessor=%s\n' "$$" "$FM_WATCH_PREDECESSOR_ARM_PID" >> "$FM_HOME/state/successor-ran"
  if [ -e "$FM_HOME/state/successor-fail" ]; then
    printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
    exit 1
  fi
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  while [ -e "$FM_HOME/state/successor-park" ]; do sleep 0.05; done
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
SH
  case "$kind" in
    actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    failed)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    clean)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    benign-live)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    recovered-live)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
if [ ! -e "$FM_HOME/state/recovery-attempted" ]; then
  : > "$FM_HOME/state/recovery-attempted"
  printf 'watcher: FAILED - cycle ended without an actionable reason\n'
  exit 1
fi
printf 'pending:downtime:recovered-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: recovered watcher wake\n'
SH
      ;;
    actionable-many)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'stale: fixture-%s actionable\n' "$i"; done
exit 0
SH
      ;;
    reset-boundary)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
if [ ! -e "$FM_HOME/state/reset-attempted" ]; then
  : > "$FM_HOME/state/reset-attempted"
  exit 1
fi
: > "$FM_HOME/state/arm-waiting"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'pending:downtime:reset-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: recovered watcher wake\n'
exit 0
SH
      ;;
    slow-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
sleep 2
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: slow fixture\n'
exit 0
SH
      ;;
    blocking-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
sleep 6
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    supersede-then-fail)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'epoch=999 owner_pid=1 outcome=arming updated_at=%s\nfixture-superseder-identity\n' "$(date +%s)" \
  > "$FM_HOME/state/.claude-autoarm-epoch"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    meta-vanishes)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
rm -f "$FM_HOME/state/task.meta"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture\n'
exit 0
SH
      ;;
    afk-appears)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
: > "$FM_HOME/state/.afk"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    records-grace)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf '%s\n' "${FM_GUARD_GRACE:-unset}" > "$FM_HOME/state/arm-received-grace"
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    attached-delivered)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: task.status done: fixture peer cycle ended\n'
exit 0
SH
      ;;
    gated-actionable)
      # Cycle whose watcher closes only when the test releases it, so a second
      # session can fire its Stop while the cycle is still under way.
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
echo "$$" >> "$FM_HOME/state/arm-ran"
while [ ! -e "$FM_HOME/state/arm-release" ]; do sleep 0.02; done
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: %s/state/tfmut-116.turn-ended\n' "$FM_HOME"
exit 0
SH
      ;;
    *)
      echo "unknown arm fixture: $kind" >&2
      return 2
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

epoch_outcome() {
  sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

# Run the hook in the background under the fake harness, output captured to a
# file. Sets RUN_AUTOARM_BG_PID (a direct child of the calling shell, so the
# caller can `wait` on it for the hook's exit status).
RUN_AUTOARM_BG_PID=
run_autoarm_bg() {
  local dir=$1 out=$2 session_id=${3:-}
  printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" python3 -c '
import os, signal, sys
# Noninteractive bash backgrounds inherit ignored SIGINT. Restore the host
# signal disposition before exec so the fixture can exercise the INT trap too.
signal.signal(signal.SIGINT, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])
' "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        if [ -n "$1" ]; then
          export CLAUDE_CODE_SESSION_ID=$1 CLAUDE_PID=$$
          printf "%s\n" "$1" > "$FM_HOME/state/.lock-session"
        fi
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' _ "$session_id" > "$out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$dir
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

# --- registration contract ----------------------------------------------------

# --- scope and gates ----------------------------------------------------------

test_inert_in_child_worktree() {
  local base dir out status
  base="$TMP_ROOT/crew-base"
  dir="$TMP_ROOT/crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stay inert in a child task worktree"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed inside a child worktree"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch inside a child worktree"
  pass "auto-arm: inert in a linked child worktree even when in-flight"
}

test_inert_without_session_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/no-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # No state/.lock: run the hook directly (no fake harness, no lock file).
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" bash "$dir/bin/fm-claude-stop-autoarm.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must stay inert when no session holds the home lock"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed without a session lock"
  pass "auto-arm: inert with no session lock"
}

test_reclaims_stale_session_lock_before_arming() {
  local dir out status expected_owner actual_owner
  dir=$(make_primary_dir "$TMP_ROOT/stale-lock")
  : > "$dir/state/task.meta"
  printf '9999999\n' > "$dir/state/.lock"
  write_arm_fixture "$dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1); status=$?
  expect_code 2 "$status" "a dead recorded session owner must be reclaimed before the actionable rewake"
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  [ "$actual_owner" = "$expected_owner" ] || fail "stale session lock was not claimed by the current harness: expected $expected_owner, got $actual_owner"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm after reclaiming the stale session lock"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "stale-lock recovery must record outcome=rewake"
  pass "auto-arm: a demonstrably dead recorded session owner is reclaimed through fm-lock.sh before arming"
}

test_reclaims_zombie_session_lock_before_arming() {
  local dir fakeproc owner out status expected_owner actual_owner
  dir=$(make_primary_dir "$TMP_ROOT/zombie-session-lock")
  fakeproc="$dir/proc"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  "$FAKE_CLAUDE" -c 'sleep 60; :' &
  owner=$!
  printf '%s\n' "$owner" > "$dir/state/.lock"
  mkdir -p "$fakeproc/$owner"
  printf '%s (claude) Z 1\n' "$owner" > "$fakeproc/$owner/stat"
  out=$(printf '%s\n' '{"session_id":"zombie"}' \
    | FM_PROC_ROOT_OVERRIDE="$fakeproc" FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1); status=$?
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  expect_code 2 "$status" "a zombie recorded session owner must be reclaimed before the actionable rewake"
  [ "$actual_owner" = "$expected_owner" ] \
    || fail "zombie session lock was not claimed by the current harness: expected $expected_owner, got $actual_owner"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm after reclaiming the zombie session lock"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "zombie-lock recovery must record outcome=rewake"
  pass "auto-arm: a zombie recorded session owner is reclaimed through fm-lock.sh before arming"
}

test_inert_when_lock_held_by_other_harness() {
  local dir other out status owner_after
  dir=$(make_primary_dir "$TMP_ROOT/other-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # The trailing no-op keeps the fake harness process alive instead of allowing
  # bash to exec the final sleep into a non-harness process.
  "$FAKE_CLAUDE" -c 'sleep 60; :' &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  owner_after=$(cat "$dir/state/.lock")
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "hook must stay inert when another live harness holds the session lock"
  [ "$owner_after" = "$other" ] || fail "hook replaced another live harness owner: expected $other, got $owner_after"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while another session owned the lock"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch while another session owned the lock"
  pass "auto-arm: inert without arm, rewake, or lock replacement when another live harness owns the home"
}

test_inert_when_afk() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk")
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must never arm or rewake while away mode owns triage"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while state/.afk existed"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "AFK without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "AFK without positive recovery reset the attended alarm"
  pass "auto-arm: inert while AFK owns supervision"
}

test_stale_lock_recovery_preserves_afk_and_need_gates() {
  local afk_dir idle_dir out status
  afk_dir=$(make_primary_dir "$TMP_ROOT/stale-afk")
  : > "$afk_dir/state/task.meta"
  : > "$afk_dir/state/.afk"
  printf '9999999\n' > "$afk_dir/state/.lock"
  write_arm_fixture "$afk_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-afk"}' | FM_HOME="$afk_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the AFK gate"
  [ "$(cat "$afk_dir/state/.lock")" = 9999999 ] || fail "AFK stale lock was reclaimed despite away ownership"
  [ ! -e "$afk_dir/state/arm-ran" ] || fail "stale AFK home armed"

  idle_dir=$(make_primary_dir "$TMP_ROOT/stale-idle")
  printf '9999999\n' > "$idle_dir/state/.lock"
  write_arm_fixture "$idle_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-idle"}' | FM_HOME="$idle_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the supervision-need gate"
  [ "$(cat "$idle_dir/state/.lock")" = 9999999 ] || fail "idle stale lock was reclaimed without supervision need"
  [ ! -e "$idle_dir/state/arm-ran" ] || fail "stale idle home armed"
  pass "auto-arm: stale-owner recovery leaves the AFK and supervision-need gates unchanged"
}

test_resolves_outermost_claude_pid_in_nested_bgspare_chain() {
  local dir out status inner_pid lock_pid
  dir=$(make_primary_dir "$TMP_ROOT/nested-chain")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # A genuine multi-level contiguous claude-named ancestry: the hook fires
  # inside an inner fake-claude process (its recorded pid is distinct from its
  # own parent, a second, outer fake-claude process holding the session lock -
  # the bg-spare shape). Only the outer pid may own the lock; a
  # first-match-wins walk would resolve to the inner pid instead and leave the
  # hook inert. The inner process records its own pid before running the hook
  # so bash cannot tail-exec-collapse it into the outer pid, which would
  # collapse the two-hop chain this test depends on down to one hop.
  out=$(printf '%s\n' '{"session_id":"nested"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FAKE_CLAUDE" -c "
          printf \"%s\n\" \"\$\$\" > \"\$FM_HOME/state/inner-pid\"
          \"\$FM_HOME/bin/fm-claude-stop-autoarm.sh\"
        "
      ' 2>&1); status=$?
  inner_pid=$(cat "$dir/state/inner-pid" 2>/dev/null || true)
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null || true)
  [ -n "$inner_pid" ] && [ "$inner_pid" != "$lock_pid" ] \
    || fail "test setup did not produce a genuine two-hop claude chain: inner=$inner_pid lock=$lock_pid"
  expect_code 2 "$status" "a nested contiguous claude ancestry must resolve to the outer lock-owning pid and arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not resolve past the inner claude-named process to the outer lock owner"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "nested-chain arm must record outcome=rewake"
  pass "auto-arm: resolves the outermost pid of a nested contiguous claude ancestry (bg-spare chain)"
}

test_inert_when_fleet_idle() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/idle")
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must exit 0 in an idle home with no X-mode poll"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed an idle home"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "idle state without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "idle state without positive recovery reset the attended alarm"
  pass "auto-arm: inert with nothing in flight and no X-mode need"
}

# --- the armed cycle ----------------------------------------------------------

test_actionable_close_rewakes_with_reason() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/actionable")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an actionable arm close must exit 2 so Claude rewakes"
  assert_contains "$out" "firstmate watcher wake" "rewake must carry the wake banner"
  assert_contains "$out" "stale: fixture-win actionable" "rewake must carry the arm's reason line"
  assert_contains "$out" "bin/fm-wake-drain.sh" "rewake must direct the drain-first protocol"
  assert_contains "$out" "do NOT run bin/fm-watch-arm.sh" "rewake must forbid a duplicate model re-arm"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" session_pid)" = "$(cat "$dir/state/.lock")" ] \
    || fail "rewake epoch must bind the lock-owning Claude session"
  [ "$(epoch_field "$dir" recovery_generation)" = fixture-generation ] \
    || fail "rewake epoch must bind the watcher recovery generation"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "owner lock must be released after the cycle"
  [ -e "$dir/state/arm-ran" ] || fail "hook never foregrounded the arm wrapper"
  pass "auto-arm: actionable close translates to exactly one exit-2 rewake with reason"
}

# pi-code (Pi's Claude-hook compatibility extension) delivers a Claude-shaped
# Stop payload but awaits the hook with no asyncRewake support, so the hook
# must stand down or it wedges Pi's turn for the declared timeout (issue
# #3343). The discriminator is the payload's transcript_path: pi-code stamps
# Pi's own session file under .pi/, which a Claude transcript path never
# contains, so the stand-down must not overmatch a genuine Claude payload or a
# payload with no transcript_path at all.
test_stands_down_only_on_pi_code_transcript_path() {
  local dir out status

  dir=$(make_primary_dir "$TMP_ROOT/picode-pi")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-pi","stop_hook_active":false,"transcript_path":"/home/u/.pi/agent/sessions/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stand down silently on a pi-code-delivered transcript_path"
  [ -z "$out" ] || fail "pi-code stand-down printed output: $out"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed on a pi-code-delivered payload"

  dir=$(make_primary_dir "$TMP_ROOT/picode-claude")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-claude","stop_hook_active":false,"transcript_path":"/home/u/.claude/projects/-home-u--pi-proj/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 2 "$status" "a Claude-shaped transcript_path must still arm and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm with a Claude-shaped transcript_path present"

  dir=$(make_primary_dir "$TMP_ROOT/picode-none")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a payload without transcript_path must still arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm without a transcript_path"

  pass "auto-arm: stands down only on a pi-code-delivered transcript_path (/.pi/)"
}

test_actionable_close_with_live_successor_rewakes_once() {
  local dir out out2 out3 status status2 status3 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/actionable-live-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live successor for actionable close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"

  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  write_arm_fixture "$dir" benign-live
  out2=$(FM_CLAUDE_AUTOARM_ATTEMPTS=3 run_autoarm "$dir" 2>/dev/null); status2=$?

  expect_code 2 "$status" "an actionable close must rewake when a live successor already exists"
  expect_code 2 "$status2" "repeated non-actionable closes must report exhausted delivery recovery"
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "actionable close with a live successor did not emit exactly one wake banner: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^stale: fixture-win actionable')" -eq 1 ] \
    || fail "actionable close with a live successor did not surface its reason exactly once: $out"
  assert_contains "$out2" "auto-arm FAILED" "exhausted attachment recovery was not reported"
  [[ "$out2" != *"stale: fixture-win actionable"* ]] || fail "repeated hook duplicated the delivered actionable result: $out2"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "healthy failed arms escaped the retry bound"
  kill -0 "$pid" 2>/dev/null || fail "actionable delivery stopped or replaced the live successor"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "exhausted delivery recovery must record outcome=failed"

  out3=$(FM_CLAUDE_AUTOARM_ATTEMPTS=3 run_autoarm "$dir" 2>/dev/null); status3=$?
  expect_code 2 "$status3" "healthy but undelivered recovery must keep the bounded retry handoff"
  assert_contains "$out3" "suppressed continuation" "healthy failed arms did not carry the suppressed continuation reason: $out3"
  assert_not_contains "$out3" "automatic supervision mechanism is broken" "healthy failed arms repeated the episode notice: $out3"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "healthy failed arms reset their own failure episode"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 7 ] || fail "consecutive healthy failures exceeded their retry budgets"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: actionable close survives a healthy successor without duplicate delivery"
}

# A StopFailure firing is the API-error turn end that skips the whole Stop
# phase, and it must drive the same claim/arm/rewake cycle a Stop does. No
# Stop phase charges the guard's block budget during an error storm, so every
# StopFailure-driven exit-2 continuation is paced instead: one inside the
# previous one's cooldown waits out the remainder and then still delivers,
# because dropping it would leave no further hook firing. An ordinary Stop is
# never paced, and an expired cooldown delivers at once.
test_stopfailure_close_rewakes_paced_per_cooldown() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure firing with an actionable close must rewake like Stop"
  assert_contains "$out" "stale: fixture-win actionable" "StopFailure rewake must carry the arm's reason line"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "StopFailure epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ -e "$dir/state/arm-ran" ] || fail "the StopFailure hook never ran the arm"
  [ -e "$marker" ] || fail "the committed StopFailure rewake never recorded its cooldown marker"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  # Decimal configuration accepts leading zeros: 08 must wait eight seconds,
  # not abort as an invalid octal once the previous commit's marker exists.
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=08 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a StopFailure inside the cooldown must still deliver its rewake once the cooldown elapses"
  assert_contains "$out" "stale: fixture-win actionable" "the paced StopFailure rewake must carry the arm's reason line"
  [ "$elapsed" -ge 5 ] || fail "a StopFailure inside an 08s decimal cooldown set 1s ago must wait it out before delivering, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the paced StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 5 )) ] || fail "the paced StopFailure rewake must restart the cooldown at its commit"

  : > "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=60 run_autoarm "$dir" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "an ordinary Stop inside the cooldown window must still rewake"
  [ "$elapsed" -lt 60 ] || fail "an ordinary Stop must never wait out the StopFailure cooldown, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the ordinary Stop must record outcome=rewake, got: $(epoch_outcome "$dir")"

  fm_touch_epoch $(( $(date +%s) - 400 )) "$marker"
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure after the cooldown must rewake the still-pending wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the post-cooldown StopFailure must record outcome=rewake, got: $(epoch_outcome "$dir")"

  pass "auto-arm: StopFailure rewakes are paced to one per cooldown and never dropped"
}

# A persistent API error with a broken watcher start reaches the failure
# continuations instead of an actionable rewake. They are StopFailure-driven
# exit-2 continuations too, so the same pace must bound the notice and every
# suppressed retry after it, or error -> failure rewake -> error runs at full
# speed with no Stop phase to charge the guard's budget.
test_stopfailure_failure_continuations_are_paced() {
  local dir out status fail_payload marker t0 elapsed
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"authentication_failed","transcript_path":"/tmp/sess.jsonl"}'

  dir=$(make_primary_dir "$TMP_ROOT/stopfailure-failed")
  marker="$dir/state/.claude-autoarm-stopfailure-rewake"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  expect_code 2 "$status" "a StopFailure with a broken watcher start must deliver the failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the StopFailure failure notice must describe the broken mechanism"
  [ -e "$marker" ] || fail "the StopFailure failure notice must start the continuation cooldown"

  fm_touch_epoch $(( $(date +%s) - 1 )) "$marker"
  t0=$(date +%s)
  out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=6 run_autoarm "$dir" "$fail_payload" 2>/dev/null); status=$?
  elapsed=$(( $(date +%s) - t0 ))
  expect_code 2 "$status" "a suppressed StopFailure failure retry must still keep the retry alive"
  assert_contains "$out" "suppressed continuation" "the paced failure retry must carry its one-line reason: $out"
  [ "$elapsed" -ge 3 ] || fail "a StopFailure failure retry inside a 6s cooldown set 1s ago must wait it out, took ${elapsed}s"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "the paced failure retry must record failed-suppressed, got: $(epoch_outcome "$dir")"
  [ "$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker")" -ge $(( t0 + 3 )) ] || fail "the paced failure retry must restart the cooldown at its commit"

  pass "auto-arm: StopFailure failure continuations are paced by the same cooldown"
}

# A StopFailure continuation that waits out the cooldown must re-honor the
# gates it passed before the arm: AFK hands supervision to the away daemon and
# a vanished need leaves nothing to supervise, so either one appearing during
# the wait ends the firing silently instead of waking the primary late.
test_stopfailure_paced_rewake_honors_afk_and_need_after_wait() {
  local dir case_name status fail_payload rcfile hook_pid
  fail_payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
  for case_name in afk need; do
    dir=$(make_primary_dir "$TMP_ROOT/stopfailure-wait-$case_name")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" actionable
    : > "$dir/state/.claude-autoarm-stopfailure-rewake"
    rcfile="$dir/hook-rc"
    ( FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=5 run_autoarm "$dir" "$fail_payload" >/dev/null 2>&1; echo "$?" > "$rcfile" ) &
    hook_pid=$!
    for _ in $(seq 1 100); do
      [ -e "$dir/state/successor-ran" ] && break
      sleep 0.05
    done
    [ -e "$dir/state/successor-ran" ] || fail "$case_name: the paced StopFailure never reached its handling successor"
    sleep 0.5
    [ ! -e "$rcfile" ] || fail "$case_name: the StopFailure inside the cooldown finished before waiting it out"
    if [ "$case_name" = afk ]; then
      : > "$dir/state/.afk"
    else
      rm -f "$dir/state/task.meta"
    fi
    wait "$hook_pid"
    status=$(cat "$rcfile")
    expect_code 0 "$status" "$case_name appearing during the StopFailure cooldown wait must end the firing silently"
    if [ "$case_name" = afk ]; then
      [ "$(epoch_outcome "$dir")" = afk ] || fail "AFK during the wait must record outcome=afk, got: $(epoch_outcome "$dir")"
    else
      [ "$(epoch_outcome "$dir")" = clean ] || fail "a vanished need during the wait must record outcome=clean, got: $(epoch_outcome "$dir")"
    fi
  done
  pass "auto-arm: a paced StopFailure rewake stands down when AFK or a lost need appears during its wait"
}

# An arm that attached to a peer cycle returns when that cycle ends with the wake
# the peer delivered. Pi, omp, and OpenCode start the next arm before notifying
# the model; the hook must do the same, naming the closed arm as the successor's
# predecessor, and the successor must outlive the hook's exit-2 rewake.
test_attached_cycle_end_starts_handling_successor() {
  local dir out status foreground predecessor successor i
  dir=$(make_primary_dir "$TMP_ROOT/attached-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-park"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an attached cycle's delivered wake must still rewake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must carry the delivered reason"
  [ -s "$dir/state/successor-ran" ] \
    || fail "the hook returned from the ended attached cycle without starting a handling successor"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] \
    || fail "exactly one handling successor must start per actionable close: $(cat "$dir/state/successor-ran")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 1 ] || fail "the foreground arm must run once"
  foreground=$(cat "$dir/state/arm-ran")
  predecessor=$(sed -n 's/^arm=[0-9]* predecessor=\([0-9]*\)$/\1/p' "$dir/state/successor-ran")
  [ "$predecessor" = "$foreground" ] \
    || fail "the successor must name the closed foreground arm $foreground as its predecessor, got: $(cat "$dir/state/successor-ran")"
  successor=$(sed -n 's/^arm=\([0-9]*\) .*$/\1/p' "$dir/state/successor-ran")
  kill -0 "$successor" 2>/dev/null || fail "the handling successor did not outlive the hook's rewake"
  rm -f "$dir/state/successor-park"
  i=0
  while kill -0 "$successor" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "the successor start must not change the single wake banner: $out"
  assert_not_contains "$out" "did not confirm" "a confirmed successor adds nothing to the rewake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  pass "auto-arm: an attached cycle's end starts a handling successor named after the closed arm before the rewake"
}

test_unconfirmed_handling_successor_still_rewakes() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/successor-unconfirmed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-fail"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a failed handling successor must never withhold the delivered wake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must still carry the delivered reason"
  assert_contains "$out" "did not confirm a live watcher" "the rewake must say this turn runs uncovered"
  assert_contains "$out" "watcher: FAILED - no live watcher with a fresh beacon" "the rewake must carry the successor's own failure line"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] || fail "the failed successor must not be retried inside the rewake path"
  pass "auto-arm: an unconfirmed handling successor is reported in the rewake instead of blocking it"
}

test_failed_close_rewakes_with_failure_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/failed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a typed watcher failure must rewake as an alarm"
  assert_contains "$out" "automatic supervision mechanism is broken" "failure rewake must describe the automatic mechanism failure"
  assert_contains "$out" "watcher: FAILED" "failure rewake must carry the arm's typed failure"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "failure rewake must not create a manual arm loop"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "failure must exhaust exactly two bounded arm attempts"
  pass "auto-arm: bounded failure verification emits one automatic-mechanism alarm"
}

test_failed_cycles_notify_once_and_keep_retrying() {
  local dir out1 out2 status1 status2
  dir=$(make_primary_dir "$TMP_ROOT/failed-dedup")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  expect_code 2 "$status1" "the first exhausted failure must notify"
  expect_code 2 "$status2" "a consecutive exhausted failure must force another Stop-owned retry"
  [ -n "$out1" ] || fail "the first exhausted failure did not notify"
  assert_contains "$out2" "suppressed continuation" "a suppressed continuation did not carry its one-line reason: $out2"
  assert_not_contains "$out2" "automatic supervision mechanism is broken" "consecutive exhausted failure repeated the operator notice: $out2"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "each cycle must retain bounded automatic retries"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "failure episode marker was not recorded"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "second failure must record failed-suppressed"
  pass "auto-arm: consecutive failures keep Stop-owned retry without repeating notice"
}

test_failure_notice_marker_write_refuses_delivery_and_retries() {
  local dir marker out1 out2 out3 status1 status2 status3 gen1 delivered
  dir=$(make_primary_dir "$TMP_ROOT/failed-marker-refusal")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  marker="$dir/state/.claude-autoarm-failure-notified"
  ln -s "$dir/state/missing/notice" "$marker"

  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  expect_code 0 "$status1" "an unrecordable failure notice must refuse delivery"
  [ -L "$marker" ] || fail "the failed marker write unexpectedly replaced its dangling symlink"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "the refused generation must leave its terminal ledger outcome"
  gen1=$(epoch_field "$dir" epoch)

  rm -f "$marker"
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  out3=$(run_autoarm "$dir" 2>/dev/null); status3=$?
  expect_code 2 "$status2" "a successor must retry and deliver after the marker path is restored"
  expect_code 2 "$status3" "a later failure must retain the Stop-owned retry"
  [ "$(epoch_field "$dir" epoch)" -gt "$gen1" ] || fail "the successor did not supersede the refused terminal entry"
  assert_present "$marker" "the successful successor did not record the failure notice"
  assert_contains "$out2" "automatic supervision mechanism is broken" "the successful successor did not deliver the failure notice"
  assert_contains "$out3" "suppressed continuation" "a suppressed continuation did not carry its one-line reason: $out3"
  assert_not_contains "$out3" "automatic supervision mechanism is broken" "the firing after the successful marker commit repeated the notice: $out3"
  delivered=$(printf '%s\n%s\n' "$out2" "$out3" | grep -c 'automatic supervision mechanism is broken' || true)
  [ "$delivered" -eq 1 ] || fail "the restored episode delivered $delivered failure notices instead of one"
  pass "auto-arm: marker-write refusal defers delivery until one successor commits the notice"
}

test_unverified_clean_close_exhausts_retries() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/clean")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" clean
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a non-actionable close without a healthy watcher must fail closed"
  assert_contains "$out" "automatic supervision mechanism is broken" "unverified close must report automatic failure"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "unverified close must exhaust exactly two bounded attempts"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  pass "auto-arm: unverified clean close exhausts retries and fails closed"
}

test_silent_arm_exit_has_bounded_backoff() {
  local dir out status started elapsed
  dir=$(make_primary_dir "$TMP_ROOT/silent-exit")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" clean
  # No status line at all, including the misleading attached line in clean.
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
exit 0
SH
  started=$SECONDS
  out=$(FM_CLAUDE_AUTOARM_ATTEMPTS=3 run_autoarm "$dir" 2>/dev/null); status=$?
  elapsed=$((SECONDS - started))
  expect_code 2 "$status" "silent arm death must request recovery"
  assert_contains "$out" "3 bounded attempts" "silent death did not exhaust the configured budget"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 3 ] || fail "silent death escaped its attempt bound"
  [ "$elapsed" -ge 3 ] || fail "retries skipped their backoff"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "silent death left an arming epoch"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "silent death left no durable failure episode"
  pass "auto-arm: silent child exit records failure after bounded backoff"
}

test_unexpected_hook_exit_recovers_owned_generation() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/unexpected-exit")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  # The supported sourced config boundary exits the shell after it claimed its
  # generation, before ordinary arm-result translation can run.
  printf 'exit 0\n' > "$dir/config/x-mode.env"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "unexpected hook exit must run failure recovery"
  assert_contains "$out" "2 bounded attempts" "EXIT recovery lost the attempt budget"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 1 ] || fail "EXIT recovery retried the aborted first attempt without charging it"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "unexpected hook exit stranded arming"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "unexpected exit recorded no failure episode"
  pass "auto-arm: unexpected hook exit retries and records the ordinary failure"
}

test_exit_recovery_attaches_to_healthy_watcher() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/exit-healthy")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'exit 0\n' > "$dir/config/x-mode.env"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "healthy EXIT recovery must attach and deliver the wake"
  assert_contains "$out" "fixture peer cycle ended" "attached wake was abandoned"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 1 ] || fail "EXIT recovery exceeded its remaining attempt budget"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "healthy EXIT recovery did not deliver its wake"
  pass "auto-arm: EXIT recovery follows a healthy watcher and delivers its wake"
}

test_healthy_watcher_is_attached_and_delivers_wake() {
  local timing=$1 dir fakebin real_sleep hook watcher i status out
  dir=$(make_primary_dir "$TMP_ROOT/$timing-watcher")
  [ "$timing" != already ] || touch "$dir/wait-for-watcher"
  # Real arm and watcher, with all production dependencies in this private home.
  cp -R "$ROOT/bin/." "$dir/bin/"
  mv "$dir/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  : > "$dir/state/task.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  fakebin=$(fm_fakebin "$dir/tools")
  real_sleep=$(command -v sleep)
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$fakebin/sleep" <<SH
#!/usr/bin/env bash
if [ "\${FM_TEST_LATE_HOME:-}" = "$dir" ] && [ "\${1:-}" = 1 ] && [ ! -e "$dir/continue" ]; then
  : > "$dir/backoff"
  for _ in \$(seq 1 300); do
    [ -e "$dir/continue" ] && break
    "$real_sleep" 0.1
  done
fi
exec "$real_sleep" "\$@"
SH
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'watcher: started pid=%s\n' "$$"
  exit 0
fi
if [ ! -e "$FM_HOME/first-arm" ]; then
  : > "$FM_HOME/first-arm"
  if [ -e "$FM_HOME/wait-for-watcher" ]; then
    for _ in $(seq 1 200); do
      [ -e "$FM_HOME/first-arm-release" ] && break
      sleep 0.1
    done
  fi
  exit 0
fi
"$FM_HOME/bin/fm-watch-arm-real.sh" > "$FM_HOME/attached.log" 2>&1
rc=$?
cat "$FM_HOME/attached.log"
exit "$rc"
SH
  chmod +x "$fakebin/sleep" "$fakebin/tmux" "$dir/bin/fm-watch-arm.sh"
  PATH="$fakebin:$PATH" FM_TEST_LATE_HOME="$dir" run_autoarm_bg "$dir" "$dir/hook.out"
  hook=$RUN_AUTOARM_BG_PID
  watcher=
  trap 'kill "$hook" ${watcher:+"$watcher"} 2>/dev/null || true; fm_test_cleanup' EXIT
  if [ "$timing" = already ]; then
    for i in $(seq 1 100); do [ -e "$dir/first-arm" ] && break; sleep 0.1; done
    assert_present "$dir/first-arm" "initial arm did not start"
  else
    for i in $(seq 1 100); do [ -e "$dir/backoff" ] && break; sleep 0.1; done
    assert_present "$dir/backoff" "hook did not reach backoff after the arm died"
  fi
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$dir/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  watcher=$!
  for i in $(seq 1 200); do [ -e "$dir/state/.last-watcher-beat" ] && break; sleep 0.1; done
  FM_HOME="$dir" bash -c '. "$1"; fm_watcher_healthy "$2" "$3" 300 "$4"' _ \
    "$dir/bin/fm-wake-lib.sh" "$dir/state" "$dir/bin/fm-watch.sh" "$dir" \
    || fail "late watcher was not identity-verified healthy during backoff"
  touch "$dir/first-arm-release"
  for i in $(seq 1 100); do [ -e "$dir/backoff" ] && break; sleep 0.1; done
  assert_present "$dir/backoff" "healthy watcher caused the hook to abandon attachment"
  touch "$dir/continue"
  for i in $(seq 1 200); do
    grep -q "watcher: attached pid=$watcher" "$dir/attached.log" 2>/dev/null && break
    sleep 0.1
  done
  assert_contains "$(cat "$dir/attached.log" 2>/dev/null)" "watcher: attached pid=$watcher" "retry did not attach to the late watcher"
  [ "$(cat "$dir/state/.watch.lock/pid")" = "$watcher" ] || fail "retry replaced the healthy watcher"
  printf 'done: late watcher delivered\n' > "$dir/state/task.status"
  for i in $(seq 1 200); do kill -0 "$hook" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$hook" 2>/dev/null && fail "attached watcher did not wake the hook"
  status=0; wait "$hook" || status=$?
  wait "$watcher" 2>/dev/null || true
  trap fm_test_cleanup EXIT
  out=$(cat "$dir/hook.out")
  expect_code 2 "$status" "late watcher's actionable wake must become a continuation"
  assert_contains "$out" "signal: $dir/state/task.status" "late watcher wake was not translated"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "late watcher wake was not committed"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "attachment delivery left the failure episode"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "attachment delivery left the attended alarm"
  pass "auto-arm: $timing healthy watcher is attached without replacement and its wake is delivered"
}

test_post_alarm_actionable_close_is_suppressed() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/post-alarm-actionable")
  : > "$dir/state/task.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable result after attended fail-open must not continue"
  assert_contains "$out" "suppressed continuation" "a suppressed post-alarm result did not carry its one-line reason: $out"
  assert_not_contains "$out" "automatic supervision mechanism is broken" "post-alarm result repeated the operator notice: $out"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "post-alarm actionable result cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "post-alarm actionable result cleared the attended alarm"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "post-alarm actionable result must record failed-suppressed"
  pass "auto-arm: post-alarm actionable outcomes cannot continue or reset failure state"
}

test_verified_attachment_wake_resets_episode() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/benign-live")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" recovered-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for benign close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a recovered attachment must deliver its wake"
  expect_code 2 "$status2" "the next Stop-owned cycle must deliver its new wake"
  assert_contains "$out" "signal: recovered watcher wake" "recovery abandoned its wake"
  assert_contains "$out2" "signal: recovered watcher wake" "next cycle abandoned its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "recovered attachment did not commit rewake"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 3 ] || fail "recovery must retry once before the next Stop-owned cycle"
  [ ! -e "$dir/state/.turnend-claude-blocks" ] || fail "recovered attachment must clear the prior block budget"
  [ ! -e "$dir/state/.claude-autoarm-failure-notified" ] || fail "recovered attachment must not leave a failure-notice marker"
  [ ! -e "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "recovered attachment must not leave an attended-alarm marker"
  pass "auto-arm: verified attachment delivery resets the episode and preserves later wakes"
}

test_positive_recovery_budget_contention_preserves_episode() {
  local dir out status pid identity holder
  dir=$(make_primary_dir "$TMP_ROOT/recovery-budget-contention")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" recovered-live
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for recovery contention"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a healthy auto-arm must continue when the episode reset lock is busy"
  assert_contains "$out" "suppressed continuation" "a reset-refused suppressed continuation did not carry its one-line reason: $out"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "recovery contention must not record ordinary clean recovery"
  assert_present "$dir/state/.turnend-claude-blocks" "recovery contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "recovery contention partially cleared the failure notice"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -f "$dir/state/recovery-attempted"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a later recovered attachment must reset the episode and deliver"
  assert_contains "$out" "signal: recovered watcher wake" "reset retry abandoned wake delivery"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful retry left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful retry left the failure notice"
  pass "auto-arm: budget contention preserves the episode and forces a reset retry"
}

test_owner_mutex_contention_preserves_failure_episode_reset() {
  local dir out hook_pid status watcher watcher_id holder i
  dir=$(make_primary_dir "$TMP_ROOT/reset-owner-contention")
  : > "$dir/state/task.meta"
  : > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" reset-boundary
  sleep 60 &
  watcher=$!
  watcher_id=$(watcher_identity "$dir" "$watcher") || fail "could not identify reset-contention watcher"
  record_watcher_lock "$dir" "$watcher" "$watcher_id"
  touch "$dir/state/.last-watcher-beat"
  out="$dir/state/hook.out"
  run_autoarm_bg "$dir" "$out"
  hook_pid=$RUN_AUTOARM_BG_PID
  # Reaching the boundary is hook startup, which slows with host contention:
  # stop on the arm handshake or the hook's own exit, and keep the generous
  # finite bound for a hook that stalls before the boundary.
  i=0
  while [ ! -e "$dir/state/arm-waiting" ]; do
    case "$(ps -p "$hook_pid" -o stat= 2>/dev/null || true)" in
      ''|Z*)
        [ ! -e "$dir/state/arm-waiting" ] || break
        wait "$hook_pid"; status=$?
        fail "healthy owner exited with status $status before the reset boundary: $(cat "$out")"
        ;;
    esac
    [ "$i" -lt 600 ] || fail "healthy owner never reached the reset boundary"
    sleep 0.05
    i=$((i + 1))
  done
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$holder" > "$dir/state/.claude-autoarm.lock/pid"
  : > "$dir/state/arm-release"
  wait "$hook_pid"; status=$?
  expect_code 0 "$status" "owner-mutex contention at reset must close quietly"
  [ ! -s "$out" ] || fail "owner-mutex contention at reset produced output: $(cat "$out")"
  assert_present "$dir/state/.turnend-claude-blocks" "contended reset deleted the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "contended reset deleted the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "contended reset deleted the attended alarm"
  kill "$holder" "$watcher" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  rm -rf "$dir/state/.claude-autoarm.lock"
  pass "auto-arm: owner-mutex contention preserves successor episode state"
}

test_arms_for_x_mode_poll_need_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/x-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/x-watch.check.sh"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an X-mode relay poll need must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the X-mode poll need"
  pass "auto-arm: X-mode poll need arms the cycle even with no tasks in flight"
}

test_arms_for_registered_custom_check_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/check-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/issue-comments.check.sh"
  chmod 700 "$dir/state/issue-comments.check.sh"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" issue-comments >/dev/null \
    || fail "fm-check-register.sh could not register the custom check"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a registered custom check must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the registered custom check"
  pass "auto-arm: a registered custom check arms the cycle even with no tasks in flight"
}

test_single_flight_admits_exactly_one_owner() {
  local dir rc1 rc2 count
  dir=$(make_primary_dir "$TMP_ROOT/single-flight")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" slow-actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err1" &
    p1=$!
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err2" &
    p2=$!
    wait "$p1"; echo $? > "$FM_HOME/state/rc1"
    wait "$p2"; echo $? > "$FM_HOME/state/rc2"
  '
  rc1=$(cat "$dir/state/rc1")
  rc2=$(cat "$dir/state/rc2")
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "concurrent firings must foreground exactly one arm, saw $count"
  { [ "$rc1" = 2 ] && [ "$rc2" = 0 ]; } || { [ "$rc1" = 0 ] && [ "$rc2" = 2 ]; } \
    || fail "exactly one firing must translate the close (rc 2) and the other must no-op (rc 0), got rc1=$rc1 rc2=$rc2"
  pass "auto-arm: concurrent firings admit one owner and one rewake translation"
}

# Claude terminates the complete async hook process tree when the declared hook
# timeout expires. The hook owner must turn that TERM into the same durable,
# rewake-triggering failure handoff as any other exhausted arm failure; leaving
# the generation at `arming` cannot recover without a later manual turn.
test_term_mid_arm_commits_failure_and_rewakes() {
  local dir out hook_pid i status=0
  dir=$(make_primary_dir "$TMP_ROOT/term-mid-arm")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" blocking-actionable
  out="$dir/state/autoarm.out"
  run_autoarm_bg "$dir" "$out"

  hook_pid=
  i=0
  while [ "$i" -lt 100 ]; do
    hook_pid=$(epoch_field "$dir" owner_pid)
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
    sleep 0.02
    i=$((i + 1))
  done
  [ -n "$hook_pid" ] || fail "auto-arm did not publish its generation owner before TERM"
  [ -e "$dir/state/arm-ran" ] || fail "auto-arm did not enter the foreground arm before TERM"

  kill -TERM "$hook_pid" 2>/dev/null || fail "could not TERM the foreground auto-arm owner"
  wait "$RUN_AUTOARM_BG_PID" || status=$?

  expect_code 2 "$status" "TERM mid-arm must preserve Claude's rewake-triggering hook exit"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "TERM mid-arm left no durable failure marker"
  [ "$(epoch_outcome "$dir")" = failed ] \
    || fail "TERM mid-arm left a nonterminal ledger outcome: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  assert_contains "$(cat "$out")" "firstmate watcher auto-arm INTERRUPTED" \
    "TERM mid-arm omitted the rewake failure banner"
  pass "auto-arm: TERM mid-arm commits a durable failure and exits 2 for rewake"
}

# Session teardown can signal the hook before its harness dies. The replacement
# must retire that notice rather than spend its own first real failure silently.
test_replacement_retires_interrupted_session_episode() {
  local signal dir out hook_pid i status replacement
  for signal in HUP TERM INT; do
    dir=$(make_primary_dir "$TMP_ROOT/replaced-$signal")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" blocking-actionable
    out="$dir/state/interrupted.out"
    run_autoarm_bg "$dir" "$out" sess-producing
    hook_pid=
    i=0
    while [ "$i" -lt 100 ]; do
      hook_pid=$(epoch_field "$dir" owner_pid)
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
      sleep 0.02
      i=$((i + 1))
    done
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$signal hook did not park"
    kill -"$signal" "$hook_pid" || fail "could not signal $signal hook"
    status=0
    wait "$RUN_AUTOARM_BG_PID" || status=$?
    expect_code 2 "$status" "$signal in a live session must retain timeout recovery"
    assert_contains "$(cat "$out")" 'auto-arm INTERRUPTED' "$signal omitted its current-session notice"
    assert_present "$dir/state/.claude-autoarm-failure-notified" "$signal lost its durable notice"
    assert_contains "$(cat "$dir/state/.claude-autoarm-failure-notified")" 'session_id=sess-producing' \
      "$signal did not bind its notice to the recorded session id"

    write_arm_fixture "$dir" actionable
    replacement=$(printf '%s\n' '{"session_id":"replacement"}' \
      | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
          printf "%s\n" "$$" > "$FM_HOME/state/.lock"
          "$FM_HOME/bin/fm-claude-stop-autoarm.sh"; rc=$?
          . "$FM_HOME/bin/fm-wake-lib.sh"
          fm_autoarm_midturn_healthy "$FM_HOME/state" || exit 11
          exit "$rc"
        ' 2>&1); status=$?
    expect_code 2 "$status" "$signal replacement inherited a phantom mid-turn failure"
    assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal replacement retained the old notice"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$signal replacement retained the old failure"

    # Its first real failure must still notify and retain bounded retries.
    write_arm_fixture "$dir" failed
    replacement=$(run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 2 "$status" "$signal replacement must report its real failure"
    assert_contains "$replacement" 'automatic supervision mechanism is broken' \
      "$signal replacement inherited the previous session's consumed notice"
    [ "$(epoch_outcome "$dir")" = failed ] || fail "$signal replacement suppressed its first failure"
    [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "$signal replacement lost bounded retries"
  done
  pass "auto-arm: HUP, TERM and INT episodes do not consume the replacement session's notice"
}

# An interrupted failure belongs to the session, including when fm-lock moves
# its live anchor to the current model process within that same session.
test_same_session_lock_move_preserves_interrupted_episode() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/interrupted-lock-move")
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    export CLAUDE_CODE_SESSION_ID=sess-moving CLAUDE_PID=$$
    . "$FM_HOME/bin/fm-wake-lib.sh"
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    "$FAKE_CLAUDE" -c "while :; do sleep 1; done" &
    holder=$!
    trap '\''kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null'\'' EXIT
    printf "%s\n" "$holder" > "$FM_HOME/state/.lock"
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    fm_autoarm_claim_next "$FM_HOME/state" || exit 90
    identity=$(fm_session_pid_identity "$holder") || exit 91
    fm_autoarm_write_owned "$FM_HOME/state" "$FM_AUTOARM_MY_GEN" failed \
      "$FM_HOME/state/.claude-autoarm-failure-notified" "" "" "$identity" "$CLAUDE_CODE_SESSION_ID" || exit 92
    printf "alarmed\n" > "$FM_HOME/state/.claude-autoarm-failure-alarmed"
    printf "2\n" > "$FM_HOME/state/.turnend-claude-blocks"
    "$FAKE_CLAUDE" -c '\''
      export CLAUDE_PID=$$
      old_pid=$(cat "$FM_HOME/state/.lock")
      "$FM_HOME/bin/fm-lock.sh" || exit 93
      [ "$(cat "$FM_HOME/state/.lock")" = "$$" ] || exit 94
      [ "$old_pid" != "$$" ] || exit 95
      . "$FM_HOME/bin/fm-wake-lib.sh"
      fm_autoarm_claim_next "$FM_HOME/state" || exit 96
      [ -e "$FM_HOME/state/.claude-autoarm-failure-notified" ] || exit 11
      [ "$(cat "$FM_HOME/state/.claude-autoarm-failure-alarmed")" = alarmed ] || exit 12
      [ "$(cat "$FM_HOME/state/.turnend-claude-blocks")" = 2 ] || exit 13
    '\''
  ' > "$dir/state/probe.out" 2>&1 || status=$?
  expect_code 0 "$status" "ci-1: verified same-session lock move must preserve the interrupted notice, alarm and budget"
  pass "auto-arm: verified same-session lock moves preserve the interrupted episode"
}

# Model the Windows identity collision: the same process identity answers for
# a replacement, but the lock sidecar and trusted session id name a new session.
test_reused_identity_with_new_session_retires_interrupted_episode() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/interrupted-reused-identity")
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    export CLAUDE_CODE_SESSION_ID=sess-old CLAUDE_PID=$$
    . "$FM_HOME/bin/fm-wake-lib.sh"
    . "$FM_HOME/bin/fm-session-lock-lib.sh"
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    fm_autoarm_claim_next "$FM_HOME/state" || exit 90
    identity=$(fm_session_pid_identity "$$") || exit 91
    fm_autoarm_write_owned "$FM_HOME/state" "$FM_AUTOARM_MY_GEN" failed \
      "$FM_HOME/state/.claude-autoarm-failure-notified" "" "" "$identity" "$CLAUDE_CODE_SESSION_ID" || exit 92
    printf "alarmed\n" > "$FM_HOME/state/.claude-autoarm-failure-alarmed"
    printf "2\n" > "$FM_HOME/state/.turnend-claude-blocks"
    export CLAUDE_CODE_SESSION_ID=sess-replacement
    printf "%s\n" "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
    [ "$identity" = "$(fm_session_pid_identity "$$")" ] || exit 93
    fm_autoarm_claim_next "$FM_HOME/state" || exit 94
    [ ! -e "$FM_HOME/state/.claude-autoarm-failure-notified" ] || exit 11
    [ ! -e "$FM_HOME/state/.claude-autoarm-failure-alarmed" ] || exit 12
    [ ! -e "$FM_HOME/state/.turnend-claude-blocks" ] || exit 13
  ' > "$dir/state/probe.out" 2>&1 || status=$?
  expect_code 0 "$status" "ci-2: replacement session with an identical process identity must retire the old interrupted episode"
  pass "auto-arm: a new session id retires an interrupted episode despite process identity reuse"
}

test_missing_lock_interruption_is_silent() {
  local signal dir out hook_pid i status
  for signal in HUP TERM INT; do
    dir=$(make_primary_dir "$TMP_ROOT/ended-$signal")
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" blocking-actionable
    out="$dir/state/interrupted.out"
    run_autoarm_bg "$dir" "$out"
    hook_pid=
    for i in $(seq 1 100); do
      hook_pid=$(epoch_field "$dir" owner_pid)
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
      sleep 0.02
    done
    [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$signal hook did not park before lock loss"
    mv "$dir/state/.lock" "$dir/state/retired-lock"
    kill -"$signal" "$hook_pid" || fail "could not signal ended $signal hook"
    status=0
    wait "$RUN_AUTOARM_BG_PID" || status=$?
    expect_code 0 "$status" "$signal after lock loss must exit silently"
    [ ! -s "$out" ] || fail "$signal after lock loss produced output: $(cat "$out")"
    [ "$(epoch_outcome "$dir")" = session-ended ] || fail "$signal after lock loss left a nonterminal session"
    assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal after lock loss consumed a notice"
    assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$signal after lock loss created an alarm"
  done
  pass "auto-arm: HUP, TERM and INT after lock loss close silently as session-ended"
}

# Exercise both sides of the session proof in the real signal handler and its
# owned notice commit, while the process identities remain live and inspectable.
test_signal_session_identity_proof() {
  local mode signal dir out hook_pid i status
  for mode in reanchor replacement-id; do
    for signal in HUP TERM INT; do
      dir=$(make_primary_dir "$TMP_ROOT/signal-$mode-$signal")
      : > "$dir/state/task.meta"
      write_arm_fixture "$dir" blocking-actionable
      out="$dir/state/interrupted.out"
      run_autoarm_bg "$dir" "$out" sess-signal
      hook_pid=
      for i in $(seq 1 100); do
        hook_pid=$(epoch_field "$dir" owner_pid)
        [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] && break
        sleep 0.02
      done
      [ -n "$hook_pid" ] && [ -e "$dir/state/arm-ran" ] || fail "$mode $signal hook did not park"
      if [ "$mode" = reanchor ]; then
        FM_HOME="$dir" "$FAKE_CLAUDE" -c '
          export CLAUDE_CODE_SESSION_ID=sess-signal CLAUDE_PID=$$
          old=$(cat "$FM_HOME/state/.lock")
          "$FM_HOME/bin/fm-lock.sh" || exit 90
          [ "$(cat "$FM_HOME/state/.lock")" = "$$" ] && [ "$old" != "$$" ] || exit 91
          kill -"$2" "$1" || exit 92
          for _ in $(seq 1 500); do
            kill -0 "$1" 2>/dev/null || exit 0
            sleep 0.02
          done
          exit 93
        ' _ "$hook_pid" "$signal" > "$dir/state/reanchor.out" 2>&1 \
          || fail "$signal could not hold a verified same-session re-anchor"
      else
        # Keep the lock pid and its identity unchanged, varying only the
        # independently recorded session id, as on Windows process-number reuse.
        printf 'sess-replacement\n' > "$dir/state/.lock-session"
        kill -"$signal" "$hook_pid" || fail "could not signal replacement-id $signal hook"
      fi
      status=0
      wait "$RUN_AUTOARM_BG_PID" || status=$?
      if [ "$mode" = reanchor ]; then
        expect_code 2 "$status" "$signal after verified same-session re-anchor must retain timeout recovery"
        assert_contains "$(cat "$out")" 'auto-arm INTERRUPTED' "$signal re-anchor lost its failure notice"
        assert_contains "$(cat "$dir/state/.claude-autoarm-failure-notified")" 'session_id=sess-signal' \
          "$signal re-anchor lost its recorded session id"
        [ "$(epoch_outcome "$dir")" = failed ] || fail "$signal re-anchor did not commit its failure"
      else
        expect_code 0 "$status" "$signal after session-id replacement must close silently"
        [ ! -s "$out" ] || fail "$signal after session-id replacement produced output"
        [ "$(epoch_outcome "$dir")" = session-ended ] || fail "$signal session-id replacement did not end its session"
        assert_absent "$dir/state/.claude-autoarm-failure-notified" "$signal replacement consumed a notice"
        assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$signal replacement created an alarm"
      fi
    done
  done
  pass "auto-arm: all interruption signals preserve verified re-anchors and reject replacement session ids"
}

# --- abandoned single-flight claim recovery (legacy shim) ----------------------
# The 2026-08-14 lapse: one cycle armed, beat its beacon, delivered a single
# rewake, and exited, leaving its owner lock behind with a live pid. The single
# flight gate then turned every later firing into exit 0, so with two tasks in
# flight and a beacon 40 minutes cold nothing re-armed and both workers' reports
# sat unread until an operator drained the queue by hand. The lock alone is not
# enough to prove that: the ledger naming that same pid with a finished outcome,
# or a recorded pid-identity the live pid no longer matches, is what distinguishes
# an abandoned claim from one still deciding.
#
# These fixtures fabricate the LOCK-HOLDING claim shape a pre-generation build
# leaves behind, so this section pins the legacy shim: a live legacy owner
# still defers the gate, and an abandoned one is reclaimed once so the home
# re-arms - with an identity-verified live owner retired via TERM first, and
# an identityless one reclaimed without any signalling. The generation-claim
# section below pins the current contract.

# Fabricate a held owner lock: <dir> <pid> <role>. Plain-dir shape on purpose -
# the hook must reclaim whatever a crashed or blocked owner left behind.
record_autoarm_owner() {
  local dir=$1 pid=$2 role=${3:-autoarm}
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf '%s\n' "$role" > "$dir/state/.claude-autoarm.lock/role"
}

# Record the pid-identity a claim leaves inside its own lock: <dir> <pid>. The
# claim writes the identity of the process that took the lock, so passing a pid
# OTHER than the lock's own reproduces pid reuse - the recorded claimant is gone
# and an unrelated live process now answers to its number.
record_autoarm_owner_identity() {
  local dir=$1 pid=$2 identity
  identity=$(fm_test_pid_identity "$pid") || return 1
  [ -n "$identity" ] || return 1
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
}

# <dir> <epoch-seq> <owner-pid> <outcome>, aged well past any freshness window.
record_autoarm_epoch() {
  local dir=$1 seq=$2 owner=$3 outcome=$4
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n' "$seq" "$owner" "$outcome" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

epoch_field() {
  local dir=$1 field=$2
  sed -n "s/^.*[[:space:]]\{0,1\}$field=\([A-Za-z0-9_-]*\).*\$/\1/p" \
    "$dir/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_abandoned_owner_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "an identityless abandoned owner must be reclaimed without being signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose ledger outcome is already terminal must be reclaimed, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "abandoned claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "reclaimed ledger still names the abandoned owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: an abandoned owner claim is reclaimed so a lapsed cycle re-arms"
}

# An interrupted reclaim leaves the abandoned-claim mutex linked to a dead
# owner. The next reclaim must reap it directly, never by nesting another
# .steal.steal mutex around it.
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting() {
  local dir out status pid holder lnbin lnlog i
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim-dead-steal")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    fm_lock_try_create "$2" || exit 7
    exec sleep 30
  ' _ "$dir/bin/fm-wake-lib.sh" "$dir/state/.claude-autoarm.lock.steal" >/dev/null 2>&1 &
  holder=$!
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$dir/state/.claude-autoarm.lock.steal/pid" ]; do
    sleep 0.02
    i=$((i + 1))
  done
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_present "$dir/state/.claude-autoarm.lock.steal" "fixture did not leave a dead-owner steal mutex"
  lnbin="$dir/lnbin"
  lnlog="$dir/ln.log"
  mkdir -p "$lnbin"
  cat > "$lnbin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
printf '%s\n' "$last" >> "$FM_TEST_LN_LOG"
exec /bin/ln "$@"
SH
  chmod +x "$lnbin/ln"
  : > "$lnlog"
  out=$(PATH="$lnbin:$PATH" FM_TEST_LN_LOG="$lnlog" run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a dead-owner steal mutex must not keep an abandoned claim unrecoverable"
  [ -e "$dir/state/arm-ran" ] || fail "dead-owner steal mutex left the home unarmed with work in flight"
  ! grep -q '\.steal\.steal$' "$lnlog" \
    || fail "reclaiming past a dead steal owner created a nested steal marker: $(tr '\n' ' ' < "$lnlog")"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left the dead steal mutex behind"
  pass "auto-arm: an abandoned-claim reclaim reaps a dead steal mutex without nesting"
}

test_arming_claim_with_fresh_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # An owner foregrounds the arm for the whole watcher cycle, so an old "arming"
  # entry is still in progress while its watcher keeps beating the beacon.
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a legacy claim still arming under a fresh beacon must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an arming claim lost its owner lock"
  pass "auto-arm: a legacy owner still arming is never reclaimed while its watcher keeps beating"
}

# The other legitimate legacy arming shape: a claim that JUST started arming
# after a real lapse, so the beacon is long stale but the entry is fresh. The
# arm's bounded startup window must never be stolen out from under it.
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/fresh-arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=%s\n' "$pid" "$(date +%s)" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a freshly arming legacy claim must keep the single-flight gate closed even after a long lapse"
  [ -z "$out" ] || fail "deferring to a fresh arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a fresh arming claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a fresh arming claim lost its owner lock"
  pass "auto-arm: a fresh legacy arming claim is never reclaimed while its startup window is still open"
}

test_claim_not_named_by_the_ledger_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/unnamed-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # A fresh claimant holds the lock before it writes "arming", so until it does
  # the ledger still names the PREVIOUS owner. Requiring the two pids to match is
  # what keeps that window from being mistaken for abandonment.
  record_autoarm_epoch "$dir" 464 999 rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live claim the ledger does not name is unproven and must be left alone"
  [ -z "$out" ] || fail "deferring to an unnamed claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a claim the ledger does not name was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "an unproven claim lost its owner lock"
  pass "auto-arm: a live claim the ledger does not name is never reclaimed"
}

# The same unrecoverable lapse, reached where the ledger cannot prove it: a session
# teardown kills the claim's whole process group before it records any outcome, so
# the entry still reads "arming" while the recorded pid is later handed to an
# unrelated live process. Only the identity the claim recorded inside its own lock
# separates that from a real arm in progress, so keep the beacon fresh here: this
# case must reclaim on the identity leg alone, not the stuck-arming leg. The
# reclaim must not signal the unrelated live process that inherited the number.
test_pid_reused_arming_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-arming")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live process inheriting the number must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must be reclaimed, arming entry or not"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: a claim whose pid was reused is reclaimed even while its ledger entry still reads arming"
}

# The other ledger-blind shape: no ledger at all (a fresh or hand-cleared home)
# plus a reused pid. Without the recorded identity nothing proves abandonment, so
# every later firing exits at the lock and the home never re-arms.
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-no-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  assert_absent "$dir/state/.claude-autoarm-epoch" "this case must start with no ledger at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a reused-pid claim with no ledger to consult must still be reclaimed"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim with no ledger left the home unarmed"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  pass "auto-arm: a reused-pid claim is reclaimed even with no ledger entry to prove it"
}

# The negative control for the identity leg: a claim whose recorded identity still
# matches the process holding the lock is genuinely in flight, so an arm that has
# legitimately been running for hours - its watcher beating the whole time - must
# keep the single-flight gate closed.
test_identity_matched_arming_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/identity-matched-arming")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "an identity-matched claim still arming must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an identity-matched arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an identity-matched arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an identity-matched arming claim lost its owner lock"
  pass "auto-arm: an identity-matched owner still arming is never reclaimed"
}

test_terminal_check_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/terminal-check-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  # The synchronous guard takes the same lock under its own role while it decides
  # the attended fail-open. Reclaiming that would race the guard's own decision.
  record_autoarm_owner "$dir" "$pid" terminal-check
  record_autoarm_epoch "$dir" 464 "$pid" failed-suppressed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the guard's own terminal-check claim must never be reclaimed by the arm hook"
  [ -z "$out" ] || fail "deferring to a terminal-check claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a terminal-check claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a terminal-check claim lost its owner lock"
  pass "auto-arm: the guard's terminal-check claim is never reclaimed"
}

# A proven-stuck legacy owner that is still ALIVE and identity-verified is
# retired with TERM before its lock is removed, because old-build code cannot
# re-check generations and would otherwise resume and act after supersession.
test_stuck_live_legacy_owner_is_retired_and_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a proven-stuck identity-verified live legacy owner must be retired and reclaimed"
  kill -0 "$pid" 2>/dev/null && fail "the stuck legacy owner was reclaimed without being retired"
  wait "$pid" 2>/dev/null || true
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the legacy owner lock behind"
  pass "auto-arm: a stuck live legacy owner is retired via TERM and its lock reclaimed"
}

# The SIGSTOP counterfactual: a stopped legacy owner survives the bounded
# retirement wait with TERM queued, and the reclaim must proceed anyway - a
# pending TERM on the verified owner is retirement-safe because delivery
# precedes any further user code when the process continues.
test_stopped_legacy_owner_is_reclaimed_with_term_pending() {
  local dir out status pid i
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term-stopped")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  kill -STOP "$pid" 2>/dev/null || fail "could not stop the legacy owner fixture"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a stopped legacy owner with TERM queued must not block the reclaim forever"
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm past the stopped owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the stopped owner's lock behind"
  kill -CONT "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 40 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null && fail "the queued TERM did not retire the owner on continue"
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: a SIGSTOPped legacy owner is reclaimed with TERM pending and dies on continue"
}

# --- generation claims: optimistic single-flight and supersession --------------
# The current claim is the two-line ledger entry itself (line 1 the classic
# epoch record, line 2 the owner's MANDATORY pid-identity); no lock is held
# across arming or output. A live open claim defers every firing; a stuck,
# dead, identity-mismatched, identityless, or finished claim is superseded by
# taking the next generation; a superseded owner goes completely silent.

# Fabricate a v2 generation claim: <dir> <gen> <owner-pid> <outcome>
# <identity-pid>. The identity of <identity-pid> is recorded as line 2 (the
# claim's own pid for a matched claim, another pid to reproduce pid reuse).
record_autoarm_v2_claim() {
  local dir=$1 gen=$2 owner=$3 outcome=$4 identity_pid=$5 identity
  identity=$(fm_test_pid_identity "$identity_pid") || return 1
  [ -n "$identity" ] || return 1
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n%s\n' \
    "$gen" "$owner" "$outcome" "$identity" > "$dir/state/.claude-autoarm-epoch"
}

# A live open generation claim needs no lock to keep the gate closed: the
# ledger alone defers a concurrent firing, however old the entry, while the
# watcher keeps beating the beacon. The owner is a child of the lock-holding
# session, as a real concurrent hook is; an owner outside that session is the
# orphan case tested below.
test_open_generation_claim_defers_without_any_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/v2-open-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  : > "$dir/state/.last-watcher-beat"
  assert_absent "$dir/state/.claude-autoarm.lock" "this case must start with no owner lock at all"
  out=$(printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        sleep 60 &
        owner=$!
        identity=$(. "$FM_HOME/bin/fm-wake-lib.sh"; fm_pid_identity "$owner") || exit 97
        printf "epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n" "$owner" "$identity" \
          > "$FM_HOME/state/.claude-autoarm-epoch"
        touch -t 202001010000 "$FM_HOME/state/.claude-autoarm-epoch"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" 2>&1
        rc=$?
        kill "$owner" 2>/dev/null
        exit "$rc"
      '); status=$?
  [ "$status" -ne 97 ] || fail "could not record a v2 claim for the session-owned sleeper"
  expect_code 0 "$status" "a live open generation claim must keep the single-flight gate closed with no lock held"
  [ -z "$out" ] || fail "deferring to an open generation claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an open generation claim was superseded and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the open claim's ledger entry"
  pass "auto-arm: a live open generation claim defers concurrent firings with no lock held"
}

# The 2026-08-26 watcher flap in the generation model: a live, identity-matched
# owner whose ledger entry and watcher beacon are both older than grace is
# stuck, and the next firing supersedes it by taking the next generation.
test_stuck_generation_claim_is_superseded_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-stuck-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a beacon just as stale must be superseded, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "a stuck generation claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the superseding generation must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "superseding claim did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "superseding claim left the stuck owner on the ledger"
  assert_absent "$dir/state/.claude-autoarm.lock" "the generation claim left a lock held after finishing"
  pass "auto-arm: a hung generation owner with no watcher beat is superseded so re-arming self-heals"
}

# A session restart mid-cycle: the dying session's Stop hook armed
# a cycle and then the session exited, leaving the hook alive but orphaned - no
# parent to deliver its exit 2 to. The replacement session's first Stop must NOT
# defer to that claim: a transport-less claim is open only while its receiving
# session still answers (owner inside the lock holder's session, or the recorded
# anchor pid and identity still naming the holder), so the replacement takes the
# next generation, attaches to the same cycle, and is the hook that delivers the
# actionable close. The orphan is superseded and goes silent. Without this the
# home stays deaf until a captain turn, and the orphan's banner write into its
# dead parent's pipe leaves a stranded state/.claude-autoarm-output.* holding
# the reason line.
test_orphaned_claim_from_dead_session_is_superseded_by_replacement() {
  local dir out status orphan_pid orphan_out lock_pid dead_lock_pid i
  dir=$(make_primary_dir "$TMP_ROOT/orphaned-claim")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" gated-actionable
  orphan_out="$dir/state/orphan-out"
  # Dying session: hold the lock, fire the hook as a background child, exit
  # once the hook has claimed and armed, so the hook outlives its session.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "{\"session_id\":\"sess-dying\",\"stop_hook_active\":false}" \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/orphan-out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/state/orphan-hook-pid"
      for _ in $(seq 1 250); do [ -e "$FM_HOME/state/arm-ran" ] && break; sleep 0.02; done
    '
  # The background job pid is the supervised transport; the generation owner
  # is its forked child in its own session, so the orphan is the ledger owner.
  orphan_pid=$(epoch_field "$dir" owner_pid)
  [ -n "$orphan_pid" ] || fail "the dying session's hook did not claim the ledger: $(cat "$dir/state/.claude-autoarm-epoch")"
  kill -0 "$orphan_pid" 2>/dev/null || fail "the orphaned hook did not survive its session's exit"
  [ "$(epoch_outcome "$dir")" = arming ] || fail "the orphaned claim is not arming: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" session_pid)" = "$(sed -n 1p "$dir/state/.lock")" ] \
    || fail "the dying session's claim did not anchor its session lock pid: $(cat "$dir/state/.claude-autoarm-epoch")"
  [ -n "$(sed -n 4p "$dir/state/.claude-autoarm-epoch")" ] \
    || fail "the dying session's claim did not record its anchor identity: $(cat "$dir/state/.claude-autoarm-epoch")"

  # Replacement session: it does NOT write the lock itself. The dead session's
  # pid is still on line 1, so the hook reclaims it through the real fm-lock.sh
  # recovery path, exactly as production does, and line 1 becomes the
  # replacement's own anchor pid. The first Stop fires while the orphan's cycle
  # is still under way. Wait for it to either defer (the regression) or take the
  # next generation and arm.
  dead_lock_pid=$(sed -n 1p "$dir/state/.lock")
  printf '%s\n' '{"session_id":"sess-replacement","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$dir/state/replacement-out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
  for i in $(seq 1 250); do
    kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
    [ "$(wc -l < "$dir/state/arm-ran")" -ge 2 ] && break
    sleep 0.02
  done
  lock_pid=$(sed -n 1p "$dir/state/.lock")
  : > "$dir/state/arm-release"
  wait "$RUN_AUTOARM_BG_PID"; status=$?
  out=$(cat "$dir/state/replacement-out")
  for i in $(seq 1 250); do kill -0 "$orphan_pid" 2>/dev/null || break; sleep 0.02; done
  kill -0 "$orphan_pid" 2>/dev/null && { kill "$orphan_pid" 2>/dev/null; fail "the orphaned hook never finished after its cycle closed"; }

  expect_code 2 "$status" "the replacement session's first Stop must supersede the dead session's orphaned claim and rewake, not defer to it"
  assert_contains "$out" "firstmate watcher wake" "the replacement's rewake must carry the wake banner"
  assert_contains "$out" "signal: $dir/state/tfmut-116.turn-ended" "the replacement's rewake must carry the cycle's reason line"
  # Three arms: the orphan's foreground arm, the replacement's foreground arm,
  # and the handling successor the hook starts after its actionable close
  # (bin/fm-claude-stop-autoarm.sh owns that contract); the superseded orphan
  # starts none.
  [ "$(wc -l < "$dir/state/arm-ran")" -eq 3 ] || fail "expected the orphan's arm, the replacement's arm, and the replacement's handling successor: $(cat "$dir/state/arm-ran")"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the ledger must record the replacement's rewake, got: $(cat "$dir/state/.claude-autoarm-epoch")"
  [ "$(epoch_field "$dir" owner_pid)" != "$orphan_pid" ] || fail "the orphaned hook still owns the ledger"
  [ "$(epoch_field "$dir" session_pid)" = "$lock_pid" ] || fail "the rewake must bind the replacement session's lock pid"
  [ "$lock_pid" != "$dead_lock_pid" ] || fail "fm-lock.sh recovery left the dead session's pid on lock line 1: $lock_pid"
  ! grep -q 'firstmate watcher wake' "$orphan_out" || fail "the superseded orphan still delivered a banner: $(cat "$orphan_out")"
  [ -z "$(find "$dir/state" -maxdepth 1 -name '.claude-autoarm-output.*')" ] \
    || fail "a stranded arm output survived the cycle: $(find "$dir/state" -maxdepth 1 -name '.claude-autoarm-output.*')"
  pass "auto-arm: a dead session's orphaned claim is superseded by its replacement session"
}

# The same session restart, RESUMED: the replacement carries the dead session's
# conversation id, so the orphan's recorded anchor still describes the same
# conversation. It must still be superseded, because the resumed session holds
# the lock in a new process and the orphan's recorded anchor identity is the
# dead holder's. Reusing a conversation id must never resurrect deference to a
# hook that cannot deliver. Deferring here would leave the resumed home deaf
# for exactly the case the session binding exists to fix.
test_resumed_same_id_session_supersedes_the_orphan() {
  local dir out status orphan_pid orphan_out lock_pid dead_lock_pid i
  dir=$(make_primary_dir "$TMP_ROOT/resumed-same-id-orphan")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" gated-actionable
  orphan_out="$dir/state/orphan-out"
  export CLAUDE_CODE_SESSION_ID=sess-resumed
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      printf "%s\n" "{\"session_id\":\"sess-resumed\",\"stop_hook_active\":false}" \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/orphan-out" 2>&1 &
      printf "%s\n" "$!" > "$FM_HOME/state/orphan-hook-pid"
      for _ in $(seq 1 250); do [ -e "$FM_HOME/state/arm-ran" ] && break; sleep 0.02; done
    '
  # The background job pid is the supervised transport; the generation owner
  # is its forked child in its own session, so the orphan is the ledger owner.
  orphan_pid=$(epoch_field "$dir" owner_pid)
  [ -n "$orphan_pid" ] || fail "the dying session's hook did not claim the ledger: $(cat "$dir/state/.claude-autoarm-epoch")"
  kill -0 "$orphan_pid" 2>/dev/null || fail "the orphaned hook did not survive its session's exit"
  [ "$(epoch_outcome "$dir")" = arming ] || fail "the orphaned claim is not arming: $(epoch_outcome "$dir")"

  # Resumed session: same conversation id, new process. It does NOT write the
  # lock itself - the dead session's pid is still on line 1, so the hook reclaims
  # it through the real fm-lock.sh recovery path and line 1 becomes this
  # process's own anchor pid.
  dead_lock_pid=$(sed -n 1p "$dir/state/.lock")
  printf '%s\n' '{"session_id":"sess-resumed","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$dir/state/replacement-out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
  for i in $(seq 1 250); do
    kill -0 "$RUN_AUTOARM_BG_PID" 2>/dev/null || break
    [ "$(wc -l < "$dir/state/arm-ran")" -ge 2 ] && break
    sleep 0.02
  done
  lock_pid=$(sed -n 1p "$dir/state/.lock")
  : > "$dir/state/arm-release"
  wait "$RUN_AUTOARM_BG_PID"; status=$?
  out=$(cat "$dir/state/replacement-out")
  for i in $(seq 1 250); do kill -0 "$orphan_pid" 2>/dev/null || break; sleep 0.02; done
  kill -0 "$orphan_pid" 2>/dev/null && { kill "$orphan_pid" 2>/dev/null; fail "the orphaned hook never finished after its cycle closed"; }
  unset CLAUDE_CODE_SESSION_ID

  expect_code 2 "$status" "a resumed session sharing the dead session's id must supersede its orphaned claim and rewake, not defer to it"
  assert_contains "$out" "firstmate watcher wake" "the resumed session's rewake must carry the wake banner"
  [ "$(epoch_field "$dir" owner_pid)" != "$orphan_pid" ] || fail "the orphaned hook still owns the ledger"
  [ "$(epoch_field "$dir" session_pid)" = "$lock_pid" ] || fail "the rewake must bind the resumed session's lock pid"
  [ "$lock_pid" != "$dead_lock_pid" ] || fail "fm-lock.sh recovery left the dead session's pid on lock line 1: $lock_pid"
  ! grep -q 'firstmate watcher wake' "$orphan_out" || fail "the superseded orphan still delivered a banner: $(cat "$orphan_out")"
  pass "auto-arm: a resumed session with the dead session's id still supersedes its orphaned claim"
}

# A background session whose bridge is recycled mid-cycle loses the contiguous
# ancestry from its hook to the still-live pid on state/.lock. Its live claim
# must stay open on its recorded anchor alone - the session_pid naming the lock
# holder at claim time plus the holder's pid-identity on entry line 4 - or a
# concurrent Stop supersedes a healthy arming owner and the guard reads live
# recovery as absent. The anchor is pinned to the holder's identity: a claim
# whose anchor names another pid, one whose recorded holder identity no longer
# recomputes from the lock's holder pid (a resumed session may even reuse the
# dead holder's pid number, but never its identity), and an anchor-less
# pre-binding entry - whether or not a live holder answers - all stay closed:
# with no anchor the entry carries no session-reachability evidence of its
# own, so a live holder the owner never belonged to is a replacement.
test_recycled_bridge_claim_stays_open_on_anchor_match() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/anchor-recycled-bridge-claim")
  : > "$dir/state/.last-watcher-beat"
  # $2 selects the ledger's session_pid anchor: match (the live lock holder),
  # mismatch (another live pid), or legacy (a pre-binding entry with neither
  # field, which stays closed under a live holder for lack of reachability
  # evidence). $3 selects entry line 4: current (the lock holder's own
  # pid-identity) or reused (another live process's, modelling pid reuse).
  # The lock pid is a live sibling of the claim owner, so the descent signal
  # always fails. Lockless shapes belong to the entry-binding test below.
  probe() {
    FM_STATE_OVERRIDE="$dir/state" bash -c '
        . "$1/bin/fm-wake-lib.sh"
        sleep 60 &
        owner=$!
        sleep 60 &
        other=$!
        sleep 61 &
        predecessor=$!
        anchor=
        identity=$(fm_pid_identity "$owner") || exit 97
        if [ "$3" = current ]; then
          holder_identity=$(fm_pid_identity "$other") || exit 97
        else
          holder_identity=$(fm_pid_identity "$predecessor") || exit 97
          [ "$holder_identity" != "$(fm_pid_identity "$other")" ] || exit 95
        fi
        case "$2" in
          match) anchor=$other ;;
          mismatch) anchor=$predecessor ;;
        esac
        case "$2" in
          legacy)
            printf "epoch=470 owner_pid=%s outcome=arming updated_at=1\n%s\n" \
              "$owner" "$identity" > "$1/state/.claude-autoarm-epoch"
            ;;
          *)
            printf "epoch=470 owner_pid=%s outcome=arming updated_at=1 session_pid=%s\n%s\n\n%s\n" \
              "$owner" "$anchor" "$identity" "$holder_identity" > "$1/state/.claude-autoarm-epoch"
            ;;
        esac
        printf "%s\n" "$other" > "$1/state/.lock"
        fm_pid_descends_from "$owner" "$other" && exit 96
        fm_autoarm_claim_open "$1/state"; rc=$?
        kill "$owner" "$other" "$predecessor" 2>/dev/null
        exit "$rc"
      ' _ "$dir" "$1" "$2"
  }
  probe match current; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a claim for the probe owner"
  [ "$rc" -ne 95 ] || fail "the probe could not build two distinguishable lock-holder identities"
  [ "$rc" -ne 96 ] || fail "the probe lock pid was an ancestor of the claim owner, so ancestry was not broken"
  expect_code 0 "$rc" "a live claim whose anchor names the lock holder and whose recorded holder identity still recomputes must stay open across a recycled bridge"
  probe match reused; rc=$?
  expect_code 1 "$rc" "a claim whose recorded holder identity does not recompute from the lock's holder pid must not be open, even on a reused pid number"
  probe mismatch current; rc=$?
  expect_code 1 "$rc" "a claim whose anchor names another holder must not be open"
  probe legacy current; rc=$?
  expect_code 1 "$rc" "an anchor-less entry under a live holder that is not its session must not be open"
  pass "auto-arm: a recycled-bridge claim stays open on its anchor pid and holder identity, and nothing else does"
}

# A claim with no supervising transport and no session anchor (the legacy
# shape: a two-line entry) carries no session-reachability evidence of its
# own, so once a session-lock holder exists the verdict follows ancestry
# alone. A legacy orphan whose owner no longer descends from the lock holder
# is not open - whether the holder is a replacement session after the dying
# session exited, or a resumed session that reclaimed the lock under the same
# session id (at the predicate level both are a live holder with no ancestry;
# the reclaim flow itself is proved by the replacement e2e tests above) - so
# the next firing supersedes it instead of deferring to a hook that cannot
# deliver its wake. Only the lockless startup shape stays open: no lock held
# yet means the holder is still starting, and the guard must observe the
# concurrently starting arm instead of forcing a continuation.
test_transportless_legacy_claim_needs_holder_ancestry() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/transportless-legacy-claim")
  : > "$dir/state/.last-watcher-beat"
  # $1 is the lock state: replacement (a live pid that never contained the
  # owner - the dead session exited and a new session took the lock),
  # reclaimed (a live pid holding a reclaimed lock - the resumed session
  # under the same id), or absent (no lock file at all - the holder is still
  # starting). The entry is always the legacy shape: a two-line arming record
  # with a live identity-matched owner, no transport_pid, no session_pid.
  probe() {
    FM_STATE_OVERRIDE="$dir/state" bash -c '
        . "$1/bin/fm-wake-lib.sh"
        sleep 60 &
        owner=$!
        sleep 60 &
        holder=$!
        identity=$(fm_pid_identity "$owner") || exit 97
        printf "epoch=470 owner_pid=%s outcome=arming updated_at=1\n%s\n" \
          "$owner" "$identity" > "$1/state/.claude-autoarm-epoch"
        case "$2" in
          replacement|reclaimed) printf "%s\n" "$holder" > "$1/state/.lock" ;;
          absent) rm -f "$1/state/.lock" ;;
        esac
        if [ "$2" != absent ]; then
          fm_pid_descends_from "$owner" "$holder" && exit 96
        fi
        fm_autoarm_claim_open "$1/state"; rc=$?
        kill "$owner" "$holder" 2>/dev/null
        exit "$rc"
      ' _ "$dir" "$1"
  }
  probe replacement; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a legacy claim for the probe's sleeper"
  [ "$rc" -ne 96 ] || fail "the probe holder was an ancestor of the claim owner, so the dead-session case kept ancestry"
  expect_code 1 "$rc" "a legacy orphan must not stay open after a replacement session takes the lock"
  probe reclaimed; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a legacy claim for the probe's sleeper"
  [ "$rc" -ne 96 ] || fail "the probe holder was an ancestor of the claim owner, so the resumed-session case kept ancestry"
  expect_code 1 "$rc" "a legacy orphan must not stay open after a resumed session reclaims the lock under the same id"
  probe absent; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a legacy claim for the probe's sleeper"
  expect_code 0 "$rc" "a pre-binding legacy claim stays open while no lock is held yet (holder still starting)"
  pass "auto-arm: a transport-less legacy claim needs holder ancestry once a holder exists, and stays open only before the lock"
}

# Without a session lock pid, the verdict follows the entry's binding. A
# pre-binding entry with a live, identity-matched owner keeps the previous
# verdict - open - which is the guard's startup race: a concurrently starting
# arm publishes its claim while no session lock is held yet, and the waiting
# guard must observe it instead of forcing a continuation. An anchored entry
# whose session is gone (its anchor names no holder answering from the lock)
# is not open, so a dead session's orphan cannot hold the home deaf after its
# lock is released. A malformed lock is never open under either shape: nothing
# can receive that session's rewake (the hook itself goes silent on a missing
# or malformed lock).
test_session_lock_absence_follows_the_entry_binding() {
  local dir rc
  dir=$(make_primary_dir "$TMP_ROOT/anchor-lockless-claim")
  : > "$dir/state/.last-watcher-beat"
  # $1 is the lock state: self (the probe shell's own pid), absent (no lock
  # file at all), or malformed. $2 is the entry shape: legacy (a pre-binding
  # two-line entry) or anchored (a session_pid anchor plus holder identity).
  probe() {
    FM_STATE_OVERRIDE="$dir/state" bash -c '
        . "$1/bin/fm-wake-lib.sh"
        sleep 60 &
        owner=$!
        identity=$(fm_pid_identity "$owner") || exit 97
        if [ "$3" = anchored ]; then
          anchor_identity=$(fm_pid_identity "$$") || exit 97
          printf "epoch=464 owner_pid=%s outcome=arming updated_at=1 session_pid=%s\n%s\n\n%s\n" \
            "$owner" "$$" "$identity" "$anchor_identity" > "$1/state/.claude-autoarm-epoch"
        else
          printf "epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n" "$owner" "$identity" \
            > "$1/state/.claude-autoarm-epoch"
        fi
        case "$2" in
          self) printf "%s\n" "$$" > "$1/state/.lock" ;;
          absent) rm -f "$1/state/.lock" ;;
          *) printf "%s\n" "$2" > "$1/state/.lock" ;;
        esac
        fm_autoarm_claim_open "$1/state"; rc=$?
        kill "$owner" 2>/dev/null
        exit "$rc"
      ' _ "$dir" "$1" "$2"
  }
  probe self legacy; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a claim for the probe's sleeper"
  expect_code 0 "$rc" "a live claim owned by a child of the numeric lock pid must be open"
  probe absent legacy; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record a legacy claim for the probe's sleeper"
  expect_code 0 "$rc" "a pre-binding claim with a live owner stays open while no lock is held yet (guard startup race)"
  probe not-a-pid legacy; rc=$?
  expect_code 1 "$rc" "a pre-binding claim under a malformed lock must not be open"
  probe self anchored; rc=$?
  [ "$rc" -ne 97 ] || fail "could not record an anchored claim for the probe's sleeper"
  expect_code 0 "$rc" "an anchored claim owned by a child of its answering holder must be open"
  probe absent anchored; rc=$?
  expect_code 1 "$rc" "an anchored claim whose session answers from no lock must not be open"
  probe not-a-pid anchored; rc=$?
  expect_code 1 "$rc" "an anchored claim under a malformed lock must not be open"
  pass "auto-arm: a lockless claim follows its entry binding, and a malformed lock never defers"
}

# Identity is mandatory at read time: a bare identityless one-line arming
# ledger naming an unrelated live pid is NOT an open claim - it must neither
# defer the hook nor survive as the current entry, whatever the beacon says.
test_identityless_ledger_never_defers() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-identityless-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live pid on an identityless ledger must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an identityless arming ledger must be superseded, never deferred to"
  [ -e "$dir/state/arm-ran" ] || fail "an identityless ledger left the home unarmed"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "the identityless entry was not superseded: $(epoch_field "$dir" epoch)"
  pass "auto-arm: an identityless arming ledger never defers the gate (reused-pid loophole closed)"
}

# A superseded owner must not start or attach another watcher: when its claim
# is superseded between arm attempts, the retry boundary goes silent instead
# of invoking the arm again.
test_superseded_owner_never_reinvokes_the_arm() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-arm-boundary")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" supersede-then-fail
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an owner superseded between arm attempts must exit 0 silently"
  [ -z "$out" ] || fail "a superseded owner produced output at the arm boundary: $out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "a superseded owner re-invoked the arm, saw $count arms"
  [ "$(epoch_field "$dir" epoch)" = 999 ] || fail "a superseded owner rewrote its successor's ledger entry: $(epoch_field "$dir" epoch)"
  pass "auto-arm: a superseded owner never re-invokes the arm and leaves its successor's claim untouched"
}

# End-to-end regression for all three concurrency edge classes at once, with a
# REAL hook process hung mid-arm:
#   1. no mutex across blocking steps - while owner A is mid-arm, a concurrent
#      firing B defers promptly instead of queueing on any lock;
#   2. stuck-owner supersession - once A's claim and the beacon age past grace
#      while A is still alive arming, firing C takes the next generation and
#      translates its own close (exit 2);
#   3. no double-translation - when A's arm finally returns, A finds itself
#      superseded and goes completely silent (exit 0, no banner, no ledger
#      write), so one supersession episode produces exactly one translation.
test_superseded_owner_goes_silent_and_never_double_translates() {
  local dir a_out b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-silence")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  # All three firings belong to ONE session, as concurrent Stop hooks do: the
  # fake harness holds the lock for the whole scenario and each hook runs as
  # its child, with exit codes and output left in state/ for the assertions.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "{\"session_id\":\"s\",\"stop_hook_active\":false}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a &
    a_pid=$!
    i=0
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      [ "$i" -lt 50 ] || { echo "owner A never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1; i=$((i + 1))
    done
    fire b
    cp "$FM_HOME/state/arm-ran" "$FM_HOME/state/arm-ran.after-b"
    kill -0 "$a_pid" 2>/dev/null || { echo "owner A finished before the supersession could be exercised" > "$FM_HOME/state/scenario-fail"; exit 1; }
    touch -t 202001010000 "$FM_HOME/state/.claude-autoarm-epoch"
    touch -t 202001010000 "$FM_HOME/state/.last-watcher-beat"
    fire c
    wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_status=$(cat "$dir/state/b.rc"); b_out=$(cat "$dir/state/b.out")
  c_status=$(cat "$dir/state/c.rc"); c_out=$(cat "$dir/state/c.out")
  a_status=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_status" "a firing during a live open claim must defer promptly (no mutex is held across arming)"
  [ -z "$b_out" ] || fail "deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran.after-b" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "deferring firing must not arm, saw $count arms"
  expect_code 2 "$c_status" "the superseding generation must translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the superseding generation must carry the rewake banner"
  expect_code 0 "$a_status" "the superseded owner must exit 0 instead of double-translating"
  [ ! -s "$a_out" ] || fail "the superseded owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "the superseded owner advanced the ledger past its successor: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the superseding generation's outcome was overwritten: $(epoch_outcome "$dir")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the owner and superseder arms, saw $count"
  pass "auto-arm: a superseded owner goes silent - one supersession episode, one translation, no held mutex"
}

# Claude delivers a hook's exit-2 rewake to the session that launched it. When
# Claude continues the conversation under a new session id (a backgrounded
# session resumes with --fork-session), the conversation keeps running under
# the same front-end process that holds the session lock, so an owner claimed
# by the earlier session stays alive, open, and reachable by descent. The
# continued session's firings must not defer to it, because its close could
# only wake the abandoned session. A firing from the claim's own session still
# defers, and the earlier owner goes silent.
test_open_claim_from_an_earlier_session_is_superseded() {
  local dir a_out b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/earlier-session-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  # One fake harness holds the lock for the whole scenario, as the front-end
  # does across the fork; each firing names its Claude session in the payload.
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    fire() { printf "%s\n" "{\"session_id\":\"$2\",\"stop_hook_active\":false}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/$1.out" 2>&1; echo $? > "$FM_HOME/state/$1.rc"; }
    fire a sess-before-fork &
    a_pid=$!
    i=0
    while ! grep -q "outcome=arming" "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null || [ ! -e "$FM_HOME/state/arm-ran" ]; do
      [ "$i" -lt 50 ] || { echo "owner A never published its arming claim" > "$FM_HOME/state/scenario-fail"; exit 1; }
      sleep 0.1; i=$((i + 1))
    done
    fire b sess-before-fork
    cp "$FM_HOME/state/arm-ran" "$FM_HOME/state/arm-ran.after-b"
    kill -0 "$a_pid" 2>/dev/null || { echo "owner A finished before the session change could be exercised" > "$FM_HOME/state/scenario-fail"; exit 1; }
    fire c sess-after-fork
    wait "$a_pid"
  '
  [ ! -e "$dir/state/scenario-fail" ] || fail "$(cat "$dir/state/scenario-fail")"
  b_status=$(cat "$dir/state/b.rc"); b_out=$(cat "$dir/state/b.out")
  c_status=$(cat "$dir/state/c.rc"); c_out=$(cat "$dir/state/c.out")
  a_status=$(cat "$dir/state/a.rc")
  expect_code 0 "$b_status" "a firing from the claim's own session must still defer to its open claim"
  [ -z "$b_out" ] || fail "same-session deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran.after-b" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "same-session deferring firing must not arm, saw $count arms"
  expect_code 2 "$c_status" "a firing from the continued session must take over and translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the continued session's generation must carry the rewake banner"
  expect_code 0 "$a_status" "the earlier session's owner must exit 0 instead of translating into the abandoned session"
  [ ! -s "$a_out" ] || fail "the earlier session's owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "expected the continued session's generation on the ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the continued session's outcome was overwritten: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" claude_session)" = sess-after-fork ] \
    || fail "the rewake entry must name the continued session it wakes: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the earlier owner's and the continued session's arms, saw $count"
  pass "auto-arm: a claim from an earlier Claude session no longer defers the continued session's firings"
}

test_need_vanished_mid_cycle_closes_quietly() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/vanished")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" meta-vanishes
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable close after the fleet went idle must not rewake"
  [ -z "$out" ] || fail "vanished-need close produced output: $out"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "epoch must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: need vanishing mid-cycle closes without a rewake"
}

test_afk_mid_cycle_suppresses_rewake() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk-mid")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" afk-appears
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "AFK appearing mid-cycle must suppress the primary rewake"
  [ -z "$out" ] || fail "AFK-suppressed close produced output: $out"
  [ "$(epoch_outcome "$dir")" = afk ] || fail "epoch must record outcome=afk, got: $(epoch_outcome "$dir")"
  pass "auto-arm: mid-cycle AFK hands triage to the daemon with no rewake"
}

test_active_in_marked_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/secondmate")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a marked secondmate home must get the same active auto-arm as the main primary"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm in a marked secondmate home"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "secondmate epoch must record outcome=rewake"
  pass "auto-arm: active in a marked secondmate home"
}

test_long_poll_grace_reaches_arm_wrapper() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/long-poll-grace")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" records-grace
  out=$(unset FM_GUARD_GRACE; FM_POLL=900 run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an unverified close without a healthy watcher must still fail closed"
  [ -e "$dir/state/arm-received-grace" ] || fail "arm wrapper never recorded FM_GUARD_GRACE"
  [ "$(cat "$dir/state/arm-received-grace")" = 960 ] || fail "arm wrapper must see the poll-derived grace (900+60), got: $(cat "$dir/state/arm-received-grace")"
  pass "auto-arm: a long FM_POLL with FM_GUARD_GRACE unset reaches fm-watch-arm.sh with the derived grace"
}

# Supervision-host fixture variants, installed per test as
# <dir>/bin/fm-supervision-host.sh. Each run appends its pid to state/host-ran
# and records the environment the hook handed it.
write_host_fixture() {
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "$$" >> "$FM_HOME/state/host-ran"\n'
    printf 'printf "gen=%%s owner=%%s primary=%%s mode=%%s\\n" "${FM_SUPERVISION_HOST_AUTOARM_GEN:-}" "${FM_SUPERVISION_HOST_OWNER_PID:-}" "${FM_SUPERVISION_HOST_PRIMARY:-}" "${1:-}" > "$FM_HOME/state/host-env"\n'
    case "$kind" in
      boundary)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        printf "printf 'supervision-host: cycle boundary - fixture\\n'\n"
        ;;
      handed-back)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        printf "printf 'signal: fixture.status\\n'\n"
        printf "printf 'supervision-host: the away session could not take this wake: fixture; this wake is yours\\n'\n"
        ;;
      stood-down)
        printf "printf 'supervision-host stood down: this session no longer owns supervision\\n'\n"
        ;;
      lost-handback|lost-announced-handback)
        local marker=pending
        [ "$kind" = lost-handback ] || marker=announced
        printf "printf '%s:handling:fixture-generation\\\\n' > \"\$FM_HOME/state/.watcher-down\"\\n" "$marker"
        cat <<'SH'
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
printf 'supervision-host: watcher downtime could not be restored for the main hand-back\n'
exit 1
SH
        ;;
      benign-refusal)
        cat <<'SH'
printf 'acked:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
SH
        ;;
      outcome-ended-fleet|boundary-ended-fleet)
        cat <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
rm -f "$FM_HOME/state/task.meta"
SH
        if [ "$kind" = outcome-ended-fleet ]; then
          printf "printf 'supervision-host: branch-outcome: fixture\\\\n'\\n"
        else
          printf "printf 'supervision-host: cycle boundary - fixture\\\\n'\\n"
        fi
        ;;
      handed-back-many)
        cat <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'signal: fixture-%s.status\n' "$i"; done
printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
SH
        ;;
      slow-quiet-then-boundary)
        # The first two runs observe nothing (slow I/O), the third delivers.
        cat <<'SH'
runs=$(wc -l < "$FM_HOME/state/host-ran" 2>/dev/null | tr -d ' ' || true)
case "$runs" in ''|*[!0-9]*) runs=0 ;; esac
if [ "$runs" -lt 3 ]; then
  sleep 1
  printf 'host: slow cycle without observation (fixture run %s)\n' "$runs"
  exit 0
fi
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'supervision-host: cycle boundary - fixture\n'
SH
        ;;
      always-quiet)
        cat <<'SH'
printf 'host: slow cycle without observation (fixture)\n'
SH
        ;;
      crash)
        printf 'kill -KILL "$$"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

test_host_off_flag_keeps_the_arm() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-off")
  : > "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a home opted out by config/supervision-host-off must still rewake from the arm"
  assert_present "$dir/state/arm-ran" "a home opted out by config/supervision-host-off did not run the arm"
  [ ! -e "$dir/state/host-ran" ] || fail "a home opted out by config/supervision-host-off ran the supervision host"
  assert_contains "$out" "stale: fixture-win actionable" "the arm's reason must still reach the rewake"
  assert_not_contains "$out" "supervision-host" "an opted-out home's rewake must carry no host line"
  pass "auto-arm: config/supervision-host-off keeps the hook on the arm exactly as before"
}

test_host_absent_flag_runs_the_host() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-absent")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a host cycle boundary on a Claude home without the file must rewake main"
  assert_present "$dir/state/host-ran" "a Claude home without config/supervision-host did not run the supervision host"
  [ ! -e "$dir/state/arm-ran" ] || fail "a Claude home without config/supervision-host ran the plain arm instead of the host"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the rewake must carry the host's line"
  [ "$(sed -n 's/^.* primary=\([a-z]*\) .*$/\1/p' "$dir/state/host-env")" = claude ] \
    || fail "the host was not told its primary harness: $(cat "$dir/state/host-env")"
  pass "auto-arm: a Claude home without config/supervision-host runs the host by default"
}

test_host_boundary_rewakes_with_the_host_line() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-boundary")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a host cycle boundary must rewake main"
  assert_contains "$out" "firstmate watcher wake" "the host close must carry the wake banner"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the rewake must carry the host's line"
  [ ! -e "$dir/state/arm-ran" ] || fail "an opted-in home ran the plain arm instead of the host"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "a host boundary must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(sed -n 's/^.* mode=//p' "$dir/state/host-env")" = park ] || fail "the host was not run in park mode: $(cat "$dir/state/host-env")"
  [ "$(sed -n 's/^.* primary=\([a-z]*\) .*$/\1/p' "$dir/state/host-env")" = claude ] \
    || fail "the host was not told its primary harness: $(cat "$dir/state/host-env")"
  [ "$(sed -n 's/^gen=\([0-9]*\) .*$/\1/p' "$dir/state/host-env")" = "$(epoch_field "$dir" epoch)" ] \
    || fail "the host was not bound to the hook's generation: $(cat "$dir/state/host-env") vs $(head -n 1 "$dir/state/.claude-autoarm-epoch")"
  [ "$(sed -n 's/^.* owner=\([0-9]*\) .*$/\1/p' "$dir/state/host-env")" = "$(epoch_field "$dir" owner_pid)" ] \
    || fail "the host was not bound to the hook's owner pid: $(cat "$dir/state/host-env")"
  pass "auto-arm: an opted-in home runs the host bound to its generation, and a host line rewakes like a wake"
}

test_host_handback_under_away_record_is_not_a_return() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk-contract"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_contains "$out" "supervision-host: the away session could not take this wake" "the handed-back wake must say why"
  assert_contains "$out" "not from the captain: it is not a return" "an away-posture handback must say it is not the captain's return"
  pass "auto-arm: a wake the host hands back under the away record says it is automatic supervision, not a return"
}

# Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
# QUIET), so a wake the host hands back beside it carries no away note.
test_host_handback_beside_a_quiet_record_carries_no_away_note() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback-quiet")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  FM_HOME="$dir" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_not_contains "$out" "not a return" "a present captain's rewake must not call itself away-posture supervision"
  pass "auto-arm: a wake the host hands back beside a quiet record carries no away note"
}

test_plain_arm_banner_keeps_its_wake_line_cap() {
  local dir out expected
  dir=$(make_primary_dir "$TMP_ROOT/plain-banner")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable-many
  out=$(run_autoarm "$dir" 2>/dev/null)
  expected=$(
    printf 'firstmate watcher wake - one supervision event needs a handling turn now.\n'
    for i in 1 2 3 4 5 6 7 8; do printf 'stale: fixture-%s actionable\n' "$i"; done
    printf 'Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle arms automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake.\n'
  )
  [ "$out" = "$expected" ] || fail "the plain-arm rewake banner changed:"$'\n'"$out"
  pass "auto-arm: without the host the rewake banner is unchanged, eight wake lines at most"
}

test_host_handback_carries_every_host_line() {
  local dir out status expected
  dir=$(make_primary_dir "$TMP_ROOT/host-many")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" handed-back-many
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  expected=$(
    printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
    for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
  )
  [ "$(printf '%s\n' "$out" | grep '^supervision-host:')" = "$expected" ] \
    || fail "the rewake must carry every host line in the host's order:"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | grep -c '^signal: ')" -eq 8 ] || fail "the host's wake lines must keep the eight-line cap:"$'\n'"$out"
  assert_contains "$out" "signal: fixture-8.status" "the first eight wake lines must reach the rewake"
  pass "auto-arm: a host handback delivers every host line, while its wake lines keep their cap"
}

test_host_stand_down_is_silent() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-stand-down")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" stood-down
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a host that stood down must not rewake main"
  [ -z "$out" ] || fail "a host stand-down printed to main: $out"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 1 ] || fail "a host stand-down was retried"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "a host stand-down must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: a host that stood down closes silently without a retry"
}

# The handled turn that recorded a captain outcome is often the one that cleaned
# up the last task, so the host's branch-outcome hand-back still rewakes main
# after the need vanished, through a paced StopFailure wait too. Any other host
# close whose need vanished still closes quietly.
test_host_branch_outcome_rewakes_after_the_need_vanished() {
  local case_name dir out status payload kind
  for case_name in stop stopfailure boundary; do
    dir=$(make_primary_dir "$TMP_ROOT/host-ended-fleet-$case_name")
    rm -f "$dir/config/supervision-host-off"
    : > "$dir/state/task.meta"
    payload='{"session_id":"sess-autoarm","stop_hook_active":false}'
    kind='outcome-ended-fleet'
    case "$case_name" in
      stopfailure)
        payload='{"session_id":"sess-autoarm","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
        : > "$dir/state/.claude-autoarm-stopfailure-rewake"
        ;;
      boundary) kind='boundary-ended-fleet' ;;
    esac
    write_host_fixture "$dir" "$kind"
    out=$(FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=2 run_autoarm "$dir" "$payload" 2>/dev/null); status=$?
    assert_absent "$dir/state/task.meta" "$case_name: fixture: the host left the task in flight"
    if [ "$case_name" = boundary ]; then
      expect_code 0 "$status" "a host boundary after the need vanished must not rewake main"
      [ -z "$out" ] || fail "a host boundary after the need vanished printed to main: $out"
      [ "$(epoch_outcome "$dir")" = clean ] || fail "a host boundary after the need vanished must record outcome=clean, got: $(epoch_outcome "$dir")"
      continue
    fi
    expect_code 2 "$status" "$case_name: a branch-outcome hand-back must rewake main after the need vanished"
    assert_contains "$out" "supervision-host: branch-outcome: fixture" "$case_name: the rewake must carry the hand-back"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$case_name: the hand-back must record outcome=rewake, got: $(epoch_outcome "$dir")"
  done
  pass "auto-arm: a branch-outcome hand-back rewakes main after its turn ended the need, and nothing else does"
}

# Main already drained and acknowledged the wake, so the rewake is refused on a
# marker that is no longer downtime: that refusal stays silent and opens no
# failure episode.
test_host_benign_rewake_refusal_opens_no_failure_episode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-benign-refusal")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" benign-refusal
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a refused rewake on an acknowledged marker must stay silent"
  assert_not_contains "$out" "auto-arm FAILED" "a benign refusal must not deliver a failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a benign refusal opened a failure episode"
  [ "$(epoch_outcome "$dir")" != failed ] || fail "a benign refusal must not record outcome=failed"
  pass "auto-arm: a host rewake refused on an acknowledged marker opens no failure episode"
}

# The host handed a wake back but left the marker in handling (pending or
# announced) with no live successor, so no rewake can commit: the hook delivers
# the failure notice once per episode and keeps exiting 2 without repeating it.
assert_host_lost_handback_notifies_once_per_episode() {
  local kind=$1 dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-$kind")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" "$kind"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a lost hand-back must reach main"
  assert_contains "$out" "auto-arm FAILED - the supervision host returned an actionable wake" "a lost hand-back must deliver the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "a lost hand-back did not record its failure episode"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "a lost hand-back must record outcome=failed, got: $(epoch_outcome "$dir")"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a repeated lost hand-back must still reach main"
  assert_not_contains "$out" "auto-arm FAILED" "a repeated lost hand-back must not repeat the failure notice"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] \
    || fail "a repeated lost hand-back must record outcome=failed-suppressed, got: $(epoch_outcome "$dir")"
}

test_host_lost_handback_notifies_once_per_episode() {
  assert_host_lost_handback_notifies_once_per_episode lost-handback
  pass "auto-arm: a lost host hand-back notifies once per failure episode"
}

test_host_lost_announced_handback_notifies_once_per_episode() {
  assert_host_lost_handback_notifies_once_per_episode lost-announced-handback
  pass "auto-arm: a lost host hand-back on an announced marker notifies once per failure episode"
}

test_manual_rearm_clears_episode_and_next_stop_succeeds() {
  local dir out status holder identity manual manual_status i
  dir=$(make_primary_dir "$TMP_ROOT/manual-rearm")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open a failure episode"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "the failing arm did not record outcome=failed, got: $(epoch_outcome "$dir")"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the failing arm recorded no failure episode"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "the failing arm did not exhaust its bounded attempts"
  # The episode escalates while the mechanism stays down: an attended alarm
  # and a spent block budget join the notice.
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  # A manual re-arm recovers a healthy watcher: the real arm attaches to the
  # recorded live holder, which retires the observed notice and block budget
  # on verification while preserving the attended alarm for the owned paths.
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  sleep 60 &
  holder=$!
  trap 'kill "$holder" ${manual:+"$manual"} 2>/dev/null || true; fm_test_cleanup' EXIT
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify manual-recovery watcher holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  FM_HOME="$dir" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=2     bash "$dir/bin/fm-watch-arm-real.sh" > "$dir/manual-arm.out" 2>&1 &
  manual=$!
  for i in $(seq 1 100); do grep -q '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^watcher: attached' "$dir/manual-arm.out"     || fail "manual re-arm did not attach: $(cat "$dir/manual-arm.out" 2>/dev/null)"
  for i in $(seq 1 100); do
    [ -e "$dir/state/.claude-autoarm-failure-notified" ] && sleep 0.1 && continue
    [ -e "$dir/state/.turnend-claude-blocks" ] && sleep 0.1 && continue
    break
  done
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "manual re-arm left the failure notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "manual re-arm left the spent block budget"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "manual re-arm retired the attended alarm outside the owned paths"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$manual"; manual_status=$?
  [ "$manual_status" -eq 1 ] || fail "manual re-arm did not end when its holder died: $manual_status"
  trap fm_test_cleanup EXIT
  # The next Stop attaches to the recovered watcher and delivers its new wake;
  # that owned delivery retires the preserved alarm with the episode. The
  # recovered-live fixture fails once first so the retry observes the healthy
  # watcher and records attach recovery: an immediately-actionable first
  # attempt carries no attach recovery, so the owned reset would not run and
  # the preserved alarm would still suppress the wake.
  sleep 60 &
  holder=$!
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify next-stop watcher holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  trap 'kill "$holder" 2>/dev/null || true; fm_test_cleanup' EXIT
  write_arm_fixture "$dir" recovered-live
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  trap fm_test_cleanup EXIT
  expect_code 2 "$status" "the next Stop must deliver its wake after a manual recovery"
  assert_contains "$out" "signal: recovered watcher wake" "the next Stop lost its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the next Stop did not commit rewake, got: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "the next Stop reopened the retired episode"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "the next Stop left the preserved alarm"
  assert_absent "$dir/state/.turnend-claude-blocks" "the next Stop reopened the retired budget"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "the next Stop did not retry-then-deliver through the recovered watcher"
  pass "auto-arm: manual re-arm retires the failure episode and the next Stop succeeds"
}

test_delayed_arm_success_preserves_newer_episode() {
  local dir out status holder successor identity manual manual_status gen i
  dir=$(make_primary_dir "$TMP_ROOT/delayed-arm-newer-episode")
  : > "$dir/state/task.meta"
  # Episode A: the hook fails, committing the epoch record and an empty notice.
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open episode A"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "episode A recorded no failure notice"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  # A manual re-arm attaches to a live holder and retires episode A.
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  sleep 60 &
  holder=$!
  trap 'kill "$holder" ${successor:+"$successor"} ${manual:+"$manual"} 2>/dev/null || true; fm_test_cleanup' EXIT
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify episode-A watcher holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  FM_HOME="$dir" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=2 bash "$dir/bin/fm-watch-arm-real.sh" > "$dir/manual-arm.out" 2>&1 &
  manual=$!
  for i in $(seq 1 100); do grep -q '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^watcher: attached' "$dir/manual-arm.out" || fail "manual re-arm did not attach to the episode-A holder"
  for i in $(seq 1 100); do
    [ -e "$dir/state/.claude-autoarm-failure-notified" ] && sleep 0.1 && continue
    [ -e "$dir/state/.turnend-claude-blocks" ] && sleep 0.1 && continue
    break
  done
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "manual re-arm left the episode-A notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "manual re-arm left the episode-A budget"
  # Episode B commits while the arm is still pending: a newer generation with
  # another empty notice and a fresh budget. The epoch record is the identity
  # that tells the two empty notices apart.
  gen=$(epoch_field "$dir" epoch) || fail "could not read the episode-A generation"
  case "$gen" in ''|*[!0-9]*) fail "episode A has no numeric generation: $gen" ;; esac
  if ! sed "1s/^epoch=$gen /epoch=$((gen + 1)) /" "$dir/state/.claude-autoarm-epoch" > "$dir/state/.claude-autoarm-epoch.tmp" \
    || ! mv "$dir/state/.claude-autoarm-epoch.tmp" "$dir/state/.claude-autoarm-epoch"; then
    fail "could not commit the episode-B generation"
  fi
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'session=sess-autoarm\ncount=4\nepoch=%s\n' "$((gen + 1))" > "$dir/state/.turnend-claude-blocks"
  # A successor holder releases the delayed success: the arm attaches again,
  # but episode B is newer, so every marker must survive.
  sleep 60 &
  successor=$!
  identity=$(watcher_identity "$dir" "$successor") || fail "could not identify the successor holder"
  record_watcher_lock "$dir" "$successor" "$identity"
  touch "$dir/state/.last-watcher-beat"
  for i in $(seq 1 100); do [ "$(grep -c '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null)" -ge 2 ] && break; sleep 0.1; done
  [ "$(grep -c '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null)" -ge 2 ] || fail "manual re-arm never attached to the successor"
  sleep 1
  kill "$successor" 2>/dev/null || true
  wait "$successor" 2>/dev/null || true
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$manual"; manual_status=$?
  [ "$manual_status" -eq 1 ] || fail "manual re-arm did not end when its holders died: $manual_status"
  trap fm_test_cleanup EXIT
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the delayed success erased the episode-B notice"
  assert_present "$dir/state/.turnend-claude-blocks" "the delayed success erased the episode-B budget"
  [ "$(epoch_field "$dir" epoch)" = "$((gen + 1))" ] || fail "the episode-B generation moved under the test"
  pass "auto-arm: a delayed success preserves a newer episode's markers"
}

test_arm_success_yields_to_episode_writer_lock() {
  local dir out status holder successor identity manual manual_status i
  dir=$(make_primary_dir "$TMP_ROOT/arm-writer-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open a failure episode"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the failing arm recorded no failure episode"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  # A writer-equivalent holds the owner lock across the arm's success window,
  # the way a committing hook generation does.
  mkdir "$dir/state/.claude-autoarm.lock" || fail "could not take the owner lock for the test"
  printf '%s\n' "$$" > "$dir/state/.claude-autoarm.lock/pid"
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  sleep 60 &
  holder=$!
  trap 'kill "$holder" ${successor:+"$successor"} ${manual:+"$manual"} 2>/dev/null || true; rm -rf "$dir/state/.claude-autoarm.lock"; fm_test_cleanup' EXIT
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify the writer-lock watcher holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  FM_HOME="$dir" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=2 bash "$dir/bin/fm-watch-arm-real.sh" > "$dir/manual-arm.out" 2>&1 &
  manual=$!
  for i in $(seq 1 100); do grep -q '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^watcher: attached' "$dir/manual-arm.out" || fail "manual re-arm did not attach"
  # The attach line prints before the reset attempt runs; by now that attempt
  # has yielded to the held lock, so both markers must still be present.
  sleep 2
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the arm retired the notice under a writer's lock"
  assert_present "$dir/state/.turnend-claude-blocks" "the arm retired the budget under a writer's lock"
  # The writer finishes; a successor releases the next success, which retires
  # the observed episode now that the locks are free and the epoch matches.
  rm -rf "$dir/state/.claude-autoarm.lock"
  sleep 60 &
  successor=$!
  identity=$(watcher_identity "$dir" "$successor") || fail "could not identify the successor holder"
  record_watcher_lock "$dir" "$successor" "$identity"
  touch "$dir/state/.last-watcher-beat"
  for i in $(seq 1 100); do [ "$(grep -c '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null)" -ge 2 ] && break; sleep 0.1; done
  for i in $(seq 1 100); do
    [ -e "$dir/state/.claude-autoarm-failure-notified" ] && sleep 0.1 && continue
    [ -e "$dir/state/.turnend-claude-blocks" ] && sleep 0.1 && continue
    break
  done
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "the released success left the failure notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "the released success left the spent block budget"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the released success retired the attended alarm"
  kill "$successor" 2>/dev/null || true
  wait "$successor" 2>/dev/null || true
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$manual"; manual_status=$?
  [ "$manual_status" -eq 1 ] || fail "manual re-arm did not end when its holders died: $manual_status"
  trap fm_test_cleanup EXIT
  pass "auto-arm: a verified success yields to a writer's lock and retires the episode once it is free"
}

test_snapshot_retries_across_concurrent_episode() {
  local dir out status holder manual manual_status gen i
  dir=$(make_primary_dir "$TMP_ROOT/snapshot-mid-commit")
  : > "$dir/state/task.meta"
  # Episode A: the hook fails, committing the epoch record and an empty notice.
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open episode A"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "episode A recorded no failure notice"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  # The arm starts its snapshot, then pauses mid-snapshot on the test seam.
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  sleep 60 &
  holder=$!
  trap 'kill "$holder" 2>/dev/null || true; kill "${manual:-}" 2>/dev/null || true; fm_test_cleanup' EXIT
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify episode-A watcher holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  FM_HOME="$dir" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=2 FM_ARM_SNAPSHOT_RACE_PAUSE=3 \
    bash "$dir/bin/fm-watch-arm-real.sh" > "$dir/manual-arm.out" 2>&1 &
  manual=$!
  # Wait until the arm proves it is paused mid-snapshot; only then stage
  # episode B, so the test cannot pass without exercising the retry.
  for i in $(seq 1 100); do grep -q 'snapshot pausing' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q 'snapshot pausing' "$dir/manual-arm.out" || fail "manual re-arm never reached the snapshot seam"
  # Episode B commits while the arm is paused mid-snapshot: a newer
  # generation with another empty notice and a fresh budget. A torn
  # snapshot would pair episode A's markers with episode B's record and
  # leave episode B's budget behind; the seqlock retry takes a consistent
  # episode-B snapshot instead.
  gen=$(epoch_field "$dir" epoch) || fail "could not read the episode-A generation"
  case "$gen" in ''|*[!0-9]*) fail "episode A has no numeric generation: $gen" ;; esac
  if ! sed "1s/^epoch=$gen /epoch=$((gen + 1)) /" "$dir/state/.claude-autoarm-epoch" > "$dir/state/.claude-autoarm-epoch.tmp" \
    || ! mv "$dir/state/.claude-autoarm-epoch.tmp" "$dir/state/.claude-autoarm-epoch"; then
    fail "could not commit the episode-B generation"
  fi
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'session=sess-autoarm\ncount=4\nepoch=%s\n' "$((gen + 1))" > "$dir/state/.turnend-claude-blocks"
  for i in $(seq 1 200); do grep -q '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^watcher: attached' "$dir/manual-arm.out" || fail "manual re-arm did not attach after the snapshot retry"
  for i in $(seq 1 100); do
    [ -e "$dir/state/.claude-autoarm-failure-notified" ] && sleep 0.1 && continue
    [ -e "$dir/state/.turnend-claude-blocks" ] && sleep 0.1 && continue
    break
  done
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a consistent episode-B snapshot left the notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "a torn snapshot left the episode-B budget"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$manual"; manual_status=$?
  [ "$manual_status" -eq 1 ] || fail "manual re-arm did not end when its holder died: $manual_status"
  trap fm_test_cleanup EXIT
  pass "auto-arm: the startup snapshot retries across a concurrent episode commit"
}

test_attached_delivery_retries_reset_after_contention() {
  local dir out status holder manual manual_status identity i
  dir=$(make_primary_dir "$TMP_ROOT/attached-delivery-contention")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open a failure episode"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the failing arm recorded no failure episode"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  # A writer-equivalent holds the owner lock across the attach, so the
  # attach-time reset yields.
  mkdir "$dir/state/.claude-autoarm.lock" || fail "could not take the owner lock for the test"
  printf '%s\n' "$$" > "$dir/state/.claude-autoarm.lock/pid"
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm-real.sh"
  sleep 60 &
  holder=$!
  trap 'kill "$holder" 2>/dev/null || true; kill "${manual:-}" 2>/dev/null || true; rm -rf "$dir/state/.claude-autoarm.lock"; fm_test_cleanup' EXIT
  identity=$(watcher_identity "$dir" "$holder") || fail "could not identify the delivery holder"
  record_watcher_lock "$dir" "$holder" "$identity"
  touch "$dir/state/.last-watcher-beat"
  # The holder durably delivered its wake before dying: the terminal-delivery
  # ledger carries its pid-bound reason for the attached close to report.
  printf '%s\t%s\t%s\n' "$holder" "$identity" "signal: holder delivered wake" > "$dir/state/.watch-deliveries.log"
  FM_HOME="$dir" FM_ARM_ATTACH_POLL=0.1 FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT=2 bash "$dir/bin/fm-watch-arm-real.sh" > "$dir/manual-arm.out" 2>&1 &
  manual=$!
  for i in $(seq 1 100); do grep -q '^watcher: attached' "$dir/manual-arm.out" 2>/dev/null && break; sleep 0.1; done
  grep -q '^watcher: attached' "$dir/manual-arm.out" || fail "manual re-arm did not attach"
  sleep 2
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the arm retired the notice under a writer's lock"
  assert_present "$dir/state/.turnend-claude-blocks" "the arm retired the budget under a writer's lock"
  # The writer finishes; the holder dies with no successor, and the attached
  # delivery of its recorded wake retries the reset on the way out.
  rm -rf "$dir/state/.claude-autoarm.lock"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$manual"; manual_status=$?
  expect_code 0 "$manual_status" "the attached delivery must succeed once the lock is free"
  assert_contains "$(cat "$dir/manual-arm.out")" "signal: holder delivered wake" "the attached delivery lost the recorded wake"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "the attached delivery left the failure notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "the attached delivery left the spent block budget"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the attached delivery retired the attended alarm"
  trap fm_test_cleanup EXIT
  pass "auto-arm: an attached delivery retries the reset after lock contention"
}

test_slow_quiet_host_cycles_retry_within_quiet_bound() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-slow-quiet")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" slow-quiet-then-boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "slow quiet host cycles must be retried until one delivers"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the delivering cycle did not rewake"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 3 ] || fail "slow quiet cycles were not retried within the quiet bound: $(cat "$dir/state/host-ran" 2>/dev/null)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "slow quiet cycles did not commit rewake, got: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "retried quiet cycles opened a failure episode"
  pass "auto-arm: slow quiet host cycles retry within the quiet bound instead of failing"
}

test_persistently_quiet_host_fails_after_quiet_bound() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-always-quiet")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" always-quiet
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a persistently quiet host must fail closed"
  assert_contains "$out" "5 bounded attempts" "a persistently quiet host did not exhaust the hard plus quiet bound"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 5 ] || fail "a persistently quiet host did not run the bounded cycles: $(cat "$dir/state/host-ran" 2>/dev/null)"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "a persistently quiet host did not record outcome=failed, got: $(epoch_outcome "$dir")"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "a persistently quiet host recorded no failure episode"
  pass "auto-arm: a persistently quiet host fails after the hard plus quiet bound"
}

test_host_crash_is_retried_then_reported() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-crash")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" crash
  # A live watcher with a fresh beacon would pass the plain arm's benign-close
  # check; a host that died has no owner for such a cycle, so it must not.
  printf 'pending:downtime:fixture-generation\n' > "$dir/state/.watcher-down"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an exhausted host crash must notify"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 2 ] || fail "a crashed host was not retried within the attempt bound"
  assert_contains "$out" "auto-arm FAILED" "an exhausted host crash must deliver the failure notice"
  assert_contains "$out" "The supervision host (docs/supervision-host.md) ran these cycles; its last one exited 137 without a wake." \
    "the failure notice must name the host and its exit"
  pass "auto-arm: a host that died without a close is retried, then reported as a failure"
}

# A model running the hook by hand mid-turn (for example to read its help) is a
# tool process under the lock-owning session with no Stop payload. Any argument
# must print help or refuse before anything is armed, since the host or arm it
# starts would be owned by that short-lived process.
test_arguments_never_arm() {
  local dir arg rc out before after before_contents after_contents status
  dir=$(make_primary_dir "$TMP_ROOT/help-mode")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  # The fake session writes state/.lock itself; everything else must be untouched.
  for arg in --help -h --bogus; do
    before=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    before_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    rc=0
    out=$(FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" "$1" </dev/null 2>"$FM_HOME/help-stderr"
      ' _ "$arg") || rc=$?
    after=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    after_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    case "$arg" in
      --bogus)
        expect_code 2 "$rc" "an unknown argument must be refused"
        assert_contains "$(cat "$dir/help-stderr")" "unknown argument: --bogus" "the refusal must name the argument"
        ;;
      *)
        expect_code 0 "$rc" "$arg must exit 0"
        assert_contains "$out" "Usage: fm-claude-stop-autoarm.sh" "$arg must print usage to stdout"
        ;;
    esac
    [ ! -e "$dir/state/host-ran" ] || fail "$arg started the supervision host"
    [ ! -e "$dir/state/arm-ran" ] || fail "$arg ran the arm"
    [ "$before" = "$after" ] || fail "$arg changed state: before=[$before] after=[$after]"
    [ "$before_contents" = "$after_contents" ] || fail "$arg changed state file contents: before=[$before_contents] after=[$after_contents]"
  done
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the ordinary Stop path must still rewake from the host"
  assert_present "$dir/state/host-ran" "the ordinary Stop path did not run the host in the same home"
  pass "auto-arm: --help, -h, and an unknown argument arm nothing; the Stop path still arms"
}

test_fm_lock_status_still_works_with_shared_lib() {
  local out
  out=$(FM_HOME="$TMP_ROOT/lock-status-home" bash "$ROOT/bin/fm-lock.sh" status 2>&1)
  assert_contains "$out" "lock: free" "fm-lock.sh status must keep working after the session-lock lib extraction"
  pass "fm-lock: shared session-lock lib preserves the status path"
}

test_recovery_hook_closes_with_normal_delivery() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/paired-normal")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null > "$FM_HOME/ordinary.out" 2>&1 & ordinary=$!
    "$FM_HOME/bin/fm-claude-stop-recovery.sh" </dev/null > "$FM_HOME/recovery.out" 2>&1 & recovery=$!
    wait "$ordinary"; rc=$?
    wait "$recovery"; printf "%s\n" "$?" > "$FM_HOME/recovery.rc"
    exit "$rc"
  ' || status=$?
  expect_code 2 "$status" "normal paired hooks must preserve the ordinary wake"
  [ "$(cat "$dir/recovery.rc")" = 0 ] || fail "healthy delivery made the recovery hook emit a duplicate wake"
  [ ! -s "$dir/recovery.out" ] || fail "healthy recovery monitor printed a duplicate notice"
  [ "$(epoch_field "$dir" epoch)" -eq 1 ] || fail "healthy paired hooks created a second generation"
  assert_absent "$dir/state/.claude-autoarm-recovery.lock" "normal delivery left its sibling hook running"
  pass "auto-arm: normal delivery closes its independent recovery hook without another generation"
}

test_recovery_hook_survives_notification_transport_death() {
  local dir harness owner transport i status=0
  dir=$(make_primary_dir "$TMP_ROOT/killed-transport")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat > "$dir/config/x-mode.env" <<'SH'
if [ ! -e "$FM_HOME/owner-held" ]; then
  printf '%s\n' "$$" > "$FM_HOME/owner-held"
  while [ ! -e "$FM_HOME/release-owner" ]; do sleep 0.1; done
fi
SH
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null > "$FM_HOME/ordinary.out" 2>&1 & ordinary=$!
    "$FM_HOME/bin/fm-claude-stop-recovery.sh" </dev/null > "$FM_HOME/recovery.out" 2>&1 & recovery=$!
    wait "$ordinary"; printf "%s\n" "$?" > "$FM_HOME/ordinary.rc"
    wait "$recovery"; rc=$?
    touch "$FM_HOME/release-owner"
    exit "$rc"
  ' > "$dir/harness.out" 2>&1 &
  harness=$!
  owner=
  trap 'touch "$dir/release-owner"; kill "$harness" ${owner:+"$owner"} 2>/dev/null || true; fm_test_cleanup' EXIT
  for i in $(seq 1 200); do
    [ -s "$dir/owner-held" ] && [ -e "$dir/state/.claude-autoarm-recovery.lock/pid" ] && break
    sleep 0.1
  done
  assert_present "$dir/owner-held" "ordinary hook never reached its held arming generation"
  assert_present "$dir/state/.claude-autoarm-recovery.lock/pid" "independent recovery hook did not start"
  owner=$(cat "$dir/owner-held")
  transport=$(epoch_field "$dir" transport_pid)
  [ -n "$transport" ] && [ "$transport" != "$owner" ] || fail "generation did not bind its separate transport"
  kill -KILL "$transport" || fail "could not kill ordinary notification transport"
  kill -0 "$owner" 2>/dev/null || fail "transport kill also killed the isolated owner"
  for i in $(seq 1 300); do
    kill -0 "$harness" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$harness" 2>/dev/null && fail "independent recovery hook never delivered its wake"
  wait "$harness" || status=$?
  expect_code 2 "$status" "independent recovery transport must return the recovered wake"
  [ "$(cat "$dir/ordinary.rc")" = 137 ] || fail "original hook transport was not killed"
  [ "$(epoch_field "$dir" epoch)" -eq 2 ] || fail "recovery failed to take exactly one successor generation"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "transport death left an abandoned arming generation"
  assert_contains "$(cat "$dir/recovery.out")" 'fixture-win actionable' "surviving hook lost the wake"
  for i in $(seq 1 100); do kill -0 "$owner" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$owner" 2>/dev/null && fail "superseded detached owner did not retire"
  trap fm_test_cleanup EXIT
  pass "auto-arm: independent native hook recovers a killed transport without another Stop"
}

test_killed_owner_group_recovers_and_repeated_death_is_bounded() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/killed-owner-group")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat > "$dir/config/x-mode.env" <<'SH'
pgid=$(ps -o pgid= -p "$$" | tr -d '[:space:]')
[ "$pgid" = "$$" ] || { printf 'owner-is-not-isolated\n' >&2; exit 1; }
printf '%s\n' "$$" >> "$FM_HOME/state/killed-owners"
kill -KILL -- "-$$"
SH
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "repeated isolated owner death must produce a bounded failure wake"
  assert_not_contains "$out" 'owner-is-not-isolated' "generation owner shares the transport process group"
  [ "$(wc -l < "$dir/state/killed-owners" | tr -d ' ')" -eq 2 ] || fail "owner-death retries were not bounded"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "repeated kill stranded an arming record"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "repeated kill lost durable failure evidence"
  assert_present "$dir/state/.lock-identity" "owned legacy session lock was not upgraded for listener survival"
  pass "auto-arm: isolated owner groups recover and repeated death has a durable bounded failure"
}

test_killed_owner_recovers_without_another_stop() {
  local dir out status dead_owner
  dir=$(make_primary_dir "$TMP_ROOT/killed-owner")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat > "$dir/config/x-mode.env" <<'SH'
if [ ! -e "$FM_HOME/state/killed-epoch" ]; then
  cp "$FM_HOME/state/.claude-autoarm-epoch" "$FM_HOME/state/killed-epoch"
  kill -KILL "$$"
fi
SH
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  dead_owner=$(sed -n 's/.*owner_pid=\([0-9]*\) .*/\1/p' "$dir/state/killed-epoch")
  [ -n "$dead_owner" ] || fail "kill injection did not capture a generation owner"
  kill -0 "$dead_owner" 2>/dev/null && fail "the injected owner did not die"
  assert_contains "$(cat "$dir/state/killed-epoch")" 'outcome=arming' "injection did not strand arming"
  expect_code 2 "$status" "one Stop must recover its killed owner and deliver a wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "killed owner was not recovered automatically"
  [ "$(epoch_field "$dir" epoch)" -eq 2 ] || fail "recovery must claim one successor generation"
  assert_contains "$out" 'fixture-win actionable' "recovery lost the wake"
  pass "auto-arm: a killed arming owner recovers within the original Stop"
}


# Hold the monitor after its initial arming read while the genuine owner commits.
# The claimant must compare the observed generation again under its write lock.
test_recovery_does_not_replace_concurrent_rewake() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/recovery-terminal-race")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat >> "$dir/bin/fm-wake-lib.sh" <<'SH'
eval "$(declare -f fm_autoarm_claim_open | sed '1s/fm_autoarm_claim_open/fixture_claim_open/')"
fm_autoarm_claim_open() {
  if [ "${FM_CLAUDE_AUTOARM_RECOVERY_WATCH:-0}" = 1 ] && [ ! -e "$FM_HOME/read-barrier" ]; then
    touch "$FM_HOME/read-barrier"
    while [ ! -e "$FM_HOME/commit-done" ]; do sleep 0.1; done
  fi
  fixture_claim_open "$@"
}
SH
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    . "$FM_HOME/bin/fm-wake-lib.sh"
    fm_autoarm_claim_next "$FM_HOME/state" || exit 10
    generation=$FM_AUTOARM_MY_GEN
    "$FM_HOME/bin/fm-claude-stop-recovery.sh" </dev/null > "$FM_HOME/recovery.out" 2>&1 & recovery=$!
    for ((i=0; i<200; i++)); do [ -e "$FM_HOME/read-barrier" ] && break; sleep 0.1; done
    [ -e "$FM_HOME/read-barrier" ] || { kill "$recovery"; exit 11; }
    fm_autoarm_write_owned "$FM_HOME/state" "$generation" rewake || exit 12
    touch "$FM_HOME/commit-done"
    wait "$recovery"
  ' || status=$?
  expect_code 0 "$status" "a concurrently committed rewake must close recovery silently"
  [ "$(epoch_field "$dir" epoch)" = 1 ] || fail "recovery replaced a terminal generation"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "recovery changed the committed outcome"
  assert_absent "$dir/state/arm-ran" "recovery armed after the owner committed rewake"
  pass "auto-arm: recovery compare-and-claim preserves a concurrent terminal commit"
}

test_recovery_reclaims_reused_monitor_pid() {
  local dir status=0
  dir=$(make_primary_dir "$TMP_ROOT/reused-monitor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    mkdir "$FM_HOME/state/old-monitor"
    printf "%s\n" "$$" > "$FM_HOME/state/old-monitor/pid"
    printf "different-process-identity\n" > "$FM_HOME/state/old-monitor/pid-identity"
    ln -s "$FM_HOME/state/old-monitor" "$FM_HOME/state/.claude-autoarm-recovery.lock"
    "$FM_HOME/bin/fm-claude-stop-recovery.sh" </dev/null > "$FM_HOME/recovery.out" 2>&1 & recovery=$!
    FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null > "$FM_HOME/ordinary.out" 2>&1
    rc=$?
    wait "$recovery"
    kill -0 "$$" || exit 20
    exit "$rc"
  ' || status=$?
  expect_code 2 "$status" "replacement monitor must permit the ordinary wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reused monitor pid prevented an arm"
  assert_absent "$dir/state/.claude-autoarm-recovery.lock" "replacement monitor leaked its lock"
  pass "auto-arm: stale monitor identity is reclaimed without signalling the live unrelated pid"
}

test_missing_monitor_uses_bounded_failure_episode() {
  local dir out status=0
  dir=$(make_primary_dir "$TMP_ROOT/missing-monitor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 run_autoarm "$dir" 2>/dev/null) || status=$?
  expect_code 2 "$status" "readiness exhaustion must request the first failure wake"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "missing monitor bypassed the durable failure episode"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "missing monitor left no terminal failure"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  status=0
  out=$(FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 run_autoarm "$dir" 2>/dev/null) || status=$?
  expect_code 0 "$status" "an attended readiness failure must stop automatic continuation"
  assert_contains "$out" "suppressed continuation" "an attended readiness failure did not carry its one-line reason: $out"
  assert_not_contains "$out" "automatic supervision mechanism is broken" "attended readiness failure repeated its notice"
  assert_absent "$dir/state/arm-ran" "missing readiness started an unprotected arm"
  pass "auto-arm: missing monitor readiness follows the bounded failure episode"
}

# Intercept fork in the fixture Perl interpreter to hold the child before init.
# The entry wrapper counts actual script starts, independent of scope gates.
test_transport_death_before_child_initialization() {
  local dir harness child transport i status=0 real_perl
  dir=$(make_primary_dir "$TMP_ROOT/fork-parent-death")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  real_perl=$(command -v perl)
  mkdir "$dir/fakebin"
  cat > "$dir/ForkBarrier.pm" <<'PERL'
package ForkBarrier;
use strict;
use warnings;
BEGIN {
  *CORE::GLOBAL::fork = sub {
    my $parent = $$;
    my $pid = CORE::fork();
    if (defined($pid) && !$pid) {
      open my $fh, ">", "$ENV{FM_HOME}/fork-child" or die $!;
      print {$fh} "$$ $parent\n";
      close $fh;
      select undef, undef, undef, 0.1 until -e "$ENV{FM_HOME}/release-child";
    }
    return $pid;
  };
}
1;
PERL
  cat > "$dir/fakebin/perl" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -MPOSIX=setsid,WIFSIGNALED,* ]]; then
  exec "$REAL_PERL" -I"$FM_HOME" -MForkBarrier "$@"
fi
exec "$REAL_PERL" "$@"
SH
  chmod +x "$dir/fakebin/perl"
  mv "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/autoarm-implementation.sh"
  cat > "$dir/bin/fm-claude-stop-autoarm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/entry-starts"
exec "$FM_HOME/bin/autoarm-implementation.sh" "$@"
SH
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh"
  FM_HOME="$dir" REAL_PERL="$real_perl" PATH="$dir/fakebin:$PATH" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$FM_HOME/bin/fm-claude-stop-autoarm.sh" </dev/null
  ' > "$dir/harness.out" 2>&1 & harness=$!
  child=
  trap 'touch "$dir/release-child"; kill "$harness" ${child:+"$child"} 2>/dev/null || true; fm_test_cleanup' EXIT
  for i in $(seq 1 200); do [ -s "$dir/fork-child" ] && break; sleep 0.1; done
  assert_present "$dir/fork-child" "fork barrier was not reached"
  read -r child transport < "$dir/fork-child"
  kill -KILL "$transport" || fail "could not kill the recorded fork parent"
  wait "$harness" || status=$?
  expect_code 137 "$status" "fixture transport must actually die"
  touch "$dir/release-child"
  for i in $(seq 1 100); do bash -c '. "$1"; fm_pid_alive "$2"' _ "$dir/bin/fm-wake-lib.sh" "$child" || break; sleep 0.1; done
  bash -c '. "$1"; fm_pid_alive "$2"' _ "$dir/bin/fm-wake-lib.sh" "$child" && fail "orphaned pre-init owner did not retire"
  [ "$(wc -l < "$dir/entry-starts" | tr -d ' ')" = 1 ] || fail "orphaned child entered owner startup with a replacement parent"
  assert_absent "$dir/state/.claude-autoarm-epoch" "orphaned child claimed a generation"
  trap fm_test_cleanup EXIT
  pass "auto-arm: transport death before child initialization refuses owner startup"
}


test_recovery_owner_retries_keep_the_generation_fence() {
  local dir out status=0
  dir=$(make_primary_dir "$TMP_ROOT/recovery-owner-budget")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  printf 'epoch=1 owner_pid=9999999 outcome=arming updated_at=1\ndead-owner\n' > "$dir/state/.claude-autoarm-epoch"
  cat > "$dir/config/x-mode.env" <<'SH'
pgid=$(ps -o pgid= -p "$$" | tr -d '[:space:]')
[ "$pgid" = "$$" ] || exit 1
printf '%s\n' "$$" >> "$FM_HOME/state/killed-owners"
kill -KILL -- "-$$"
SH
  out=$(FM_CLAUDE_AUTOARM_EXPECTED_GEN=1 run_autoarm "$dir" 2>/dev/null) || status=$?
  expect_code 2 "$status" "recovery transport must exhaust its own bounded owner retry budget"
  [ "$(wc -l < "$dir/state/killed-owners" | tr -d ' ')" -eq 2 ] || fail "recovery transport abandoned its retry budget after the first owner death"
  [ "$(epoch_field "$dir" epoch)" = 4 ] || fail "recovery retries lost their generation fence"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "recovery owner deaths stranded arming"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "recovery retries lost durable failure evidence"
  assert_contains "$out" 'auto-arm FAILED' "recovery transport lost the bounded failure wake"
  pass "auto-arm: recovery owner retries advance only their own generation fence and finish bounded"
}

test_session_replacement_binds_new_recovery_monitor_and_survives_transport_death() {
  local dir harness owner_before owner_after transport_after i status=0
  dir=$(make_primary_dir "$TMP_ROOT/session-replacement-recovery")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat > "$dir/config/x-mode.env" <<'SH'
if [ ! -e "$FM_HOME/owner-before-held" ]; then
  printf '%s\n' "$$" > "$FM_HOME/owner-before-held"
  while [ ! -e "$FM_HOME/release-before" ]; do sleep 0.05; done
elif [ ! -e "$FM_HOME/owner-after-held" ]; then
  printf '%s\n' "$$" > "$FM_HOME/owner-after-held"
  while [ ! -e "$FM_HOME/release-after" ]; do sleep 0.05; done
fi
SH
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    p_before="{\"session_id\":\"sess-before\",\"stop_hook_active\":false}"
    p_after="{\"session_id\":\"sess-after\",\"stop_hook_active\":false}"
    printf "%s\n" "$p_before" | FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/ordinary-before.out" 2>&1 & ordinary_before=$!
    printf "%s\n" "$p_before" | "$FM_HOME/bin/fm-claude-stop-recovery.sh" > "$FM_HOME/recovery-before.out" 2>&1 & recovery_before=$!
    while [ ! -s "$FM_HOME/owner-before-held" ] || [ "$(cat "$FM_HOME/state/.claude-autoarm-recovery-sess-before.lock/claude-session" 2>/dev/null)" != "sess-before" ]; do
      sleep 0.05
    done
    printf "%s\n" "$p_after" | FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/ordinary-after.out" 2>&1 & ordinary_after=$!
    printf "%s\n" "$p_after" | "$FM_HOME/bin/fm-claude-stop-recovery.sh" > "$FM_HOME/recovery-after.out" 2>&1 & recovery_after=$!
    wait "$ordinary_after"; printf "%s\n" "$?" > "$FM_HOME/ordinary-after.rc"
    wait "$recovery_after"; rc=$?
    touch "$FM_HOME/release-before" "$FM_HOME/release-after"
    wait "$ordinary_before"; printf "%s\n" "$?" > "$FM_HOME/ordinary-before.rc"
    wait "$recovery_before"; printf "%s\n" "$?" > "$FM_HOME/recovery-before.rc"
    exit "$rc"
  ' > "$dir/harness.out" 2>&1 &
  harness=$!
  owner_before=
  owner_after=
  trap 'touch "$dir/release-before" "$dir/release-after"; kill "$harness" ${owner_before:+"$owner_before"} ${owner_after:+"$owner_after"} 2>/dev/null || true; fm_test_cleanup' EXIT
  for i in $(seq 1 200); do
    [ -s "$dir/owner-after-held" ] \
      && [ "$(cat "$dir/state/.claude-autoarm-recovery-sess-after.lock/claude-session" 2>/dev/null)" = "sess-after" ] \
      && break
    sleep 0.1
  done
  assert_present "$dir/owner-after-held" "new session never reached its held arming generation"
  [ "$(cat "$dir/state/.claude-autoarm-recovery-sess-after.lock/claude-session" 2>/dev/null)" = "sess-after" ] \
    || fail "new session did not acquire its own recovery monitor"
  owner_before=$(cat "$dir/owner-before-held")
  owner_after=$(cat "$dir/owner-after-held")
  transport_after=$(epoch_field "$dir" transport_pid)
  [ -n "$transport_after" ] && [ "$transport_after" != "$owner_after" ] \
    || fail "new session generation did not bind its separate transport"
  kill -KILL "$transport_after" || fail "could not kill new session notification transport"
  touch "$dir/release-after"
  for i in $(seq 1 300); do
    kill -0 "$harness" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$harness" 2>/dev/null && fail "new session recovery monitor never delivered its wake"
  wait "$harness" || status=$?
  expect_code 2 "$status" "new session recovery monitor must return the recovered wake"
  [ "$(cat "$dir/ordinary-after.rc")" = 137 ] || fail "new session ordinary transport was not killed"
  [ "$(cat "$dir/recovery-before.rc")" = 0 ] || fail "earlier session monitor woke the abandoned conversation"
  [ ! -s "$dir/recovery-before.out" ] || fail "earlier session monitor emitted output: $(cat "$dir/recovery-before.out")"
  [ "$(cat "$dir/ordinary-before.rc")" = 0 ] || fail "superseded earlier session owner did not exit 0"
  [ ! -s "$dir/ordinary-before.out" ] || fail "superseded earlier session owner emitted output"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "new session transport death did not commit outcome=rewake"
  [ "$(epoch_field "$dir" claude_session)" = "sess-after" ] \
    || fail "recovered wake did not preserve the new session id: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  assert_contains "$(cat "$dir/recovery-after.out")" 'fixture-win actionable' "new session monitor lost the wake"
  trap fm_test_cleanup EXIT
  pass "auto-arm: session replacement acquires a new recovery monitor and recovers transport death on the new conversation"
}

test_late_earlier_session_recovery_hook_does_not_evict_current_monitor() {
  local dir harness owner_after transport_after monitor_after_pid i status=0
  dir=$(make_primary_dir "$TMP_ROOT/late-earlier-recovery")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  cat > "$dir/config/x-mode.env" <<'SH'
if [ ! -e "$FM_HOME/owner-after-held" ]; then
  printf '%s\n' "$$" > "$FM_HOME/owner-after-held"
  while [ ! -e "$FM_HOME/release-after" ]; do sleep 0.05; done
fi
SH
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    p_before="{\"session_id\":\"sess-before\",\"stop_hook_active\":false}"
    p_after="{\"session_id\":\"sess-after\",\"stop_hook_active\":false}"
    printf "%s\n" "$p_after" | FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/ordinary-after.out" 2>&1 & ordinary_after=$!
    printf "%s\n" "$p_after" | "$FM_HOME/bin/fm-claude-stop-recovery.sh" > "$FM_HOME/recovery-after.out" 2>&1 & recovery_after=$!
    while [ ! -s "$FM_HOME/owner-after-held" ] \
      || [ "$(cat "$FM_HOME/state/.claude-autoarm-recovery-sess-after.lock/claude-session" 2>/dev/null)" != "sess-after" ]; do
      sleep 0.05
    done
    printf "%s\n" "$p_before" | "$FM_HOME/bin/fm-claude-stop-recovery.sh" > "$FM_HOME/recovery-before.out" 2>&1 & recovery_before=$!
    while [ "$(cat "$FM_HOME/state/.claude-autoarm-recovery-sess-before.lock/claude-session" 2>/dev/null)" != "sess-before" ]; do
      sleep 0.05
    done
    : > "$FM_HOME/late-before-started"
    wait "$ordinary_after"; printf "%s\n" "$?" > "$FM_HOME/ordinary-after.rc"
    wait "$recovery_after"; rc=$?
    touch "$FM_HOME/release-after" "$FM_HOME/state/.afk"
    wait "$recovery_before"; printf "%s\n" "$?" > "$FM_HOME/recovery-before.rc"
    rm -f "$FM_HOME/state/.afk"
    exit "$rc"
  ' > "$dir/harness.out" 2>&1 &
  harness=$!
  owner_after=
  trap 'touch "$dir/release-after" "$dir/state/.afk"; kill "$harness" ${owner_after:+"$owner_after"} 2>/dev/null || true; fm_test_cleanup' EXIT
  for i in $(seq 1 200); do
    [ -e "$dir/late-before-started" ] && break
    sleep 0.1
  done
  assert_present "$dir/late-before-started" "late earlier-session recovery hook never started"
  [ "$(cat "$dir/state/.claude-autoarm-recovery-sess-after.lock/claude-session" 2>/dev/null)" = "sess-after" ] \
    || fail "late earlier-session recovery hook displaced the current session monitor lock"
  monitor_after_pid=$(cat "$dir/state/.claude-autoarm-recovery-sess-after.lock/pid" 2>/dev/null || true)
  if ! { [ -n "$monitor_after_pid" ] && kill -0 "$monitor_after_pid" 2>/dev/null; }; then
    fail "current session recovery monitor stopped when the late earlier-session hook arrived"
  fi
  owner_after=$(cat "$dir/owner-after-held")
  transport_after=$(epoch_field "$dir" transport_pid)
  if [ -z "$transport_after" ] || [ "$transport_after" = "$owner_after" ]; then
    fail "current session generation did not bind its separate transport"
  fi
  kill -KILL "$transport_after" || fail "could not kill current session notification transport"
  touch "$dir/release-after"
  for i in $(seq 1 300); do
    kill -0 "$harness" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$harness" 2>/dev/null && fail "current session recovery monitor never delivered its wake after late earlier-session hook"
  wait "$harness" || status=$?
  expect_code 2 "$status" "current session recovery monitor must return the recovered wake"
  [ "$(cat "$dir/ordinary-after.rc")" = 137 ] || fail "current session ordinary transport was not killed"
  [ "$(cat "$dir/recovery-before.rc")" = 0 ] || fail "late earlier-session monitor woke the abandoned conversation"
  [ ! -s "$dir/recovery-before.out" ] || fail "late earlier-session monitor emitted output: $(cat "$dir/recovery-before.out")"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "current session transport death did not commit outcome=rewake"
  [ "$(epoch_field "$dir" claude_session)" = "sess-after" ] \
    || fail "recovered wake did not preserve the current session id: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  assert_contains "$(cat "$dir/recovery-after.out")" 'fixture-win actionable' "current session monitor lost the wake"
  trap fm_test_cleanup EXIT
  pass "auto-arm: a delayed earlier-session recovery hook cannot evict the current session monitor or block transport-death recovery"
}

test_stopfailure_registered_hooks_recover_killed_transport() {
  local dir harness owner transport i status=0 autoarm_cmd recovery_cmd fail_payload
  dir=$(make_primary_dir "$TMP_ROOT/stopfailure-killed-transport")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  autoarm_cmd=$(jq -r '.hooks.StopFailure[0].hooks[0].command // empty' "$ROOT/.claude/settings.json")
  recovery_cmd=$(jq -r '.hooks.StopFailure[0].hooks[1].command // empty' "$ROOT/.claude/settings.json")
  assert_contains "$autoarm_cmd" "FM_CLAUDE_AUTOARM_REQUIRE_RECOVERY=1" "StopFailure auto-arm hook must require recovery readiness"
  assert_contains "$recovery_cmd" "fm-claude-stop-recovery.sh" "StopFailure must register the independent recovery sibling"
  fail_payload='{"session_id":"sess-stopfail","hook_event_name":"StopFailure","error":"connection_failed","transcript_path":"/tmp/sess.jsonl"}'
  cat > "$dir/config/x-mode.env" <<'SH'
if [ ! -e "$FM_HOME/owner-held" ]; then
  printf '%s\n' "$$" > "$FM_HOME/owner-held"
  while [ ! -e "$FM_HOME/release-owner" ]; do sleep 0.1; done
fi
SH
  assert_absent "$dir/state/.claude-autoarm-recovery-sess-stopfail.lock" "fixture must start with no existing monitor"
  FM_HOME="$dir" CLAUDE_PROJECT_DIR="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "$3" | bash -c "$1" > "$FM_HOME/ordinary.out" 2>&1 & ordinary=$!
    printf "%s\n" "$3" | bash -c "$2" > "$FM_HOME/recovery.out" 2>&1 & recovery=$!
    wait "$ordinary"; printf "%s\n" "$?" > "$FM_HOME/ordinary.rc"
    wait "$recovery"; rc=$?
    touch "$FM_HOME/release-owner"
    exit "$rc"
  ' _ "$autoarm_cmd" "$recovery_cmd" "$fail_payload" > "$dir/harness.out" 2>&1 &
  harness=$!
  owner=
  trap 'touch "$dir/release-owner"; kill "$harness" ${owner:+"$owner"} 2>/dev/null || true; fm_test_cleanup' EXIT
  for i in $(seq 1 200); do
    [ -s "$dir/owner-held" ] && [ -e "$dir/state/.claude-autoarm-recovery-sess-stopfail.lock/pid" ] && break
    sleep 0.1
  done
  assert_present "$dir/owner-held" "StopFailure ordinary hook never reached its held arming generation"
  assert_present "$dir/state/.claude-autoarm-recovery-sess-stopfail.lock/pid" "StopFailure recovery sibling did not start"
  owner=$(cat "$dir/owner-held")
  transport=$(epoch_field "$dir" transport_pid)
  [ -n "$transport" ] && [ "$transport" != "$owner" ] || fail "StopFailure generation did not bind its separate transport"
  kill -KILL "$transport" || fail "could not kill StopFailure notification transport"
  kill -0 "$owner" 2>/dev/null || fail "transport kill also killed the isolated StopFailure owner"
  for i in $(seq 1 300); do
    kill -0 "$harness" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$harness" 2>/dev/null && fail "StopFailure recovery sibling never delivered its wake"
  wait "$harness" || status=$?
  expect_code 2 "$status" "StopFailure recovery transport must return the recovered wake"
  [ "$(cat "$dir/ordinary.rc")" = 137 ] || fail "StopFailure ordinary transport was not killed"
  [ "$(epoch_field "$dir" epoch)" -eq 2 ] || fail "StopFailure recovery failed to take one successor generation"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "StopFailure transport death left an abandoned arming generation"
  assert_present "$dir/state/.claude-autoarm-stopfailure-rewake" "StopFailure recovery did not record the StopFailure cooldown marker"
  assert_contains "$(cat "$dir/recovery.out")" 'fixture-win actionable' "StopFailure recovery lost the wake"
  for i in $(seq 1 100); do kill -0 "$owner" 2>/dev/null || break; sleep 0.1; done
  kill -0 "$owner" 2>/dev/null && fail "superseded detached StopFailure owner did not retire"
  trap fm_test_cleanup EXIT
  pass "auto-arm: tracked StopFailure hooks require recovery readiness and survive transport death from a cold home"
}

test_recovery_owner_retries_keep_the_generation_fence
test_session_replacement_binds_new_recovery_monitor_and_survives_transport_death
test_late_earlier_session_recovery_hook_does_not_evict_current_monitor
test_stopfailure_registered_hooks_recover_killed_transport

test_recovery_does_not_replace_concurrent_rewake
test_recovery_reclaims_reused_monitor_pid
test_missing_monitor_uses_bounded_failure_episode
test_transport_death_before_child_initialization

test_recovery_hook_closes_with_normal_delivery
test_recovery_hook_survives_notification_transport_death
test_killed_owner_recovers_without_another_stop
test_killed_owner_group_recovers_and_repeated_death_is_bounded
test_inert_in_child_worktree
test_inert_without_session_lock
test_reclaims_stale_session_lock_before_arming
test_reclaims_zombie_session_lock_before_arming
test_inert_when_lock_held_by_other_harness
test_inert_when_afk
test_stale_lock_recovery_preserves_afk_and_need_gates
test_resolves_outermost_claude_pid_in_nested_bgspare_chain
test_inert_when_fleet_idle
test_actionable_close_rewakes_with_reason
test_actionable_close_with_live_successor_rewakes_once
test_stopfailure_close_rewakes_paced_per_cooldown
test_stopfailure_failure_continuations_are_paced
test_stopfailure_paced_rewake_honors_afk_and_need_after_wait
test_attached_cycle_end_starts_handling_successor
test_unconfirmed_handling_successor_still_rewakes
test_failed_close_rewakes_with_failure_banner
test_failed_cycles_notify_once_and_keep_retrying
test_failure_notice_marker_write_refuses_delivery_and_retries
test_unverified_clean_close_exhausts_retries
test_silent_arm_exit_has_bounded_backoff
test_unexpected_hook_exit_recovers_owned_generation
test_exit_recovery_attaches_to_healthy_watcher
test_healthy_watcher_is_attached_and_delivers_wake late
test_healthy_watcher_is_attached_and_delivers_wake already
test_post_alarm_actionable_close_is_suppressed
test_verified_attachment_wake_resets_episode
test_positive_recovery_budget_contention_preserves_episode
test_owner_mutex_contention_preserves_failure_episode_reset
test_arms_for_x_mode_poll_need_without_inflight
test_arms_for_registered_custom_check_without_inflight
test_single_flight_admits_exactly_one_owner
test_term_mid_arm_commits_failure_and_rewakes
test_replacement_retires_interrupted_session_episode
test_reused_identity_with_new_session_retires_interrupted_episode
test_same_session_lock_move_preserves_interrupted_episode
test_missing_lock_interruption_is_silent
test_signal_session_identity_proof
test_abandoned_owner_claim_is_reclaimed_and_rearms
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting
test_arming_claim_with_fresh_beacon_is_never_reclaimed
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed
test_claim_not_named_by_the_ledger_is_never_reclaimed
test_pid_reused_arming_claim_is_reclaimed_and_rearms
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms
test_identity_matched_arming_claim_is_never_reclaimed
test_terminal_check_claim_is_never_reclaimed
test_stuck_live_legacy_owner_is_retired_and_reclaimed
test_stopped_legacy_owner_is_reclaimed_with_term_pending
test_open_generation_claim_defers_without_any_lock
test_stuck_generation_claim_is_superseded_and_rearms
test_orphaned_claim_from_dead_session_is_superseded_by_replacement
test_resumed_same_id_session_supersedes_the_orphan
test_recycled_bridge_claim_stays_open_on_anchor_match
test_transportless_legacy_claim_needs_holder_ancestry
test_session_lock_absence_follows_the_entry_binding
test_identityless_ledger_never_defers
test_superseded_owner_never_reinvokes_the_arm
test_superseded_owner_goes_silent_and_never_double_translates
test_open_claim_from_an_earlier_session_is_superseded
test_need_vanished_mid_cycle_closes_quietly
test_afk_mid_cycle_suppresses_rewake
test_active_in_marked_secondmate_home
test_long_poll_grace_reaches_arm_wrapper
test_host_off_flag_keeps_the_arm
test_host_absent_flag_runs_the_host
test_host_boundary_rewakes_with_the_host_line
test_host_handback_under_away_record_is_not_a_return
test_host_handback_beside_a_quiet_record_carries_no_away_note
test_plain_arm_banner_keeps_its_wake_line_cap
test_host_handback_carries_every_host_line
test_host_stand_down_is_silent
test_host_branch_outcome_rewakes_after_the_need_vanished
test_host_benign_rewake_refusal_opens_no_failure_episode
test_host_lost_handback_notifies_once_per_episode
test_host_lost_announced_handback_notifies_once_per_episode
test_real_arm_wake_preserves_attended_alarm() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/real-arm-alarm")
  : > "$dir/state/task.meta"
  # A genuine recorded episode: the hook fails, committing the epoch
  # generation record and an empty failure notice for the arm to observe.
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the failing arm must open a failure episode"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the failing arm recorded no failure episode"
  cp "$ROOT/bin/fm-watch-arm.sh" "$dir/bin/fm-watch-arm.sh"
  cat > "$dir/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
printf 'signal: fixture fast wake\n'
exit 0
SH
  chmod +x "$dir/bin/fm-watch.sh"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  out=$(FM_HOME="$dir" bash "$dir/bin/fm-watch-arm.sh" 2>&1); status=$?
  expect_code 0 "$status" "a real arm that delivers a wake must succeed"
  assert_contains "$out" "signal: fixture fast wake" "the real arm lost its wake"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a delivered wake left the failure notice"
  assert_absent "$dir/state/.turnend-claude-blocks" "a delivered wake left the spent block budget"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "a delivered wake retired the attended alarm"
  pass "auto-arm: a real arm delivery retires the notice but preserves the attended alarm"
}

test_real_arm_wake_preserves_attended_alarm
test_manual_rearm_clears_episode_and_next_stop_succeeds
test_delayed_arm_success_preserves_newer_episode
test_arm_success_yields_to_episode_writer_lock
test_snapshot_retries_across_concurrent_episode
test_attached_delivery_retries_reset_after_contention
test_slow_quiet_host_cycles_retry_within_quiet_bound
test_persistently_quiet_host_fails_after_quiet_bound
test_host_crash_is_retried_then_reported
test_arguments_never_arm
test_fm_lock_status_still_works_with_shared_lib
test_stands_down_only_on_pi_code_transcript_path
