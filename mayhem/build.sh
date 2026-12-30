#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# 1) The project (libir.a) with sanitizers + DWARF 3 + libFuzzer coverage instrumentation, via upstream's own
#    Makefile (it generates ir_x86.h with dynasm/minilua and ir_fold_hash.h). IR_DEBUG=1 enables the
#    project's asserts and the IR verifier, like upstream's fuzz/Makefile. Out of tree, gitignored.
FB="$SRC/mayhem/build-fuzz"
mkdir -p "$FB"
make -f Makefile -j"$MAYHEM_JOBS" "$FB/libir.a" CC="$CC" BUILD_CC="$CC" BUILD_DIR="$FB" SRC_DIR="$SRC" \
    CFLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1 -DIR_DEBUG=1 -fsanitize=fuzzer-no-link"

# 2) Harnesses: fuzzer binary + standalone reproducer, each linked with the leak-off hook.
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.c" -o "$FB/lsan_off.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FB/standalone_main.o"
COMMON="$SANITIZER_FLAGS $DEBUG_FLAGS -O1 -DIR_DEBUG=1 -I$SRC -I$FB"
LIBS="$FB/libir.a $FB/lsan_off.o -lcapstone -ldl -lm"
# <name> <source> <define> <define for the standalone build only>. FUZZ_LIBFUZZER renames ir_main.c's main()
# to _fuzz_main (text harness, both builds) and enables fuzz_graph.c's LLVMFuzzerMutate-based custom mutator
# (fuzzer build only).
build_one() {
    $CC $COMMON $LIB_FUZZING_ENGINE -DFUZZ_LIBFUZZER "$3" "$SRC/mayhem/$2" $LIBS -o "/mayhem/$1"
    $CC $COMMON $4 "$3" "$SRC/mayhem/$2" "$FB/standalone_main.o" $LIBS -o "/mayhem/$1-standalone"
}
build_one fuzz-text-load  fuzz_text.c  -DFUZZ_MODE_LOAD -DFUZZ_LIBFUZZER
build_one fuzz-text-O0    fuzz_text.c  -DFUZZ_MODE_O0 -DFUZZ_LIBFUZZER
build_one fuzz-text-O1    fuzz_text.c  -DFUZZ_MODE_O1 -DFUZZ_LIBFUZZER
build_one fuzz-text-O2    fuzz_text.c  -DFUZZ_MODE_O2 -DFUZZ_LIBFUZZER
build_one fuzz-graph-O0   fuzz_graph.c -DFUZZ_GRAPH_O0 ""
build_one fuzz-graph-O1   fuzz_graph.c -DFUZZ_GRAPH_O1 ""
build_one fuzz-graph-O2   fuzz_graph.c -DFUZZ_GRAPH_O2 ""

# 3) The test suite's binaries (`ir` driver + `tester`) with the project's NORMAL flags, out of tree.
TB="$SRC/mayhem/build-tests"
mkdir -p "$TB"
make -f Makefile -j"$MAYHEM_JOBS" "$TB/ir" "$TB/tester" CC="$CC" BUILD_CC="$CC" BUILD_DIR="$TB" SRC_DIR="$SRC" \
    CFLAGS="$COVERAGE_FLAGS"
