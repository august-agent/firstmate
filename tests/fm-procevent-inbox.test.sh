#!/usr/bin/env bash
# Behavior tests for process-event result numbering and retention: a result
# number is never reused, and only results handled long ago are ever deleted.
# Everything runs through the public runner against private temporary homes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# The large fixture holds about 340,000 files, enough for a few concurrent runs
# to exhaust the inodes of a shared in-memory /tmp.
export TMPDIR="${TMPDIR:-/var/tmp}"
TMP_ROOT=$(fm_test_tmproot fm-procevent-inbox-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
OLD=$(( $(date +%s) - 3 * 86400 ))

# An adapter with no optional command, so every capture stays unhandled until
# the test acknowledges it.
ADAPTERS="$TMP_ROOT/adapters"
mkdir -p "$ADAPTERS/bin"
printf '#!/usr/bin/env bash\nexit 2\n' > "$ADAPTERS/bin/fm-procevent-plain.sh"
chmod +x "$ADAPTERS/bin/fm-procevent-plain.sh"

pe() { FM_ROOT_OVERRIDE="$ADAPTERS" FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }

new_home() {  # <home> [<source-id> <argv>...]
  mkdir -p "$1/state"
  chmod 0700 "$1/state"
  fm_test_track_procevent_home "$1"
  [ "$#" -eq 1 ] || pe "$1" register plain "$2" -- "${@:3}" >/dev/null || fail "cannot register $2"
}
capture() {  # <home> <source-id>: print the number the runner gave the capture
  local out
  out=$(pe "$1" start "$2" 2>/dev/null) || fail "capture failed for $2: $out"
  out=$(printf '%s\n' "$out" | sed -n "s|^captured: .*/$2\.\([0-9]*\)\.result\$|\1|p")
  [ -n "$out" ] || fail "no capture was reported for $2"
  printf '%s\n' "$out"
}
inbox() { printf '%s/state/procevent-inbox\n' "$1"; }
handle_and_age() {  # <home> <source-id> <sequence>...
  local home=$1 id=$2 seq
  shift 2
  for seq in "$@"; do
    pe "$home" handled "$id" "$seq" >/dev/null || fail "cannot handle $id $seq"
    fm_touch_epoch "$OLD" "$(inbox "$home")/$id.$seq.handled"
  done
}
# Results as an earlier release left them: files only, no numbering state.
legacy_result() {  # <home> <source-id> <sequence> [handled]
  local base
  base="$(inbox "$1")/$2.$3"
  (umask 077; mkdir -p "$(inbox "$1")"; printf 'r%s\n' "$3" > "$base.result"; printf 'plain\n' > "$base.adapter")
  [ "${4:-}" != handled ] || { (umask 077; : > "$base.handled"); fm_touch_epoch "$OLD" "$base.handled"; }
}
pruned() {  # <home>: run one reconcile and print how many results it pruned
  local out
  out=$(pe "$1" reconcile 2>/dev/null)
  printf '%s\n' "${out##*pruned=}"
}
pending() { bash -c '. "$1/bin/fm-procevent-lib.sh"; fm_procevent_pending "$2/state"' _ "$ROOT" "$1"; }
files_of() {  # <home> <source-id> <sequence>: names left for that result
  (cd "$(inbox "$1")" && find . -name "$2.$3.*" | sort)
}

# --- numbering survives a prune ----------------------------------------------
H="$TMP_ROOT/numbering"; new_home "$H" num-src printf 'payload\n'
for expected in 1 2 3; do
  [ "$(capture "$H" num-src)" = "$expected" ] || fail "capture $expected was misnumbered"
done
handle_and_age "$H" num-src 1 2 3
for sidecar in owner-task extension host-error; do printf 'x\n' > "$(inbox "$H")/num-src.1.$sidecar"; done
pe "$H" retire num-src >/dev/null || fail "cannot retire the numbering source"
[ "$(pruned "$H")" = 3 ] || fail "three results handled three days ago were not pruned"
[ -z "$(files_of "$H" num-src '*')" ] || fail "pruning left files behind: $(files_of "$H" num-src '*')"
pe "$H" register plain num-src -- printf 'payload\n' >/dev/null || fail "cannot re-register the source"
[ "$(capture "$H" num-src)" = 4 ] || fail "a number was reused after every earlier result was pruned"
pass "numbering continues after a prune, across retirement and re-registration"

out=$(pe "$H" handled num-src 2) || fail "acknowledging a pruned result failed"
assert_contains "$out" "already-handled: num-src 2" "a pruned result was not reported as already handled"
[ -z "$(files_of "$H" num-src 2)" ] || fail "acknowledging a pruned result recreated files for it"
if pe "$H" handled num-src 9 >/dev/null 2>&1; then fail "a number never captured was accepted as handled"; fi
pass "a pruned result stays acknowledged and a future number does not"

# --- only old, handled results go --------------------------------------------
H="$TMP_ROOT/unhandled"; new_home "$H" keep-src printf 'payload\n'
for _ in 1 2 3; do capture "$H" keep-src >/dev/null; done
handle_and_age "$H" keep-src 1
pe "$H" handled keep-src 3 >/dev/null
fm_touch_epoch "$OLD" "$(inbox "$H")"/keep-src.2.* "$(inbox "$H")"/keep-src.3.result
pe "$H" retire keep-src >/dev/null
[ "$(pruned "$H")" = 1 ] || fail "pruning did not take exactly the one old handled result"
[ -z "$(files_of "$H" keep-src 1)" ] || fail "the old handled result survived"
[ "$(pending "$H")" = "$(inbox "$H")/keep-src.2.result" ] || fail "an old unhandled result was lost"
assert_present "$(inbox "$H")/keep-src.2.adapter" "the unhandled result lost its adapter record"
assert_present "$(inbox "$H")/keep-src.3.result" "a result handled only just now was pruned for its capture age"
pass "an unhandled result survives at any age, and retention counts from handling"

# --- a stop between any two steps ---------------------------------------------
H="$TMP_ROOT/crash"; new_home "$H" cut-src printf 'payload\n'
mark="$(inbox "$H")/.cut-src.high-water"
capture "$H" cut-src >/dev/null
cp "$mark" "$TMP_ROOT/mark-1"
capture "$H" cut-src >/dev/null
# Stopped after result 2 was committed and before the mark followed it.
cp "$TMP_ROOT/mark-1" "$mark"
[ "$(capture "$H" cut-src)" = 3 ] || fail "a capture stopped before raising the mark let its number be reused"
cp "$TMP_ROOT/mark-1" "$mark"
handle_and_age "$H" cut-src 1 2 3
pe "$H" retire cut-src >/dev/null
# Every step of the prune is a point it could stop at, so after each one a
# number with no file left must already be covered by the mark.
STEPS="$TMP_ROOT/steps"; mkdir -p "$STEPS"
cat > "$STEPS/perl" <<STEP
#!/usr/bin/env bash
"$(command -v perl)" "\$@"
rc=\$?
for n in 1 2 3; do
  set -- "$(inbox "$H")/cut-src.\$n".*
  [ -e "\$1" ] || [ "\$(cat "$mark")" -ge "\$n" ] || echo "\$n" >> "$STEPS/uncovered"
done
echo step >> "$STEPS/count"
exit "\$rc"
STEP
chmod +x "$STEPS/perl"
[ "$(PATH="$STEPS:$PATH" pruned "$H")" = 3 ] || fail "results above a lagging mark were not pruned"
[ -s "$STEPS/count" ] || fail "no step of the prune was observed"
assert_absent "$STEPS/uncovered" "a number lost its files before the mark covered it"
pe "$H" register plain cut-src -- printf 'payload\n' >/dev/null
[ "$(capture "$H" cut-src)" = 4 ] || fail "pruning above a lagging mark let a number be reused"
pass "a stop between committing a result and raising the mark never reuses a number"

pe "$H" retire cut-src >/dev/null
handle_and_age "$H" cut-src 4
gone=
seq=5
for suffix in result adapter owner-task extension host-error; do
  gone="$gone $suffix"
  legacy_result "$H" cut-src "$seq" handled
  for sidecar in owner-task extension host-error; do printf 'x\n' > "$(inbox "$H")/cut-src.$seq.$sidecar"; done
  for step in $gone; do rm -f "$(inbox "$H")/cut-src.$seq.$step"; done
  [ -z "$(pending "$H")" ] || fail "a prune stopped after removing$gone left a result that looks unhandled"
  seq=$((seq + 1))
done
[ "$(pruned "$H")" = 6 ] || fail "a later pass did not finish the interrupted prunes"
[ -z "$(files_of "$H" cut-src '*')" ] || fail "an interrupted prune was not finished: $(files_of "$H" cut-src '*')"
pe "$H" register plain cut-src -- printf 'payload\n' >/dev/null
[ "$(capture "$H" cut-src)" = 10 ] || fail "a number was reused after interrupted prunes"
pass "a prune stopped at any step is finished later and never resurfaces a result"

# A real interruption: a sidecar that cannot be removed stops the pass midway.
handle_and_age "$H" cut-src 10
rm -f "$(inbox "$H")/cut-src.10.adapter"
mkdir "$(inbox "$H")/cut-src.10.adapter"
pe "$H" retire cut-src >/dev/null
[ "$(pruned "$H")" = 0 ] || fail "a result that could not be fully removed was counted as pruned"
assert_absent "$(inbox "$H")/cut-src.10.result" "the interrupted prune did not start with the result"
assert_present "$(inbox "$H")/cut-src.10.handled" "the interrupted prune dropped the handled marker before it finished"
rmdir "$(inbox "$H")/cut-src.10.adapter"
[ "$(pruned "$H")" = 1 ] || fail "the interrupted prune was not finished once it could be"
[ -z "$(files_of "$H" cut-src '*')" ] || fail "the finished prune left files: $(files_of "$H" cut-src '*')"
pass "a prune that fails midway keeps the handled marker until everything else is gone"

# --- an inbox from before the mark existed -------------------------------------
H="$TMP_ROOT/legacy"; new_home "$H" legacy.src-1 printf 'payload\n'
for seq in 3 7 12; do legacy_result "$H" legacy.src-1 "$seq" handled; done
legacy_result "$H" legacy 40
[ "$(capture "$H" legacy.src-1)" = 13 ] || fail "numbering did not start above the highest existing result"
pass "an existing inbox is numbered on from its highest result, not from the first gap"

# A runner started by an earlier release counts from 1, so its source must not
# be pruned until something that honours the mark has replaced it.
H="$TMP_ROOT/upgrade"
release="$TMP_ROOT/upgrade-release"
# shellcheck disable=SC2016 # Expanded by the source command, not here.
new_home "$H" busy-src bash -c 'while [ ! -e "$1" ]; do [ "$SECONDS" -lt 60 ] || exit 75; sleep 0.05; done; echo done' _ "$release"
legacy_result "$H" busy-src 1 handled
legacy_result "$H" idle-src 1 handled
pe "$H" start busy-src >/dev/null 2>&1 & runner=$!
for _ in $(seq 1 200); do [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/busy-src.claim" ] || break; sleep 0.05; done
[ -e "$FM_PROCEVENT_CLAIM_ROOT/busy-src.claim" ] || fail "the blocked source never took its claim"
[ "$(pruned "$H")" = 1 ] || fail "only the unclaimed source should have been pruned"
assert_present "$(inbox "$H")/busy-src.1.result" "a source whose runner may count from 1 was pruned"
assert_absent "$(inbox "$H")/idle-src.1.result" "a source with no runner was not pruned"
: > "$release"
wait "$runner" || fail "the blocked source did not complete"
assert_present "$(inbox "$H")/busy-src.2.result" "the blocked source was misnumbered"
pe "$H" retire busy-src >/dev/null
[ "$(pruned "$H")" = 1 ] || fail "the source was not pruned once its runner had honoured the mark"
assert_absent "$(inbox "$H")/busy-src.1.result" "the replaced runner's source kept its old handled result"
pass "a source is pruned only once no runner can be counting from 1"

# --- unreadable numbering stops the source before it is polled -----------------
H="$TMP_ROOT/unreadable"
polled="$TMP_ROOT/unreadable-polled"
# shellcheck disable=SC2016 # Expanded by the source command, not here.
new_home "$H" bad-src bash -c 'echo polled > "$1"; echo payload' _ "$polled"
legacy_result "$H" bad-src 1 handled
printf 'not a number\n' > "$(inbox "$H")/.bad-src.high-water"
if out=$(pe "$H" start bad-src 2>&1); then fail "a source with unreadable numbering was started: $out"; fi
assert_contains "$out" "cannot derive the next result number: bad-src" "the refusal did not name its cause"
assert_absent "$polled" "a source was polled although its result could not be numbered"
pe "$H" retire bad-src >/dev/null
[ "$(pruned "$H")" = 0 ] || fail "a source with unreadable numbering was pruned"
pass "unreadable numbering stops a source before its result is consumed"

# --- a condition watch retired after its outcome was pruned --------------------
H="$TMP_ROOT/when"; mkdir -p "$H/state"; chmod 0700 "$H/state"; fm_test_track_procevent_home "$H"
when() { FM_HOME="$H" "$ROOT/bin/fm-procevent-when.sh" "$@"; }
when arm once --interval 1 --condition true --action true >/dev/null 2>&1 \
  || fail "cannot arm the condition watch"
FM_HOME="$H" "$ROOT/bin/fm-procevent.sh" start when-once >/dev/null 2>&1
assert_present "$(inbox "$H")/when-once.1.result" "the condition watch captured no outcome"
handle_and_age "$H" when-once 1
[ "$(pruned "$H")" = 1 ] || fail "the handled outcome was not pruned"
out=$(when retire once 2>&1) || fail "cannot retire the condition watch: $out"
assert_not_contains "$out" "no outcome was captured" "a pruned outcome was reported as never captured"
pass "retiring a condition watch still knows of an outcome that was pruned"

# --- a first run on a very large inbox ------------------------------------------
H="$TMP_ROOT/large"; new_home "$H" big-src printf 'payload\n'
(umask 077; mkdir -p "$(inbox "$H")")
perl -e '
  my ($base, $count, $old) = @ARGV;
  umask 077;
  for my $n (1..$count) {
    for my $suffix ($n == 500 ? qw(result adapter) : qw(result adapter handled)) {
      open(my $out, ">", "$base.$n.$suffix") or die "$base.$n.$suffix: $!";
      print {$out} "plain\n" if $suffix eq "adapter";
    }
    $n == 500 or utime($old, $old, "$base.$n.handled") or die $!;
  }
' "$(inbox "$H")/big-src" 113600 "$OLD" || fail "cannot build the large inbox"
large_files() { perl -e 'opendir(my $d, shift) or die; print scalar(grep { !/^\./ } readdir $d), "\n"' "$(inbox "$H")"; }
[ "$(large_files)" = 340799 ] || fail "the large inbox was not built as intended"
# Timed from the untouched inbox, so numbering it for the first time counts too.
SECONDS=0
[ "$(capture "$H" big-src)" = 113601 ] || fail "a large existing inbox was misnumbered"
elapsed=$SECONDS
pe "$H" retire big-src >/dev/null
before=$(large_files)
SECONDS=0
count=$(pruned "$H")
elapsed=$((elapsed + SECONDS))
[ "$count" = 2000 ] || fail "the first pass over a large inbox pruned $count results, not one batch of 2000"
[ "$((before - $(large_files)))" = 6000 ] || fail "one batch of results did not remove exactly its own files"
[ "$elapsed" -le 60 ] || fail "the first capture and pass over a large inbox took ${elapsed}s"
[ "$(pruned "$H")" = 2000 ] || fail "a second pass did not take the next batch"
[ "$(pending "$H" | head -1)" = "$(inbox "$H")/big-src.500.result" ] || fail "the unhandled result in the pruned range was lost"
pass "a first pass over about 340,000 files prunes one bounded batch"

# --- many small sources share the bound ------------------------------------------
H="$TMP_ROOT/many"; new_home "$H"
mkdir -p "$H/state/procevent"
for n in $(seq 1 20); do legacy_result "$H" "small-$n" 1 handled; done
[ "$(pruned "$H")" = 16 ] || fail "one pass did not stop at its bound on sources"
[ "$(pruned "$H")" = 4 ] || fail "the remaining sources were not pruned on the next pass"
[ "$(pruned "$H")" = 0 ] || fail "a drained inbox still reported pruning"
pass "a pass over many small sources is bounded and drains"

printf 'all fm-procevent-inbox tests passed\n'
