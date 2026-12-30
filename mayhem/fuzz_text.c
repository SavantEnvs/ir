/*
 * Mayhem harness for the IR text loader and compiler pipeline.
 *
 * Writes the input to a temp file and runs the real `ir` driver (_fuzz_main, the renamed main()
 * of ir_main.c) on it. The mode (-DFUZZ_MODE_xxx) selects the driver arguments:
 *   LOAD -> -fsyntax-only (parser only)    O0/O1/O2 -> -On --dump-size (full pipeline)
 * `--no-abort-on-error` is the driver's documented option: a malformed IR graph is rejected by the verifier
 * ("IR check failed", return code) instead of aborting, so the fuzzer spends its time on inputs that pass it.
 * Compared to upstream's fuzz/fuzz_text.c this has no setjmp/longjmp, no __assert_fail override and no
 * leak-sanitizer option overrides: an IR assertion or sanitizer report is a crash.
 */
#include "../ir_main.c"

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#if !defined(FUZZ_MODE_LOAD) && !defined(FUZZ_MODE_O0) && \
    !defined(FUZZ_MODE_O1) && !defined(FUZZ_MODE_O2)
# define FUZZ_MODE_LOAD
#endif

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	const char *tmp = getenv("TMPDIR");
	char filename[512];
	int fd, ret;
	size_t off = 0;

#if defined(FUZZ_MODE_LOAD)
	char *argv[] = {"ir", "--no-abort-on-error", "-fsyntax-only", filename};
	int argc = 4;
#elif defined(FUZZ_MODE_O0)
	char *argv[] = {"ir", "--no-abort-on-error", "-O0", "--dump-size", filename};
	int argc = 5;
#elif defined(FUZZ_MODE_O1)
	char *argv[] = {"ir", "--no-abort-on-error", "-O1", "--dump-size", filename};
	int argc = 5;
#else
	char *argv[] = {"ir", "--no-abort-on-error", "-O2", "--dump-size", filename};
	int argc = 5;
#endif

	/* Large inputs only slow the pipeline down. */
	if (size > 1024 * 1024) {
		return -1;
	}
	snprintf(filename, sizeof(filename), "%s/ir-fuzz-XXXXXX.ir", tmp && *tmp ? tmp : "/tmp");
	fd = mkstemps(filename, 3);
	if (fd < 0) {
		return -1;
	}
	while (off < size) {
		ssize_t n = write(fd, data + off, size - off);
		if (n <= 0) {
			break;
		}
		off += (size_t)n;
	}
	close(fd);

	ret = _fuzz_main(argc, argv);
	unlink(filename);

	/* 2 = the loader rejected the text */
	return ret == 2 ? -1 : 0;
}
