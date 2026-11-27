CC      ?= gcc
CFLAGS  ?= -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter
LDFLAGS ?=

# _FILE_OFFSET_BITS is not optional: without it off_t is 32 bits on 32-bit
# hosts and every >2GiB test silently breaks.
CPPFLAGS += -D_FILE_OFFSET_BITS=64

all: tarx

tarx: tarx.c
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $< $(LDFLAGS)

test: tarx
	@t/run.sh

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
	rm -f tarx
	rm -rf t/tmp

.PHONY: all test test-asan clean
