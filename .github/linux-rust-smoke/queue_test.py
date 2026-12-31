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


if __name__ == "__main__":
    unittest.main()
