CC      ?= gcc
CFLAGS  ?= -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter
LDFLAGS ?=

# _FILE_OFFSET_BITS is not optional: without it off_t is 32 bits on 32-bit
# hosts and every >2GiB test silently breaks.
CPPFLAGS += -D_FILE_OFFSET_BITS=64

all: tarx

tarx: tarx.c
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $< $(LDFLAGS)

test: tarx overread nofollow
	@t/run.sh

# The suite can tell a destination nobody is touching from one that is being
# attacked, and it cannot tell an openat walk that CANNOT be redirected from
# one that merely has not been: both answer the same way on every archive it
# holds.  So this target compiles the descent in open_parent without
# O_NOFOLLOW, which reproduces GNU tar's own defect inside tarx, and requires
# the escape to actually happen -- a symlink already sitting in the
# destination is followed and the member lands outside it, exit 0 and no
# diagnostic.  The unplanted binary then has to refuse the same archive with
# nothing written outside.  Both halves, because "the file is not outside" is
# also what a tarx that does nothing produces.
#
# A prerequisite of `test` rather than a target of its own, for the reason
# `overread` is one: a gate nobody runs rots.  It costs about a second.  With
# the plant installed as the suite's tarx, 8 of its checks go red, six of
# them the symlink cases and two the diagnostic catalogue, which no longer
# reaches "parent component is a symlink".
nofollow: tarx
	@$(CC) $(CFLAGS) $(CPPFLAGS) -DTARX_PLANT_FOLLOW \
		-o t/tarx-follow tarx.c $(LDFLAGS)
	@d=$$(mktemp -d "$${TMPDIR:-/tmp}/tarx-nofollow.XXXXXX"); \
	mkdir -p "$$d/src/a/b"; printf 'payload\n' >"$$d/src/a/b/escape"; \
	./tarx -cf "$$d/a.tar" -C "$$d/src" a/b/escape; \
	plant=; real=; \
	for which in follow real; do \
		mkdir -p "$$d/$$which/dest" "$$d/$$which/outside"; \
		ln -s ../outside "$$d/$$which/dest/a"; \
		if [ $$which = follow ]; then x=./t/tarx-follow; \
		else x=./tarx; fi; \
		$$x -xf "$$d/a.tar" -C "$$d/$$which/dest" \
			>/dev/null 2>"$$d/$$which/err"; \
		rc=$$?; \
		got="rc=$$rc outside=$$(find "$$d/$$which/outside" -type f \
			| wc -l) err=$$(cat "$$d/$$which/err")"; \
		if [ $$which = follow ]; then plant=$$got; else real=$$got; fi; \
	done; \
	rm -rf -- "$$d" t/tarx-follow; \
	if [ "$$plant" = "rc=0 outside=1 err=" ] && [ "$$real" = \
	   "rc=1 outside=0 err=tarx: REFUSING unsafe member a/b/escape: parent component is a symlink" ]; then \
		echo "ok   nofollow: the descent without O_NOFOLLOW writes outside the destination, and refuses with it"; \
	else \
		echo "FAIL nofollow: planted [$$plant], real [$$real]"; \
		exit 1; \
	fi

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
	rm -f tarx t/tarx-overread t/tarx-follow
	rm -rf t/tmp

.PHONY: all test test-asan overread nofollow clean
