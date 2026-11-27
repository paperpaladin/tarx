CC      ?= gcc
CFLAGS  ?= -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter
LDFLAGS ?=

# _FILE_OFFSET_BITS is not optional: without it off_t is 32 bits on 32-bit
# hosts and every >2GiB test silently breaks.
CPPFLAGS += -D_FILE_OFFSET_BITS=64

all: tarx

tarx: tarx.c
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $< $(LDFLAGS)

test: tarx overread
	@t/run.sh

# The sanitiser can only see a read past the end of the data if the data is
# the end of its allocation.  Every data path here now copies through a
# buffer sized to what goes through it, and this target is what keeps that
# true: it builds tarx with a deliberate one-past-the-end read in
# extract_data and requires ASan to REPORT it, with an exit code the program
# cannot produce any other way.
#
# detect_leaks is left on and the code is known not to leak, measured, so a
# leak cannot be mistaken for the planted read: that is rx's trap, where
# exitcode=86 was satisfied by LeakSanitizer and the gate passed having seen
# nothing. It is a prerequisite of `test` because a target nobody runs rots.
overread:
	@$(CC) -std=c11 -g -O1 -Wall -Wextra -Wno-unused-parameter $(CPPFLAGS) \
		-fsanitize=address,undefined -fno-sanitize-recover=all \
		-DTARX_PLANT_OVERREAD -o t/tarx-overread tarx.c
	@d=$$(mktemp -d "$${TMPDIR:-/tmp}/tarx-overread.XXXXXX"); \
	printf 'hello\n' >"$$d/f"; mkdir "$$d/out"; \
	./t/tarx-overread -cf "$$d/a.tar" -C "$$d" f; \
	ASAN_OPTIONS=detect_leaks=1:exitcode=86 \
	./t/tarx-overread -xf "$$d/a.tar" -C "$$d/out" >/dev/null 2>"$$d/err"; \
	rc=$$?; \
	if [ $$rc -eq 86 ] && grep -q heap-buffer-overflow "$$d/err"; then \
		echo "ok   overread: ASan reports the planted read past a 6-byte member"; \
		rm -rf "$$d" t/tarx-overread; \
	else \
		echo "FAIL overread: exit $$rc, $$(head -1 "$$d/err")"; \
		rm -rf "$$d" t/tarx-overread; exit 1; \
	fi

# We parse untrusted archive bytes, so the sanitiser build is the one that
# matters most; the harness runs identically against it.
#
# -fno-sanitize-recover=all is not optional. UBSan's default is to print the
# finding and CARRY ON, so the process exits 0 and a harness that compares
# stdout and the exit status hears nothing: with a negative shift exponent
# planted in get_num, on the header parse path, this target reported 283
# passed, 0 failed while every run of tarx printed "runtime error: shift
# exponent -8 is negative" to stderr. With the flag the same plant turns it
# red. ASan halts by default; UBSan does not.
test-asan: clean
	$(CC) -std=c11 -g -O1 -Wall -Wextra -Wno-unused-parameter $(CPPFLAGS) \
		-fsanitize=address,undefined -fno-sanitize-recover=all \
		-fno-omit-frame-pointer -o tarx tarx.c
	@TARX_SKIP_BIG=1 t/run.sh

clean:
	rm -f tarx t/tarx-overread
	rm -rf t/tmp

.PHONY: all test test-asan overread clean
