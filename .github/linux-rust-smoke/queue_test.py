"""Routing regressions without Docker or a live server; all queue state is synthetic."""
import pathlib
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKER = ROOT / "caos-tools/linux-rust/worker.sh"
DEFINITIONS = WORKER.read_text().split("\nround=0\n")[0]


def shell(body):
    return subprocess.run(
        ["bash", "-c", DEFINITIONS + "\n" + body],
        text=True, capture_output=True, timeout=15,
    )


class QueueTests(unittest.TestCase):
    def check(self, body):
        result = shell(body)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_saturated_calls_remain_reassignable_even_after_an_hour(self):
        self.check('''
sent=$((EPOCHSECONDS - 4000))
lines=("runs 1 a $sent $EPOCHSECONDS warm"
       "runs 2 b $sent $EPOCHSECONDS warm"
       "runs 3 c $sent $EPOCHSECONDS warm")
for call in {1..44}; do
  choose
  [ -z "$builder" ]
  [ "$patience" -gt "$((EPOCHSECONDS - sent))" ]
done
# Builder 2 completes before builder 1: the waiting call can take it.
lines=("${lines[0]}" "ended 2 $EPOCHSECONDS" "${lines[2]}")
choose
[ "$builder" = 2 ]
# Its CAS reservation is visible to the next independent caller.
lines+=("claim 2 next $EPOCHSECONDS")
choose
[ -z "$builder" ]
''')

    def test_unstarted_first_builder_is_not_treated_as_free(self):
        self.check('''
sent=$((EPOCHSECONDS - 200))
lines=("claim 1 delayed $sent")
choose
[ "$builder" != 1 ]
''')

    def test_cold_patience_and_three_builder_bound_are_preserved(self):
        self.check('''
sent=$EPOCHSECONDS
lines=("runs 1 a $((sent - 90)) $sent cold")
choose
[ -z "$builder" ]
[ "$patience" = 300 ]
sent=$((EPOCHSECONDS - 300))
choose
[ "$builder" = 2 ]
lines+=("claim 2 b $EPOCHSECONDS" "waited $EPOCHSECONDS")
choose
[ "$builder" = 3 ]
lines+=("claim 3 c $EPOCHSECONDS")
choose
[ -z "$builder" ]
''')

    def test_existing_smoke_routing_matrix(self):
        smoke = (ROOT / ".github/linux-rust-smoke/run.sh").read_text()
        cases = smoke.split("queues=0\n", 1)[1].split('in_image "$1" bash worker.sh', 1)[0]
        # Use the same routing cases as image CI without staging /cas or Docker.
        cases = cases.replace("RACE=1 builder_of", "builder_of")
        self.check('''
builder_of() {
  local expected="$1" age="$2" now=$EPOCHSECONDS line word
  shift 2
  sent=$((now - age))
  lines=()
  for line in "$@"; do
    local converted=""
    for word in $line; do
      if [[ "$word" =~ ^[0-9]+s$ ]]; then word=$((now - ${word%s})); fi
      converted+="$word "
    done
    lines+=("$converted")
  done
  choose
  [ "${builder:-wait}" = "$expected" ] || {
    echo "expected $expected got ${builder:-wait}: $age $*"; exit 1;
  }
}
''' + cases)

    def test_failed_reads_do_not_dispatch(self):
        self.check('''
refuse() { printf '%s\\n' "$1"; exit 0; }
caos() { if [ "$1" = hash ]; then echo abcdef0123456789; else echo DISPATCH >&2; exit 99; fi; }
read_queue() { return 1; }
send synthetic/build
''')
        result = shell('''
refuse() { echo "REFUSED $1"; exit 0; }
caos() { if [ "$1" = hash ]; then echo abcdef0123456789; else echo DISPATCH >&2; exit 99; fi; }
read_queue() { return 1; }
send synthetic/build
''')
        self.assertIn("REFUSED cannot read", result.stdout)
        self.assertNotIn("DISPATCH", result.stderr)

    def test_cas_exhaustion_does_not_dispatch(self):
        result = shell('''
refuse() { echo "REFUSED $1"; exit 0; }
caos() { if [ "$1" = hash ]; then echo abcdef0123456789; else echo DISPATCH >&2; exit 99; fi; }
read_queue() { lines=(); head=absent; }
write_queue() { return 1; }
sleep() { :; }
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("REFUSED cannot reserve", result.stdout)
        self.assertNotIn("DISPATCH", result.stderr)

    def test_failed_wait_does_not_dispatch(self):
        result = shell('''
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    put-object) echo waiter-commit ;;
    ref-set) return 0 ;;
    curry) echo continuation ;;
    ref-then) return 1 ;;
    *) echo DISPATCH >&2; exit 99 ;;
  esac
}
read_queue() {
  head=before
  lines=("runs 1 a $EPOCHSECONDS $EPOCHSECONDS warm")
}
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("REFUSED cannot wait", result.stdout)
        self.assertNotIn("DISPATCH", result.stderr)

    def test_oldest_waiter_claims_ahead_of_newer_contenders(self):
        self.check('''
now=$EPOCHSECONDS
old_sent=$((now - 600))
mid_sent=$((now - 300))
new_sent=$((now - 60))

# While all 3 builders are busy, waiters register in the queue and keep their id across rounds.
writes=()
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry) printf '%s\n' "$@" > /tmp/curry_args; echo continuation ;;
    ref-then) printf '%s\n' "$@" > /tmp/wait_args; return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 4000)) $now warm"
         "runs 2 b $((now - 3500)) $now warm"
         "runs 3 c $((now - 3100)) $now warm")
}
write_queue() { writes+=("$*"); head=h1; }
sent=$old_sent
call_id=w-old
send synthetic/build
grep -qx -- "--id=w-old" /tmp/curry_args
grep -qx -- "--expected=h1" /tmp/wait_args
[[ "${writes[-1]}" == *"waiter w-old $old_sent "* ]]

# When builder 2 finishes, oldest waiter claims it immediately while newer waiters yield.
lines=("runs 1 a $((now - 4000)) $now warm"
       "ended 2 $now"
       "runs 3 c $((now - 3100)) $now warm"
       "waiter w-old $old_sent $now"
       "waiter w-mid $mid_sent $now"
       "waiter w-new $new_sent $now")

sent=$new_sent; id=w-new; choose
[ -z "$builder" ]
sent=$mid_sent; id=w-mid; choose
[ -z "$builder" ]
sent=$old_sent; id=w-old; choose
[ "$builder" = 2 ]
# Oldest waiter drops its own waiter line when claiming, leaving newer waiters intact.
[[ "${kept[*]}" != *"w-old"* ]]
[[ "${kept[*]}" == *"waiter w-mid $mid_sent"* ]]
[[ "${kept[*]}" == *"waiter w-new $new_sent"* ]]

# Next completion: middle waiter is now oldest and claims ahead of newest waiter.
lines=("ended 1 $now"
       "claim 2 w-old $now"
       "runs 3 c $((now - 3100)) $now warm"
       "waiter w-mid $mid_sent $now"
       "waiter w-new $new_sent $now")
sent=$new_sent; id=w-new; choose
[ -z "$builder" ]
sent=$mid_sent; id=w-mid; choose
[ "$builder" = 1 ]
''')

    def test_stale_or_missed_head_waiter_falls_back_after_grace_window(self):
        self.check('''
now=$EPOCHSECONDS
# Within grace window (5s < 15s), second waiter yields to head waiter.
lines=("ended 1 $((now - 5))"
       "waiter w-1 $((now - 2000)) $((now - 10))"
       "waiter w-2 $((now - 1000)) $((now - 10))"
       "waiter w-3 $((now - 500)) $((now - 10))")
sent=$((now - 1000)); id=w-2; choose
[ -z "$builder" ]

# After 1x grace window (15s), second waiter claims while third waiter (needs 2x=30s) still yields.
lines=("ended 1 $((now - 15))"
       "waiter w-1 $((now - 2000)) $((now - 20))"
       "waiter w-2 $((now - 1000)) $((now - 20))"
       "waiter w-3 $((now - 500)) $((now - 20))")
sent=$((now - 500)); id=w-3; choose
[ -z "$builder" ]
sent=$((now - 1000)); id=w-2; choose
[ "$builder" = 1 ]

# After 2x grace window (30s), third waiter can also claim if both ahead missed it.
lines=("ended 1 $((now - 30))"
       "waiter w-1 $((now - 2000)) $((now - 35))"
       "waiter w-2 $((now - 1000)) $((now - 35))"
       "waiter w-3 $((now - 500)) $((now - 35))")
sent=$((now - 500)); id=w-3; choose
[ "$builder" = 1 ]

# Cancelled waiter whose heartbeat expired (>= WAITER_STALE) is pruned immediately.
lines=("ended 1 $now"
       "waiter w-dead $((now - 2000)) $((now - 301))"
       "waiter w-live $((now - 1000)) $((now - 10))")
sent=$((now - 1000)); id=w-live; choose
[ "$builder" = 1 ]
[[ "${kept[*]}" != *"w-dead"* ]]
''')

    def test_builder_exit_freed_line_enforces_grace_window_without_marking_warm(self):
        self.check('''
now=$EPOCHSECONDS
# Builder 1 exited cleanly (`freed`), so it has no `ended` line (cold), yet newer waiter yields.
lines=("freed 1 $((now - 2))"
       "waiter w-old $((now - 2000)) $((now - 50))"
       "waiter w-new $((now - 100)) $((now - 50))")
sent=$((now - 100)); id=w-new; choose
[ -z "$builder" ]
sent=$((now - 2000)); id=w-old; choose
[ "$builder" = 1 ]
''')

    def test_same_second_tie_break_is_total_order(self):
        self.check('''
now=$EPOCHSECONDS
lines=("ended 1 $now"
       "waiter 100-aaa $now $now"
       "waiter 100-bbb $now $now")
sent=$now; id=100-bbb; choose
[ -z "$builder" ]
sent=$now; id=100-aaa; choose
[ "$builder" = 1 ]
''')

    def test_waiter_registration_cas_contention_falls_back_to_wait(self):
        result = shell('''
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry) echo continuation ;;
    ref-then) echo "WAITED"; exit 0 ;;
    *) echo DISPATCH >&2; exit 99 ;;
  esac
}
read_queue() {
  head=before
  lines=("runs 1 a $EPOCHSECONDS $EPOCHSECONDS warm")
}
write_queue() { return 1; }
sleep() { :; }
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "WAITED")
        self.assertNotIn("DISPATCH", result.stderr)
        self.assertNotIn("REFUSED", result.stdout)

    def test_clock_skew_yielding_clamps_wait_timeout_to_at_least_one(self):
        self.check('''
now=$EPOCHSECONDS
# sent is ahead of the builder/current clock by 60s (inter-host skew), so yield_until - sent < 0.
sent=$((now + 60))
call_id=w-skew-new
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry) echo continuation ;;
    ref-then) printf '%s\n' "$@" > /tmp/skew_wait_args; return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("ended 1 $((now - 2))"
         "waiter w-skew-old $((now - 100)) $((now - 5))")
}
write_queue() { head=h1; }
send synthetic/build
timeout_arg="$(grep '^--timeout=' /tmp/skew_wait_args)"
timeout_val="${timeout_arg#--timeout=}"
[ "$timeout_val" -ge 1 ]
''')

    def test_call_refuses_when_queue_wait_reaches_timeout_and_cleans_waiter(self):
        result = shell('''
