#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# RUN upstream's own suite (tests/**/*.irt): tools/tester feeds each .irt's --CODE-- section to the `ir`
# driver (built by build.sh with normal flags) and diffs the driver's output against the --EXPECT-- section.
TB="$SRC/mayhem/build-tests"
for b in "$TB/ir" "$TB/tester"; do
  [ -x "$b" ] || { echo "missing $b (mayhem/build.sh should have built it)" >&2; emit_ctrf "ir-tester" 0 1 0; exit 1; }
done
case "$(uname -m)" in
  x86_64|amd64) triple=x86_64-linux-sysv ;;
  aarch64|arm64) triple=aarch64-linux-sysv ;;
  *) triple="$(uname -m)-linux-sysv" ;;
esac
out="$("$TB/tester" --test-cmd "$TB/ir" --target "$triple" --default-args "--save" \
        --test-extension ".irt" --code-extension ".ir" tests 2>&1)"
printf '%s\n' "$out" | tail -15
clean="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g')"
num() { printf '%s\n' "$clean" | sed -n "s/^$1: *\([0-9][0-9]*\)\$/\1/p" | tail -1; }
runs="$(num 'Test Runs')"; passed="$(num 'Passed')"; failed="$(num 'Failed')"
warned="$(num 'Warned')"; xfail="$(num 'Expected fail')"
if [ -z "$runs" ] || [ -z "$passed" ] || [ -z "$failed" ]; then
  echo "could not parse the tester summary" >&2
  emit_ctrf "ir-tester" 0 1 0; exit 1
fi
# Every run must be accounted for and none may be missing: a no-op driver yields wrong output -> failures.
other=$(( runs - passed - failed - ${warned:-0} - ${xfail:-0} ))
[ "$other" -lt 0 ] && other=0
emit_ctrf "ir-tester" "$passed" "$failed" 0 0 "$(( other + ${warned:-0} + ${xfail:-0} ))"