now=$EPOCHSECONDS
limit=60
sent=$((now - 60))
call_id=w-expired
writes=()
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry|ref-then|prepare-request|run-request-then) echo "UNEXPECTED $1" >&2; exit 99 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 120)) $now warm"
         "runs 2 b $((now - 100)) $now warm"
         "runs 3 c $((now - 90)) $now warm"
         "waiter w-expired $sent $((now - 30))"
         "waiter w-other $((now - 20)) $((now - 10))")
}
write_queue() { writes+=("$*"); head=h1; }
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("REFUSED all builders for synthetic/build are busy", result.stdout)
        self.assertIn("timeout 60s", result.stdout)

        # Verify own waiter entry is removed while other waiters stay.
        self.check('''
now=$EPOCHSECONDS
limit=60
sent=$((now - 60))
call_id=w-expired
rm -f /tmp/expired_writes
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 120)) $now warm"
         "runs 2 b $((now - 100)) $now warm"
         "runs 3 c $((now - 90)) $now warm"
         "waiter w-expired $sent $((now - 30))"
         "waiter w-other $((now - 20)) $((now - 10))")
}
write_queue() { printf '%s\n' "$*" > /tmp/expired_writes; head=h1; }
out="$(send synthetic/build)"
[[ "$out" == *"REFUSED"* ]]
written="$(cat /tmp/expired_writes)"
[[ "$written" != *"w-expired"* ]]
[[ "$written" == *"waiter w-other"* ]]
''')

    def test_default_timeout_caps_queue_wait_at_max_wait(self):
        result = shell('''
now=$EPOCHSECONDS
sent=$((now - 900))
call_id=w-maxwait
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 1200)) $now warm"
         "runs 2 b $((now - 1100)) $now warm"
         "runs 3 c $((now - 1000)) $now warm")
}
write_queue() { head=h1; }
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("REFUSED all builders for synthetic/build are busy", result.stdout)
        self.assertIn("timeout 1500s", result.stdout)

    def test_ref_then_wait_and_dispatched_timeout_respect_remaining_budget(self):
        self.check('''
now=$EPOCHSECONDS
# Busy queue with 15s left in a 60s budget clamps ref-then --timeout to 15.
limit=60
sent=$((now - 45))
call_id=w-clamp
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry) echo continuation ;;
    ref-then) printf '%s\n' "$@" > /tmp/clamp_wait_args; return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 120)) $now warm"
         "runs 2 b $((now - 100)) $now warm"
         "runs 3 c $((now - 90)) $now warm")
}
write_queue() { head=h1; }
send synthetic/build
grep -qx -- "--timeout=15" /tmp/clamp_wait_args
''')

        self.check('''
now=$EPOCHSECONDS
# Free builder after 120s wait on a 300s budget dispatches with remaining 180s.
limit=300
sent=$((now - 120))
call_id=w-rem
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    prepare-request) printf '%s\n' "$@" > /tmp/rem_req_args; echo req-oid ;;
    run-request-then) return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() { head=h0; lines=("ended 1 $((now - 10))"); }
write_queue() { head=h1; }
send synthetic/build
grep -qx -- "--timeout=180" /tmp/rem_req_args
''')

        # Free builder after whole-call deadline already expired refuses instead of dispatching.
        result = shell('''
now=$EPOCHSECONDS
limit=60
sent=$((now - 65))
call_id=w-toolate
refuse() { echo "REFUSED $1"; exit 0; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    prepare-request|run-request-then) echo "UNEXPECTED $1" >&2; exit 99 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() { head=h0; lines=("ended 1 $((now - 10))"); }
write_queue() { head=h1; }
send synthetic/build
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("REFUSED call timed out before starting", result.stdout)

    def test_clock_skew_does_not_inflate_dispatched_timeout_above_limit(self):
        self.check('''
now=$EPOCHSECONDS
limit=60
sent=$((now + 60))
call_id=w-skew-dispatch
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    prepare-request) printf '%s\n' "$@" > /tmp/skew_req_args; echo req-oid ;;
    run-request-then) return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() { head=h0; lines=("ended 1 $((now - 10))"); }
write_queue() { head=h1; }
send synthetic/build
grep -qx -- "--timeout=60" /tmp/skew_req_args
''')

    def test_imminent_expiry_skips_waiter_registration(self):
        self.check('''
now=$EPOCHSECONDS
limit=1
sent=$now
call_id=w-onesec
rm -f /tmp/onesec_writes
refuse() { echo "REFUSED $1" >&2; exit 1; }
caos() {
  case "$1" in
    hash) echo abcdef0123456789 ;;
    curry) echo continuation ;;
    ref-then) printf '%s\n' "$@" > /tmp/onesec_wait_args; return 0 ;;
    *) echo "UNEXPECTED $1" >&2; exit 99 ;;
  esac
}
read_queue() {
  head=h0
  lines=("runs 1 a $((now - 10)) $now warm"
         "runs 2 b $((now - 10)) $now warm"
         "runs 3 c $((now - 10)) $now warm")
}
write_queue() { printf '%s\n' "$*" > /tmp/onesec_writes; head=h1; }
send synthetic/build
[ ! -e /tmp/onesec_writes ]
grep -qx -- "--timeout=1" /tmp/onesec_wait_args
''')


if __name__ == "__main__":
    unittest.main()
