#!/bin/bash
# tarx test harness.  GNU tar is the oracle: every interop claim below is
# checked against the real thing, in both directions.  Set TARX_SKIP_BIG=1 to
# skip the 9 GiB base-256 tests (the asan build does, they are I/O bound).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")
# Overridable for the same reason GNUTAR is: section 9 runs this file against
# a tarx that does nothing, to find out which checks a mute subject satisfies.
TARX=${TARX:-$ROOT/tarx}
GNUTAR=${GNUTAR:-tar}

# Scratch carries the pid, and is removed on the way out. It was $HERE/tmp,
# wiped at the start of every run, so two runs of this suite at once deleted
# each other's fixtures mid-test. Hit for real: two instances of
# .portfolio/extract.py overlapped and the repos with fixed scratch names
# reported failures they do not have.
#
# Nothing used to remove it afterwards either, which left this repo's symlink
# zoo -- a dangling link, an over-long one, and a loop 42 levels deep, all
# built on purpose because refusing to follow a hostile symlink is what tarx
# is for -- sitting in the tree permanently. unrepro could not check this repo
# at all because of it: shutil.copytree follows symlinks by default, so it
# raised on the dangling one and ELOOP on the loop, and reported a traceback
# instead of a verdict. unrepro now copies links as links; this stops leaving
# them behind in the first place.
#
# chmod before rm because the suite restores modes out of archives, and a
# directory extracted without write permission cannot be deleted until it has
# some.
TMP=$HERE/tmp.$$
trap 'chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT INT TERM

rm -rf "$TMP"
mkdir -p "$TMP"

# Every tarx below runs through a wrapper that appends its stderr to one log
# as well as passing it through, because section 10 asks a question no check
# in here could otherwise ask: of the messages tarx can print, which does
# this suite ever provoke?  The wrapper is the whole instrument -- the checks
# read stderr where they care about it and discard it everywhere else, so the
# answer is not recoverable from their own output.
#
# It passes the exit status and the bytes through unchanged.  stderr arrives
# at the caller when tarx exits rather than as it is written, which no check
# in here depends on; the one that reads stderr while tarx is still running
# (the mid-extraction swap) reads it after closing the pipe it feeds.
#
# A tee through a pipe would be cheaper and is wrong: the caller's redirection
# then names a file a tee is still flushing into, and this suite greps those
# files the moment tarx exits.  So it goes through a per-invocation file, and
# the cost is what has to be kept down -- the suite runs tarx about 6700
# times, most of them over a corrupt archive that does print something, so a
# copy that forks is a copy made thousands of times.  `read
# -rd ''` and `printf` are builtins, and the file is left for the scratch
# directory's own cleanup rather than unlinked: an invocation costs one fork
# and no exec beyond tarx itself.  Measured over the whole suite: 66 seconds
# before any of this existed, 120 with a `cat`-and-`rm` wrapper, 103 with this
# one, and 85 once the two sweeps that account for 5000 of the 6700
# invocations write the log themselves and skip the wrapper.
TARX_REAL=$TARX
DIAGLOG=$TMP/diag.log
: >"$DIAGLOG"
mkdir -p "$TMP/diagerr"
cat >"$TMP/tarx-tee" <<EOF
#!/bin/bash
e=$TMP/diagerr/\$\$
"$TARX_REAL" "\$@" 2>"\$e"
rc=\$?
if [ -s "\$e" ]; then
	IFS= read -rd '' m <"\$e"
	printf '%s' "\$m" >>"$DIAGLOG"
	printf '%s' "\$m" >&2
fi
exit \$rc
EOF
chmod +x "$TMP/tarx-tee"
[ -x "$TARX_REAL" ] && TARX=$TMP/tarx-tee

pass=0
fail=0
ok()   { pass=$((pass+1)); printf 'ok   %s\n' "$1"; printf '%s\n' "$1" >>"$TMP/passed.list"; }
no()   { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; }
# assert <name> <cmd...>  -- passes if the command succeeds
assert() { local n=$1; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else no "$n"; fi; }
# refute <name> <cmd...>  -- passes if the command FAILS
refute() { local n=$1; shift; if "$@" >/dev/null 2>&1; then no "$n"; else ok "$n"; fi; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (got '$2' want '$3')"; fi; }
# same <name> <a> <b>  -- eq for two values that both come from a command.
# An empty side is a failure, never a match.  A `stat` on a file that is not
# there prints nothing and `eq` then compares "" with "", so thirty-three
# checks in here used to pass when NEITHER side existed.  Measured, not
# feared: a `tar` stub that exits 0 and prints nothing satisfied 36 of this
# suite's oracle claims, which is zipc's defect exactly.
same() {
	if [ -z "$2" ] || [ -z "$3" ]; then
		no "$1 (empty side: '$2' vs '$3' -- nothing was compared)"
	else
		eq "$@"
	fi
}
# samedir <name> <a> <b>  -- diff -r --no-dereference, both sides proven to
# hold something first.  `diff -r` over two EMPTY directories is clean, so
# with build_tree's fixture replaced by an empty `mkdir -p`, all seven
# "diff -r byte-identical" claims in here passed having compared nothing: the
# interop claim the whole project rests on, in both directions, for every
# format.  httpd's two-empty-files defect, seven times over.
samedir() {
	local n=$1 a=$2 b=$3 na nb
	na=$(find "$a" -mindepth 1 2>/dev/null | wc -l)
	nb=$(find "$b" -mindepth 1 2>/dev/null | wc -l)
	if [ "$na" -eq 0 ] || [ "$nb" -eq 0 ]; then
		no "$n (nothing compared: $na and $nb entries)"
	elif diff -r --no-dereference "$a" "$b" >/dev/null 2>&1; then
		ok "$n"
	else
		no "$n"
	fi
}
# filefacts <path>  -- size, allocated blocks and digest, or NOTHING AT ALL
# when the file is not there, which is what `same`'s empty-side guard needs.
# Two `$(...)` with a space between them do not have that property: for a
# file that does not exist both sides come out as a single space, and `same`
# cannot tell that from a match.  Written that way here first, and the
# double-mute run in section 9 is what named the eleven checks it affected.
filefacts() {
	[ -f "$1" ] || return 0
	printf '%s %s\n' "$(stat -c '%s %b' "$1")" \
		"$(md5sum <"$1" | cut -d' ' -f1)"
}

# same_tv <name> <archive> [TZ]  -- the WHOLE `-tv` listing, byte for byte
# against GNU tar's.  Until this existed the harness compared member SETS and
# one `awk` column, so every other column was unchecked, and two of them were
# wrong: user/group and size share one field whose width is a running maximum
# starting at 19 (tarx used a constant 11, agreeing with GNU on no line at
# all), and an empty uname field means "list the uid", which tarx printed as
# nothing at all.
# The fourth argument is LC_CTYPE, because which bytes of a name GNU tar
# quotes is the locale's answer and not a constant: a member name holding a
# valid UTF-8 character lists raw under a UTF-8 locale and as octal escapes
# under C, and tar does both.
same_tv() {
	local n=$1 ar=$2 tz=${3:-${TZ:-}} lc=${4:-}
	local rcg rcx
	# `env`, because an assignment that arrives from an expansion is a
	# command word and not an assignment: TZ=$tz ${lc:+LC_ALL=$lc} cmd
	# looks right and runs "LC_ALL=C" as a program, rc 127.
	TZ=$tz env ${lc:+LC_ALL=$lc} "$GNUTAR" -tvf "$ar" >"$TMP/tv.gnu" 2>/dev/null; rcg=$?
	TZ=$tz env ${lc:+LC_ALL=$lc} "$TARX"   -tvf "$ar" >"$TMP/tv.tarx" 2>/dev/null; rcx=$?
	if [ "$rcg" -ne 0 ] || [ "$rcx" -ne 0 ] || [ ! -s "$TMP/tv.gnu" ]; then
		no "$n (nothing compared: tar rc=$rcg, tarx rc=$rcx, $(wc -l <"$TMP/tv.gnu") lines)"
	elif diff -q "$TMP/tv.gnu" "$TMP/tv.tarx" >/dev/null; then
		ok "$n"
	else
		no "$n ($(diff "$TMP/tv.gnu" "$TMP/tv.tarx" | head -4 | tr '\n' ';'))"
	fi
}
# oracle <what> <cmd...>  -- run GNU tar for its effect and fail the run if it
# did not exit 0.  Six of these calls dropped the status, so an oracle that
# died having written nothing left the comparison under it reading two empty
# strings.  Not a numbered check: a precondition, silent when it holds.
oracle() {
	local d=$1; shift
	if "$@" >/dev/null 2>&1; then return 0; fi
	no "the oracle itself failed: $d"
	return 1
}

[ -x "$TARX" ] || { echo "no $TARX -- run make first"; exit 1; }

# GNU tar is the only oracle for nearly every fact in here, so a run without
# it is not a reduced run.  With GNUTAR pointing at nothing this printed 45
# failures and 68 passes, and not one of the 45 says anything about tarx.
# A missing oracle is a refusal: one line, exit 2, nothing claimed.  The
# version string is checked and not just the exit status, because bsdtar
# answers to the name `tar` and does not have --format=oldgnu or
# --sparse-version, so it would produce the same wall of red.
gnuver=$("$GNUTAR" --version 2>/dev/null | head -1)
case $gnuver in
*"GNU tar"*) ;;
*)
	echo "$0: GNU tar is the oracle for every claim in this suite and" >&2
	echo "$0: '$GNUTAR' is not it (--version said: ${gnuver:-nothing})." >&2
	echo "$0: install GNU tar or set GNUTAR, rather than report on a run without one." >&2
	exit 2
	;;
esac

# ===================================================================== #
# the tree under test                                                   #
# ===================================================================== #
# Every awkward case the format has: nesting, a symlink, a hard link, a
# >100-byte path that CAN be ustar-split, a >100-byte path that CANNOT (forcing
# pax), an empty file, mode 0700, and binary data with NUL bytes.
build_tree() {
	local d=$1
	rm -rf "$d"
	mkdir -p "$d/a/b/c"
	echo hello >"$d/a/f1"
	echo nested >"$d/a/b/c/deep.txt"
	printf 'bin\000\001\002\377data\000' >"$d/a/b/binary.dat"
	: >"$d/empty"
	echo secret >"$d/mode700"; chmod 700 "$d/mode700"
	echo world >"$d/mode400"; chmod 400 "$d/mode400"
	echo suid >"$d/suid"; chmod 4755 "$d/suid"
	printf 'a' >"$d/sp ace.txt"
	printf 'b' >"$d/üñí©ode.txt"
	ln -s a/f1 "$d/sym"
	# link target over 100 bytes: forces pax linkpath=
	ln -s "$(python3 -c 'print("t/"*60 + "z")')" "$d/longsym"
	ln -s ../f1 "$d/a/b/relsym"
	ln -s nowhere/at/all "$d/dangling"
	ln "$d/a/f1" "$d/hard"
	# 150-byte member path, splittable on a '/': exercises prefix[155]+name[100].
	local p
	p=$(python3 -c 'print("split/"*20 + "s"*25)')
	mkdir -p "$d/$(dirname "$p")"
	echo splitme >"$d/$p"
	# 150-byte single component: no legal '/' to split on, so pax is forced.
	python3 -c "
import sys
open(sys.argv[1] + '/' + 'P'*150, 'w').write('paxlong\n')" "$d"
	# One fixed mtime over the whole tree, so `tarx -c` on it is
	# byte-reproducible.  The mutation sweep at the end picks its byte
	# offsets at random from a fixed seed, and with a fresh mtime in every
	# header the same offset lands on a different field on every run, so a
	# divergence from GNU tar came and went between runs.
	find "$d" -exec touch -h -d @1700000000 {} +
}

build_tree "$TMP/tree"

MEMBER_COUNT=$(cd "$TMP" && find tree | wc -l)
# Against a literal, because build_tree runs three python3 steps and a `touch`
# over the result, and a tree that came out short is a tree the comparisons
# below cannot see the missing part of.  Bump it when adding a member.
eq "the fixture tree has all 40 members" "$MEMBER_COUNT" 40

# ===================================================================== #
# 1. tarx creates -> GNU tar reads                                      #
# ===================================================================== #
(cd "$TMP" && "$TARX" -cf x.tar tree) 2>"$TMP/create.err"
eq "tarx -c exits 0" "$?" 0
assert "tarx -c is silent on stderr" test ! -s "$TMP/create.err"
# Exit 0 is not agreement.  This read only the status, so a tar that listed
# nothing and exited 0 passed it; the listing has to say something.
"$GNUTAR" -tvf "$TMP/x.tar" >"$TMP/gnu.tv" 2>/dev/null; gnu_tv_rc=$?
if [ "$gnu_tv_rc" -eq 0 ] && grep -q 'tree/a/f1$' "$TMP/gnu.tv"; then
	ok "GNU tar -tvf accepts a tarx archive and names its members"
else
	no "GNU tar -tvf accepts a tarx archive and names its members (rc=$gnu_tv_rc, $(wc -l <"$TMP/gnu.tv") lines)"
fi

# GNU tar's member list must match the tree exactly (modulo dir trailing '/').
oracle "GNU tar -tf, for the member list" \
	bash -c "set -o pipefail; '$GNUTAR' -tf '$TMP/x.tar' | sed 's|/\$||' | sort >'$TMP/gnu.list'"
(cd "$TMP" && find tree | sort) >"$TMP/find.list"
if [ -s "$TMP/gnu.list" ] && diff -q "$TMP/gnu.list" "$TMP/find.list" >/dev/null; then
	ok "GNU tar sees every member tarx wrote"
else
	no "GNU tar sees every member tarx wrote ($(wc -l <"$TMP/gnu.list") listed, $(wc -l <"$TMP/find.list") on disk)"
fi

mkdir -p "$TMP/gx"
"$GNUTAR" -xf "$TMP/x.tar" -C "$TMP/gx" 2>/dev/null; gnu_x_rc=$?
if [ "$gnu_x_rc" -eq 0 ] && [ -f "$TMP/gx/tree/a/f1" ]; then
	ok "GNU tar -xf extracts a tarx archive and the files are there"
else
	no "GNU tar -xf extracts a tarx archive and the files are there (rc=$gnu_x_rc)"
fi
samedir "tarx->GNU: diff -r byte-identical" "$TMP/tree" "$TMP/gx/tree"
eq "tarx->GNU: mode 0700 preserved" "$(stat -c %a "$TMP/gx/tree/mode700")" 700
eq "tarx->GNU: mode 0400 preserved" "$(stat -c %a "$TMP/gx/tree/mode400")" 400
eq "tarx->GNU: symlink target preserved" "$(readlink "$TMP/gx/tree/sym")" a/f1
eq "tarx->GNU: relative symlink preserved" "$(readlink "$TMP/gx/tree/a/b/relsym")" ../f1
eq "tarx->GNU: dangling symlink preserved" "$(readlink "$TMP/gx/tree/dangling")" nowhere/at/all
same "tarx->GNU: hard link shares an inode" \
	"$(stat -c %i "$TMP/gx/tree/hard")" "$(stat -c %i "$TMP/gx/tree/a/f1")"
eq "tarx->GNU: empty file is empty" "$(stat -c %s "$TMP/gx/tree/empty")" 0
assert "tarx->GNU: NUL-containing binary identical" \
	cmp "$TMP/tree/a/b/binary.dat" "$TMP/gx/tree/a/b/binary.dat"
same "tarx->GNU: mtime preserved" \
	"$(stat -c %Y "$TMP/gx/tree/a/f1")" "$(stat -c %Y "$TMP/tree/a/f1")"
same_tv "tarx->GNU: whole -tv listing is byte-identical" "$TMP/x.tar"
# The timestamp column is local time.  Two zones on either side of the date
# line, where the DAY differs and not only the hour.
same_tv "tarx->GNU: whole -tv listing agrees under TZ=Pacific/Kiritimati" \
	"$TMP/x.tar" Pacific/Kiritimati
same_tv "tarx->GNU: whole -tv listing agrees under TZ=Pacific/Niue" \
	"$TMP/x.tar" Pacific/Niue

# ===================================================================== #
# 2. GNU tar creates -> tarx reads                                      #
# ===================================================================== #
# What makes an archive that format, read out of the raw blocks.  The sparse
# section learned this and section 2 never did: --sparse-version is only
# honoured by --format=posix, so five sparse legs could have been testing one
# encoding, and the fix there was to assert which encoding is in each archive
# before believing anything about it.  The same question was never asked of
# the format legs below, which is a required-construct list absent entirely:
# a tar that ignored --format would have three legs reporting 36 passes about
# one archive shape, and nothing here could say so.
#
# gnu and oldgnu share a magic and both carry 'L' members, so neither alone
# identifies them, and the check that they are not the same bytes is what
# separates the two legs.  They differ at byte 1636 of this fixture's
# archive, measured: oldgnu fills the atime and ctime fields that gnu leaves
# empty.
cat >"$TMP/fmtkind.py" <<'FMTPY'
import sys
d = open(sys.argv[1], 'rb').read()
tfs, magics, prefix = set(), set(), 0
off = 0
while off + 512 <= len(d) and d[off:off + 512] != b'\0' * 512:
    h = d[off:off + 512]
    tfs.add(chr(h[156]))
    magics.add(bytes(h[257:265]))
    if h[345] != 0:
        prefix = 1
    size = int((h[124:136].rstrip(b'\0 ') or b'0'), 8)
    off += 512 + ((size + 511) // 512) * 512
    if chr(h[156]) == 'S':          # an 'S' map's continuation blocks
        ext = h[482]
        while ext:
            ext = d[off + 504]
            off += 512
print('%s L=%d x=%d prefix=%d'
      % (b''.join(sorted(magics)).decode('latin-1').replace('\0', '0')
         .replace(' ', '_'),
         'L' in tfs, 'x' in tfs, prefix))
FMTPY

for fmt in gnu oldgnu posix; do
	arc=$TMP/g_$fmt.tar
	dst=$TMP/tx_$fmt
	mkdir -p "$dst"
	if ! "$GNUTAR" --format=$fmt -cf "$arc" -C "$TMP" tree 2>/dev/null; then
		no "GNU tar could not write --format=$fmt (unexpected)"
		continue
	fi
	case $fmt in
	# Measured, and not what I expected: --format=posix puts the long
	# name in a pax record and does not use the prefix split at all, so
	# prefix=0 there and prefix=1 in the ustar leg below.
	posix) want_kind='ustar000 L=0 x=1 prefix=0' ;;
	*)     want_kind='ustar__0 L=1 x=0 prefix=0' ;;
	esac
	eq "the --format=$fmt archive really is $fmt (oracle sanity)" \
		"$(python3 "$TMP/fmtkind.py" "$arc")" "$want_kind"
	assert "GNU($fmt)->tarx: list succeeds" "$TARX" -tf "$arc"
	eq "GNU($fmt)->tarx: list has $MEMBER_COUNT members" \
		"$("$TARX" -tf "$arc" | wc -l)" "$MEMBER_COUNT"
	assert "GNU($fmt)->tarx: extract succeeds" "$TARX" -xf "$arc" -C "$dst"
	samedir "GNU($fmt)->tarx: diff -r byte-identical" "$TMP/tree" "$dst/tree"
	eq "GNU($fmt)->tarx: mode 0700 preserved" "$(stat -c %a "$dst/tree/mode700")" 700
	eq "GNU($fmt)->tarx: symlink target preserved" "$(readlink "$dst/tree/sym")" a/f1
	same "GNU($fmt)->tarx: hard link shares an inode" \
		"$(stat -c %i "$dst/tree/hard")" "$(stat -c %i "$dst/tree/a/f1")"
	same "GNU($fmt)->tarx: mtime preserved" \
		"$(stat -c %Y "$dst/tree/a/f1")" "$(stat -c %Y "$TMP/tree/a/f1")"
	same_tv "GNU($fmt)->tarx: whole -tv listing is byte-identical" "$arc"
done
# ... and that the two that share a magic are not the same archive twice.
# Both sides are proven non-empty first: cmp over two missing files agrees.
if [ -s "$TMP/g_gnu.tar" ] && [ -s "$TMP/g_oldgnu.tar" ] &&
   ! cmp -s "$TMP/g_gnu.tar" "$TMP/g_oldgnu.tar"; then
	ok "the gnu and oldgnu archives are not the same bytes (oracle sanity)"
else
	no "the gnu and oldgnu archives are not the same bytes (oracle sanity) ($(stat -c %s "$TMP/g_gnu.tar" 2>/dev/null) and $(stat -c %s "$TMP/g_oldgnu.tar" 2>/dev/null) bytes)"
fi

# Strict ustar cannot represent an unsplittable >100-byte name or a >100-byte
# link target at all -- GNU tar refuses to dump both ("file name is too long
# (cannot be split)", "link name is too long"), which is the oracle confirming
# pax is not optional.  Test the pure-ustar path on a tree without them.
cp -a "$TMP/tree" "$TMP/ustree"
rm -f "$TMP/ustree/"$(printf 'P%.0s' $(seq 150)) "$TMP/ustree/longsym"
"$GNUTAR" --format=ustar -cf "$TMP/g_ustar.tar" -C "$TMP" ustree 2>/dev/null
gnu_us_rc=$?
if [ "$gnu_us_rc" -eq 0 ] && [ -s "$TMP/g_ustar.tar" ]; then
	ok "GNU tar writes a non-empty --format=ustar archive of the splittable tree"
else
	no "GNU tar writes a non-empty --format=ustar archive of the splittable tree (rc=$gnu_us_rc)"
fi
eq "the --format=ustar archive really is ustar (oracle sanity)" \
	"$(python3 "$TMP/fmtkind.py" "$TMP/g_ustar.tar")" 'ustar000 L=0 x=0 prefix=1'
mkdir -p "$TMP/tx_ustar"
assert "GNU(ustar)->tarx: extract succeeds" "$TARX" -xf "$TMP/g_ustar.tar" -C "$TMP/tx_ustar"
samedir "GNU(ustar)->tarx: diff -r byte-identical" "$TMP/ustree" "$TMP/tx_ustar/ustree"
same_tv "GNU(ustar)->tarx: whole -tv listing is byte-identical" "$TMP/g_ustar.tar"

# Four things the fixture tree cannot hold, all of them in the listing's size
# column: a size wide enough to widen the field, an owner long enough to
# widen it much further (with a short member after it, because the width never
# narrows again), an empty uname, where the uid is the only ownership
# information in the header, and device members, where GNU tar lists
# "major,minor" where the size would go.  tarx can create none of these, so
# the archive is hand-written and GNU tar's listing of it is the answer.
python3 - "$TMP/tvwide.tar" <<'TVPY'
import sys

def mem(name, typ='0', size=0, uname='x', gname='x', uid=0, gid=0,
        major=None, minor=None, mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % uid
    h[116:124] = b'%07o\0' % gid
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:265+len(uname)] = uname.encode()
    h[297:297+len(gname)] = gname.encode()
    if major is not None:
        h[329:337] = b'%07o\0' % major
        h[337:345] = b'%07o\0' % minor
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h) + b'\0' * ((size + 511) // 512 * 512)

out = (mem('small', size=7)
       + mem('wide', size=1234567)
       + mem('longowner', uname='u' * 30, gname='g' * 20)
       + mem('after-the-wide-one', size=5)
       + mem('nouname', uname='', gname='', uid=1000, gid=1000)
       + mem('halfuname', uname='bob', gname='', uid=500, gid=500)
       + mem('dev/sda', '4', major=8, minor=0)
       + mem('dev/tty', '3', major=5, minor=1)
       + mem('dev/big', '4', major=259, minor=131072)
       # The three special bits, each in both of its forms, since each is a
       # letter that replaces an x in the mode string and the lower-case one
       # needs the matching execute bit present.  tarx had a line for setuid
       # and a line for setgid and none for sticky, so a mode-1700 directory
       # listed as drwx------ where GNU tar lists drwx-----T.
       + mem('suid-x', mode=0o4755)
       + mem('suid-nox', mode=0o4655)
       + mem('sgid-x', mode=0o2755)
       + mem('sgid-nox', mode=0o2745)
       + mem('sticky-x', mode=0o1777)
       + mem('sticky-nox', mode=0o1776))
open(sys.argv[1], 'wb').write(out + b'\0' * 1024)
TVPY
same_tv "wide owners, empty unames and device nodes list exactly as GNU does" \
	"$TMP/tvwide.tar"

# ---- a name is quoted before it is listed, and the locale picks which ----
# The listing comparison above was over names made of printable ASCII and one
# valid UTF-8 member, which is the one case where printing the bytes raw is
# right.  GNU tar quotes: a byte that is not a printable character comes out
# as \ooo, a backslash doubles, and seven control bytes get their C escape
# letters.  tarx printed the bytes, so a member called "nl\nx" produced TWO
# listing lines, and in the C locale the fixture tree's own UTF-8 member
# listed raw where GNU tar listed eight octal escapes.  Found by the mutation
# sweep at the end of this file once it started reading the listings of the
# mutants both programs accept.
#
# Every byte value gets its own member, so the comparison is over the whole
# table rather than over the handful of forms someone thought to name.
python3 - "$TMP/qnames.tar" <<'QPY'
import sys

def mem(name, typ=b'0', link=b''):
    h = bytearray(512)
    h[0:len(name)] = name
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % 0
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156:157] = typ
    h[157:157+len(link)] = link
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

out = b''.join(mem(b'b%03d-' % i + bytes([i])) for i in range(1, 256))
# and a link target, which goes through the same quoting and had the same bug
out += mem(b'lnk', b'2', b'tgt\x01\x82\\ y')
# valid multibyte, printable under a UTF-8 LC_CTYPE and not under C
out += mem('mb-\u00fc\u00f1-x'.encode())
open(sys.argv[1], 'wb').write(out + b'\0' * 1024)
QPY
same_tv "every byte value in a member name quotes as GNU tar quotes it" \
	"$TMP/qnames.tar"
same_tv "the same table in the C locale, where a UTF-8 name escapes too" \
	"$TMP/qnames.tar" "" C
same_tv "the fixture tree's UTF-8 member lists as GNU lists it in the C locale" \
	"$TMP/x.tar" "" C
# The plain listing quotes as well, which is a separate printf and was equally
# raw.
LC_ALL=C "$GNUTAR" -tf "$TMP/qnames.tar" >"$TMP/q.gnu" 2>/dev/null
LC_ALL=C "$TARX"   -tf "$TMP/qnames.tar" >"$TMP/q.tarx" 2>/dev/null
if [ -s "$TMP/q.gnu" ] && diff -q "$TMP/q.gnu" "$TMP/q.tarx" >/dev/null; then
	ok "the plain -t listing quotes the same way, not only -tv"
else
	no "the plain -t listing quotes the same way, not only -tv ($(diff "$TMP/q.gnu" "$TMP/q.tarx" | head -4 | tr '\n' ';'))"
fi
# ... and the comparison is only worth anything if GNU tar's side really does
# hold escapes.  Two listings agreeing that nothing needed quoting would pass
# every check above.
if grep -q 'b130-\\202$' "$TMP/q.gnu" && grep -q 'b092-\\\\$' "$TMP/q.gnu" &&
   grep -q 'b010-\\n$' "$TMP/q.gnu" && grep -q 'b065-A$' "$TMP/q.gnu"; then
	ok "GNU tar's own listing of that table holds the escapes (oracle sanity)"
else
	no "GNU tar's own listing of that table holds the escapes (oracle sanity)"
fi

# ===================================================================== #
# 3. tarx -> tarx round trip                                            #
# ===================================================================== #
mkdir -p "$TMP/rt"
assert "tarx->tarx round trip extracts" \
	bash -c "set -o pipefail; '$TARX' -cf - -C '$TMP' tree | '$TARX' -xf - -C '$TMP/rt'"
samedir "tarx->tarx: diff -r byte-identical" "$TMP/tree" "$TMP/rt/tree"
eq "tarx->tarx: mode 0700 preserved" "$(stat -c %a "$TMP/rt/tree/mode700")" 700
eq "tarx->tarx: symlink target preserved" "$(readlink "$TMP/rt/tree/sym")" a/f1
same "tarx->tarx: hard link shares an inode" \
	"$(stat -c %i "$TMP/rt/tree/hard")" "$(stat -c %i "$TMP/rt/tree/a/f1")"

# Double round trip through GNU in the middle: tarx -> GNU -> tarx.
mkdir -p "$TMP/mid" "$TMP/rt2"
oracle "GNU tar -xf for the triple hop" "$GNUTAR" -xf "$TMP/x.tar" -C "$TMP/mid"
oracle "GNU tar -cf for the triple hop" "$GNUTAR" -cf "$TMP/mid.tar" -C "$TMP/mid" tree
assert "tarx->GNU->tarx triple hop extracts" "$TARX" -xf "$TMP/mid.tar" -C "$TMP/rt2"
samedir "tarx->GNU->tarx: diff -r byte-identical" "$TMP/tree" "$TMP/rt2/tree"

# A tar archive is untrusted input, so setuid/setgid bits from one must not be
# honoured by an unprivileged extractor.  GNU tar drops them without -p; so do
# we, and the oracle is what says what "right" means here.
same "setuid bit dropped on tarx extract (matches GNU default)" \
	"$(stat -c %a "$TMP/rt/tree/suid")" "$(stat -c %a "$TMP/gx/tree/suid")"
refute "setuid bit is not restored from an archive" \
	sh -c "[ \"$(stat -c %a "$TMP/rt/tree/suid")\" = 4755 ]"
# ...but the bit IS in the archive, so `tar -xp` can get it back.
mkdir -p "$TMP/gp"
oracle "GNU tar -xpf, to read the stored setuid bit back" \
	"$GNUTAR" -xpf "$TMP/x.tar" -C "$TMP/gp"
eq "tarx stored the setuid bit verbatim (GNU -xp restores 4755)" \
	"$(stat -c %a "$TMP/gp/tree/suid")" 4755

same "tarx->GNU: >100 byte symlink target preserved (pax linkpath)" \
	"$(readlink "$TMP/gx/tree/longsym")" "$(readlink "$TMP/tree/longsym")"
same "tarx->tarx: >100 byte symlink target preserved" \
	"$(readlink "$TMP/rt/tree/longsym")" "$(readlink "$TMP/tree/longsym")"

# ===================================================================== #
# 3b. a FIFO, a setgid directory and a sticky one                        #
# ===================================================================== #
# FIFOs are in the contract on both sides and tarx has the code for both, and
# the fixture tree had no FIFO in it: nothing in the suite ever called
# `mkfifo` or wrote a typeflag '6', so the 'p' in a `-tv` mode column had
# never been printed either.  They are not in the main tree because
# `diff -r --no-dereference` refuses to compare two FIFOs ("is a fifo while
# file ... is a fifo", exit 1), which would turn every samedir claim in here
# red, so this gets its own tree.
#
# The setgid and sticky directories are here for the other half of the same
# gap: the bit-dropping rule is applied to directories and FIFOs as well as
# to files, and the only check on it used one mode-4755 regular FILE.  That
# is zipc's defect, where a mode rule reached files and not directories with
# the assertion listing only `find -type f`.  Nothing was wrong in the code,
# measured rather than assumed, and now there is something that would say so.
#
# The modes are 2700 and 1700 rather than 2775 and 1777 on purpose.  tarx does
# not apply the umask and plain `tar -x` does, which is a divergence this
# README documents, and a mode with any group or other bit in it measures that
# divergence instead of the thing meant here: 1777 extracts as 0777 from tarx
# and 0755 from GNU tar under the ordinary umask 022.
mkdir -p "$TMP/spec/tree/sgid" "$TMP/spec/tree/sticky"
chmod 2700 "$TMP/spec/tree/sgid"
chmod 1700 "$TMP/spec/tree/sticky"
mkfifo "$TMP/spec/tree/pipe" 2>/dev/null
chmod 600 "$TMP/spec/tree/pipe" 2>/dev/null
printf 'plain\n' >"$TMP/spec/tree/f"
find "$TMP/spec/tree" -exec touch -h -d @1700000000 {} +
# One line per entry, name, type and mode.  `find` and `stat` rather than
# `find -printf`, since this machine's find is bfs.
tmodes() {
	(cd "$1" 2>/dev/null && find . -mindepth 1 | sort | while read -r p; do
		printf '%s %s\n' "$p" "$(stat -c '%F %a' "$p")"
	done)
}
# The fixture first: a filesystem or a container that cannot make a FIFO
# would otherwise leave the three claims below comparing two ordinary trees.
eq "the special-member fixture has a FIFO and the two directory bits" \
	"$(tmodes "$TMP/spec/tree" | grep -c -e 'fifo 600' -e 'directory 2700' -e 'directory 1700')" 3

(cd "$TMP/spec" && "$TARX" -cf ../spec-x.tar tree) 2>/dev/null
rm -rf "$TMP/spec-xg" "$TMP/spec-xx"
mkdir -p "$TMP/spec-xg" "$TMP/spec-xx"
"$TARX" -xf "$TMP/spec-x.tar" -C "$TMP/spec-xx" >/dev/null 2>&1
if oracle "GNU tar -xf, the reference extraction of tarx's special members" \
	"$GNUTAR" -xf "$TMP/spec-x.tar" -C "$TMP/spec-xg"
then
	same "special: tarx's archive extracts to the same types and modes under both" \
		"$(tmodes "$TMP/spec-xx")" "$(tmodes "$TMP/spec-xg")"
fi
same_tv "special: whole -tv listing of tarx's archive is byte-identical" \
	"$TMP/spec-x.tar"
# ... and the stored bits are the bits that went in, which the comparison
# above cannot see, both extractions having dropped them.
rm -rf "$TMP/spec-xp"; mkdir -p "$TMP/spec-xp"
if oracle "GNU tar -xpf, to read the stored directory bits back" \
	"$GNUTAR" -xpf "$TMP/spec-x.tar" -C "$TMP/spec-xp"
then
	same "special: tarx stored setgid, sticky and the FIFO verbatim (GNU -xp)" \
		"$(tmodes "$TMP/spec-xp/tree")" "$(tmodes "$TMP/spec/tree")"
fi
# The other direction: GNU tar's archive of the same tree, read by tarx.
rm -rf "$TMP/spec-gx" "$TMP/spec-gg"
mkdir -p "$TMP/spec-gx" "$TMP/spec-gg"
if oracle "GNU tar -cf, the special-member archive for the read direction" \
	"$GNUTAR" -cf "$TMP/spec-g.tar" -C "$TMP/spec" tree
then
	"$TARX" -xf "$TMP/spec-g.tar" -C "$TMP/spec-gx" >/dev/null 2>&1
	if oracle "GNU tar -xf, its own extraction of that archive" \
		"$GNUTAR" -xf "$TMP/spec-g.tar" -C "$TMP/spec-gg"
	then
		same "special: GNU tar's archive extracts the same way through tarx" \
			"$(tmodes "$TMP/spec-gx")" "$(tmodes "$TMP/spec-gg")"
	fi
	same_tv "special: whole -tv listing of GNU tar's archive is byte-identical" \
		"$TMP/spec-g.tar"
fi
rm -rf "$TMP/spec" "$TMP/spec-x.tar" "$TMP/spec-g.tar" "$TMP/spec-xg" \
	"$TMP/spec-xx" "$TMP/spec-xp" "$TMP/spec-gx" "$TMP/spec-gg"

# ===================================================================== #
# 4. long-path encodings: prefix split vs pax                           #
# ===================================================================== #
# The splittable 150-byte path must go in prefix+name with NO pax header; the
# unsplittable one must produce one.  Checked by reading the raw header bytes,
# because "it extracted fine" would pass either way.
python3 - "$TMP/x.tar" <<'PY' && ok "long paths use the right encodings" || no "long paths use the right encodings"
import sys
data = open(sys.argv[1], 'rb').read()
split_seen = pax_seen = paxlink_seen = False
off = 0
while off + 512 <= len(data):
    h = data[off:off+512]
    if h == b'\0'*512:
        break
    name = h[0:100].split(b'\0')[0].decode()
    prefix = h[345:500].split(b'\0')[0].decode()
    typ = chr(h[156])
    size = int(h[124:136].split(b'\0')[0].strip() or b'0', 8)
    if typ == 'x':
        body = data[off+512:off+512+size].decode()
        if 'linkpath=' in body:
            paxlink_seen = True
        elif ' path=' in body:
            pax_seen = True
    if prefix and 's'*25 in name:
        split_seen = True
        assert len(prefix) <= 155 and len(name) <= 100
        assert len(prefix + '/' + name) == len('tree/' + 'split/'*20 + 's'*25)
    off += 512 + (size + 511) // 512 * 512
assert split_seen, "no ustar prefix/name split emitted"
assert pax_seen, "no pax extended header path= emitted"
assert paxlink_seen, "no pax extended header linkpath= emitted"
PY

# ===================================================================== #
# 5. end-of-archive: exactly two zero blocks                            #
# ===================================================================== #
python3 - "$TMP/x.tar" <<'PY' && ok "archive ends with two 512-byte zero blocks" || no "archive ends with two 512-byte zero blocks"
import sys
d = open(sys.argv[1], 'rb').read()
assert len(d) % 512 == 0, len(d)
assert d[-1024:] == b'\0' * 1024
assert d[-1536:-1024] != b'\0' * 512, "more than two trailing zero blocks"
PY

# ===================================================================== #
# 6. base-256 size encoding: a 9 GiB member                             #
# ===================================================================== #
BIGSZ=9663676416
BIG_RAN=0
# `truncate -s 9G` makes a SPARSE file, so it succeeds on a filesystem far
# too small to hold one.  That was the whole guard, and the extracted copy is
# written as 9 GiB of literal zeros, because tarx has no hole detection on
# the write side, so it needs the space for real.  A fresh clone on a 7.7 GiB
# /tmp therefore reported three failures here rather than the skip this
# suite's README promised.  Ask the filesystem how much room it has.
BIG_NEED=10737418240
bigfree=$(( $(stat -f -c %a "$TMP") * $(stat -f -c %S "$TMP") ))
if [ "${TARX_SKIP_BIG:-0}" = 1 ]; then
	echo "skip big-file (base-256) tests: TARX_SKIP_BIG=1"
elif [ "$bigfree" -lt "$BIG_NEED" ]; then
	echo "skip big-file (base-256) tests: $((bigfree / 1048576)) MiB free under" \
		"$TMP, and the 9 GiB member needs $((BIG_NEED / 1048576)) MiB written out"
elif ! (mkdir -p "$TMP/big" && truncate -s 9G "$TMP/big/big.bin") 2>/dev/null; then
	echo "skip big-file (base-256) tests: filesystem will not make a 9G file"
else
	BIG_RAN=1
	# Piped so neither side needs 9 GiB of archive on disk.
	got=$("$TARX" -cf - -C "$TMP" big | "$GNUTAR" -tvf - | awk '/big.bin/{print $3}')
	eq "tarx->GNU: GNU tar reads our base-256 9G size" "$got" "$BIGSZ"
	got=$("$GNUTAR" -cf - -C "$TMP" big | "$TARX" -tvf - | awk '/big.bin/{print $3}')
	eq "GNU->tarx: tarx reads GNU's base-256 9G size" "$got" "$BIGSZ"
	mkdir -p "$TMP/bigx"
	assert "tarx round-trips a 9G member" \
		bash -c "set -o pipefail; '$TARX' -cf - -C '$TMP' big | '$TARX' -xf - -C '$TMP/bigx'"
	eq "9G member extracts at full size" "$(stat -c %s "$TMP/bigx/big/big.bin")" "$BIGSZ"
	assert "9G member is byte-identical" cmp "$TMP/big/big.bin" "$TMP/bigx/big/big.bin"
	# --format=posix does not use the base-256 field at all: it writes a
	# pax `size=` record and leaves the fixed field ZERO.  Both legs above
	# use the default gnu format, so this path was untested, and tarx
	# ignored the keyword: it listed the member as 0 bytes and then read
	# its 9 GiB of data as header blocks.
	got=$("$GNUTAR" --format=posix -cf - -C "$TMP" big | "$TARX" -tvf - | awk '/big.bin/{print $3}')
	eq "GNU(posix)->tarx: tarx reads the pax size= record" "$got" "$BIGSZ"
	rm -f "$TMP/bigx/big/big.bin" "$TMP/big/big.bin"
fi

# ===================================================================== #
# 6a. the pax size= record, without 9 GiB of it                         #
# ===================================================================== #
# GNU tar only emits size= for a member too large for the fixed field, so a
# small one has to be hand-written -- but GNU tar reads it, and is the oracle
# for both the listing and the extracted bytes.  This runs whether or not
# there is room for the 9 GiB cases, which is where the keyword was found.
python3 - "$TMP/paxsize.tar" <<'PSPY'
import sys

def hdr(name, typ='0', size=0):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

body = b'twelve bytes'
# The length prefix counts itself, so it is a fixpoint, not a constant.
base = len('size=%d\n' % len(body)) + 1
n = base
while True:
    m = base + len(str(n))
    if m == n:
        break
    n = m
recs = b'%d size=%d\n' % (n, len(body))
assert len(recs) == n, recs
# The fixed size field says 0; only the pax record says 12.  A reader that
# ignores the record extracts an empty file and then takes `body` for a
# header.  A second member follows so that mis-parse has somewhere to go.
out = (hdr('PaxHeaders/x', 'x', len(recs)) + recs + b'\0' * (512 - len(recs))
       + hdr('sized', '0', 0) + body + b'\0' * (512 - len(body))
       + hdr('after', '0', 0))
open(sys.argv[1], 'wb').write(out + b'\0' * 1024)
PSPY
same_tv "pax size= overrides the fixed field in the listing" "$TMP/paxsize.tar"
rm -rf "$TMP/ps-x" "$TMP/ps-g"; mkdir -p "$TMP/ps-x" "$TMP/ps-g"
assert "pax size=: tarx extracts it" "$TARX" -xf "$TMP/paxsize.tar" -C "$TMP/ps-x"
oracle "GNU tar -xf, the reference extraction of the pax size= archive" \
	"$GNUTAR" -xf "$TMP/paxsize.tar" -C "$TMP/ps-g"
samedir "pax size=: extracted tree matches GNU's" "$TMP/ps-g" "$TMP/ps-x"
rm -rf "$TMP/ps-x" "$TMP/ps-g" "$TMP/paxsize.tar"

# bad_pax <tag> <archive>  -- a pax record GNU tar refuses.  It reports, exits
# 2 and still lists the member from the fixed field, so the verdict AND the
# listing are both the answer.  One archive per case: three bad records in one
# archive let a mutant through, because two of the three still warned and the
# third's member listed the same either way, so the per-archive verdict and
# the per-archive diff both agreed while one case had stopped working.
bad_pax() {
	local tag=$1 ar=$2 g x
	"$GNUTAR" -tvf "$ar" >"$TMP/bp.gnu" 2>/dev/null; g=$?
	"$TARX" -tvf "$ar" >"$TMP/bp.tarx" 2>/dev/null; x=$?
	if [ "$g" -ne 0 ] && [ "$x" -ne 0 ] && [ -s "$TMP/bp.gnu" ] &&
	   diff -q "$TMP/bp.gnu" "$TMP/bp.tarx" >/dev/null; then
		ok "bad pax record[$tag]: both refuse it and list the same members"
	else
		no "bad pax record[$tag]: both refuse it and list the same members (GNU tar rc=$g $(wc -l <"$TMP/bp.gnu") lines, tarx rc=$x $(wc -l <"$TMP/bp.tarx") lines)"
	fi
	rm -f "$TMP/bp.gnu" "$TMP/bp.tarx"
}

# ===================================================================== #
# 6c. the pax mtime= record                                             #
# ===================================================================== #
# The fixed mtime field holds 11 octal digits, so it stops at 8589934591,
# about the year 2242, and it cannot carry a sign at all.  For anything
# outside that `--format=posix` writes an `mtime=` record and leaves the fixed
# field ZERO, exactly as it does for `size=`, so ignoring the keyword did not
# drop a fraction, it read 4505-02-05 and 1969-12-20 as 1970-01-01, in the
# listing and in what extraction set on disk.
mkdir -p "$TMP/pm"
touch -d @80000000000 "$TMP/pm/future"
touch -d @-1000000 "$TMP/pm/past"
pm_fut=$(stat -c %Y "$TMP/pm/future")
pm_past=$(stat -c %Y "$TMP/pm/past")
# A filesystem may clamp a far-future mtime to its own maximum (ext4 stops in
# 2446), so the fixture is measured rather than assumed: both values have to
# be outside what the fixed field can hold, or GNU tar writes no record and
# everything below compares two identical listings and proves nothing.
if [ "$pm_fut" -gt 8589934591 ] && [ "$pm_past" -lt 0 ]; then
	ok "the mtime fixture is outside the fixed field's range"
else
	no "the mtime fixture is outside the fixed field's range (future $pm_fut, past $pm_past)"
fi
if oracle "GNU tar --format=posix of the out-of-range mtimes" \
	"$GNUTAR" --format=posix -cf "$TMP/pm.tar" -C "$TMP/pm" future past
then
	# Which encoding is in the archive, for the same reason the sparse legs
	# check theirs: if a future GNU tar put the value in a base-256 field
	# instead, every comparison below would still pass while testing the
	# path that already worked.
	python3 - "$TMP/pm.tar" "$pm_fut" "$pm_past" <<'PMPY' && ok "GNU tar wrote mtime= records and zeroed the fixed field" || no "GNU tar wrote mtime= records and zeroed the fixed field"
import sys
d = open(sys.argv[1], 'rb').read()
want = {sys.argv[2], sys.argv[3]}
recs, off = set(), 0
while off + 512 <= len(d) and d[off:off+512] != b'\0' * 512:
    h = d[off:off+512]
    size = int(h[124:136].rstrip(b'\0 ') or b'0', 8)
    if chr(h[156]) == 'x':
        for r in d[off+512:off+512+size].split(b'\n'):
            if b' mtime=' in r:
                recs.add(r.split(b'=', 1)[1].decode())
    else:
        assert h[136:147] == b'0' * 11, 'fixed mtime field is not zero: %r' % h[136:148]
    off += 512 + (size + 511) // 512 * 512
assert recs == want, 'records %r, fixture mtimes %r' % (recs, want)
PMPY
	same_tv "pax mtime=: whole -tv listing is byte-identical" "$TMP/pm.tar"
	rm -rf "$TMP/pm-x" "$TMP/pm-g"; mkdir -p "$TMP/pm-x" "$TMP/pm-g"
	assert "pax mtime=: tarx extracts it" "$TARX" -xf "$TMP/pm.tar" -C "$TMP/pm-x"
	if oracle "GNU tar -xf, the reference extraction of the mtime archive" \
		"$GNUTAR" -xf "$TMP/pm.tar" -C "$TMP/pm-g"
	then
		# Against GNU's own extraction and not against the fixture,
		# because a destination filesystem is free to clamp what it
		# cannot store and both sides then land on the same value.
		for f in future past; do
			same "pax mtime=: extracted $f mtime matches GNU's extract" \
				"$(stat -c %Y "$TMP/pm-x/$f" 2>/dev/null)" \
				"$(stat -c %Y "$TMP/pm-g/$f" 2>/dev/null)"
		done
	fi
fi

# Malformed records, one archive each: "notanumber", and a value past
# int64, which GNU tar reports as out of range.
python3 - "$TMP" <<'PMBAD'
import sys
tmp = sys.argv[1]

def hdr(name, typ='0', size=0, mtime=1700000000):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % mtime
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

def rec(k, v):
    base = len(k) + len(v) + 3
    n = base
    while True:
        m = base + len(str(n))
        if m == n:
            break
        n = m
    return b'%d %s=%s\n' % (n, k.encode(), v.encode())

for tag, val in (('mtime-junk', 'notanumber'), ('mtime-range', '9' * 21)):
    r = rec('mtime', val)
    out = (hdr('PaxHeaders/x', 'x', len(r)) + r + b'\0' * (512 - len(r))
           + hdr(tag, '0', 0))
    open('%s/bad-%s.tar' % (tmp, tag), 'wb').write(out + b'\0' * 1024)
PMBAD
for tag in mtime-junk mtime-range; do
	bad_pax "$tag" "$TMP/bad-$tag.tar"
	rm -f "$TMP/bad-$tag.tar"
done
rm -rf "$TMP/pm" "$TMP/pm-x" "$TMP/pm-g" "$TMP/pm.tar"

# ===================================================================== #
# 6d. the pax uid= and gid= records                                     #
# ===================================================================== #
# The fixed uid/gid fields are 7 octal digits, so they stop at 2097151.
# Above that `--format=posix` writes uid=/gid= records and zeroes the fields,
# and since no such user exists it leaves uname/gname empty too -- which is
# the case where GNU tar lists the NUMBER, so the record is the only
# ownership information in the archive and tarx listed 0/0.
mkdir -p "$TMP/pi" && echo owned >"$TMP/pi/f"
if oracle "GNU tar --format=posix with an owner over 2097151" \
	"$GNUTAR" --format=posix --owner=3000000 --group=4000000 \
	-cf "$TMP/pi.tar" -C "$TMP/pi" f
then
	python3 - "$TMP/pi.tar" <<'PIPY' && ok "GNU tar wrote uid=/gid= records and zeroed the fixed fields" || no "GNU tar wrote uid=/gid= records and zeroed the fixed fields"
import sys
d = open(sys.argv[1], 'rb').read()
recs, off = {}, 0
while off + 512 <= len(d) and d[off:off+512] != b'\0' * 512:
    h = d[off:off+512]
    size = int(h[124:136].rstrip(b'\0 ') or b'0', 8)
    if chr(h[156]) == 'x':
        for r in d[off+512:off+512+size].split(b'\n'):
            for key in (b'uid', b'gid'):
                if b' ' + key + b'=' in r:
                    recs[key] = r.split(b'=', 1)[1].decode()
    else:
        assert h[108:115] == b'0' * 7, 'uid field is not zero: %r' % h[108:116]
        assert h[116:123] == b'0' * 7, 'gid field is not zero: %r' % h[116:124]
        assert h[265] == 0 and h[297] == 0, 'uname/gname is not empty'
    off += 512 + (size + 511) // 512 * 512
assert recs == {b'uid': '3000000', b'gid': '4000000'}, recs
PIPY
	same_tv "pax uid=/gid=: whole -tv listing is byte-identical" "$TMP/pi.tar"
fi
# An id record is nothing to extraction: tarx never chowns, which is a stated
# non-goal, so the listing is the whole of what these keywords reach.

# Hand-written cases GNU tar will not write.  A uname that IS set alongside
# a uid record, where the name wins and the record is invisible; and records
# GNU tar refuses, negative, over its own 0..4294967295, and not a number.
python3 - "$TMP/pi-name.tar" "$TMP" <<'PIBAD'
import sys

def hdr(name, typ='0', size=0, uid=0, gid=0, uname=b'', gname=b''):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % uid
    h[116:124] = b'%07o\0' % gid
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:265+len(uname)] = uname
    h[297:297+len(gname)] = gname
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

def rec(k, v):
    base = len(k) + len(v) + 3
    n = base
    while True:
        m = base + len(str(n))
        if m == n:
            break
        n = m
    return b'%d %s=%s\n' % (n, k.encode(), v.encode())

def pax(records, member):
    recs = b''.join(rec(k, v) for k, v in records)
    return (hdr('PaxHeaders/x', 'x', len(recs)) + recs
            + b'\0' * (-len(recs) % 512) + member)

open(sys.argv[1], 'wb').write(
    pax([('uid', '3000000'), ('gid', '4000000')],
        hdr('named', '0', 0, uid=7, gid=9, uname=b'bob', gname=b'crew'))
    + b'\0' * 1024)
# One archive per case: three bad records in one archive let a mutant
# through, because two of the three still warned and the third's member
# listed the same value either way.
# uid-range is past GNU tar's own 0..4294967295 and still inside int64, so
# it is the only one of these that the upper bound catches: a value of
# twenty nines overflows strtoll and is refused one step earlier.
for tag, k, v in (('uid-negative', 'uid', '-5'),
                  ('uid-range', 'uid', '5000000000'),
                  ('uid-int64', 'uid', '9' * 20),
                  ('gid-junk', 'gid', 'abc')):
    open('%s/bad-%s.tar' % (sys.argv[2], tag), 'wb').write(
        pax([(k, v)], hdr(tag, '0', 0, uid=7, gid=9)) + b'\0' * 1024)
PIBAD
same_tv "a uid= record beside a uname: the name wins, as GNU tar lists it" \
	"$TMP/pi-name.tar"
for tag in uid-negative uid-range uid-int64 gid-junk; do
	bad_pax "$tag" "$TMP/bad-$tag.tar"
	rm -f "$TMP/bad-$tag.tar"
done
rm -rf "$TMP/pi" "$TMP/pi.tar" "$TMP/pi-name.tar"

# ===================================================================== #
# 6e. the pax uname= and gname= records                                 #
# ===================================================================== #
# The fixed uname/gname fields are 32 bytes.  GNU tar truncates a longer
# owner name to fit (31 bytes and a NUL) and writes the whole of it in a
# record, and it lists the record, so tarx listed 31 bytes of a 40-byte
# owner.  The record is the only place the full name exists in the archive.
mkdir -p "$TMP/pn" && echo owned >"$TMP/pn/f"
pn_u=$(python3 -c 'print("u" * 40)')
pn_g=$(python3 -c 'print("g" * 36)')
if oracle "GNU tar --format=posix with an owner name over 32 bytes" \
	"$GNUTAR" --format=posix --owner="$pn_u:1234" --group="$pn_g:5678" \
	-cf "$TMP/pn.tar" -C "$TMP/pn" f
then
	python3 - "$TMP/pn.tar" "$pn_u" "$pn_g" <<'PNPY' && ok "GNU tar wrote uname=/gname= records and truncated the fixed fields" || no "GNU tar wrote uname=/gname= records and truncated the fixed fields"
import sys
d, un, gn = open(sys.argv[1], 'rb').read(), sys.argv[2], sys.argv[3]
recs, off = {}, 0
while off + 512 <= len(d) and d[off:off+512] != b'\0' * 512:
    h = d[off:off+512]
    size = int(h[124:136].rstrip(b'\0 ') or b'0', 8)
    if chr(h[156]) == 'x':
        for r in d[off+512:off+512+size].split(b'\n'):
            for key in (b'uname', b'gname'):
                if b' ' + key + b'=' in r:
                    recs[key] = r.split(b'=', 1)[1].decode()
    else:
        # 31 bytes and a NUL, which is the whole point: the field cannot
        # hold the name and what is in it is not the name.
        assert h[265:297] == un[:31].encode() + b'\0', repr(h[265:297])
        assert h[297:329] == gn[:31].encode() + b'\0', repr(h[297:329])
    off += 512 + (size + 511) // 512 * 512
assert recs == {b'uname': un, b'gname': gn}, recs
PNPY
	same_tv "pax uname=/gname=: whole -tv listing is byte-identical" "$TMP/pn.tar"
fi

# Two hand-written cases.  An EMPTY uname record beside a fixed field that IS
# set: GNU tar ignores the field and lists the uid, so an empty record is "no
# name" rather than the empty string, and tarx printed nothing at all for the
# owner.  And a record beside an empty field, where the name has to win over
# the uid that an empty field would otherwise list.
python3 - "$TMP" <<'PNHAND'
import sys
tmp = sys.argv[1]

def hdr(name, typ='0', size=0, uid=0, gid=0, uname=b'', gname=b''):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % uid
    h[116:124] = b'%07o\0' % gid
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:265+len(uname)] = uname
    h[297:297+len(gname)] = gname
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

def rec(k, v):
    base = len(k) + len(v) + 3
    n = base
    while True:
        m = base + len(str(n))
        if m == n:
            break
        n = m
    return b'%d %s=%s\n' % (n, k.encode(), v.encode())

def pax(records, member):
    recs = b''.join(rec(k, v) for k, v in records)
    return (hdr('PaxHeaders/x', 'x', len(recs)) + recs
            + b'\0' * (-len(recs) % 512) + member)

open(tmp + '/pn-empty.tar', 'wb').write(
    pax([('uname', ''), ('gname', '')],
        hdr('emptyrec', '0', 0, uid=500, gid=600,
            uname=b'bob', gname=b'crew')) + b'\0' * 1024)
open(tmp + '/pn-overid.tar', 'wb').write(
    pax([('uid', '3000000'), ('uname', 'alice')],
        hdr('overid', '0', 0)) + b'\0' * 1024)
PNHAND
same_tv "an empty pax uname record is no name: GNU tar lists the uid" \
	"$TMP/pn-empty.tar"
same_tv "a pax uname record beats the uid an empty field would list" \
	"$TMP/pn-overid.tar"
rm -rf "$TMP/pn" "$TMP/pn.tar" "$TMP/pn-empty.tar" "$TMP/pn-overid.tar"

# ===================================================================== #
# 6b. GNU sparse members, all four encodings GNU tar can still write    #
# ===================================================================== #
# The whole point of a sparse file is where the holes are, so the fixture has
# a hole at offset 0, six more at different offsets, and ends in a hole -- the
# last is the classic off-by-one, because only the final ftruncate puts it
# back.  `holes` has eight data extents, more than the four an old-GNU 'S'
# header can hold, so it also forces the continuation-block chain.
#
# Three things are asserted per format and they catch different failures.
# `cmp` against the original catches a hole in the wrong PLACE, because the
# bytes move.  The apparent size catches a lost trailing hole.  And
# `stat -c %b` against what GNU TAR'S OWN EXTRACTION allocated catches writing
# the holes out as real zero blocks -- compared to the oracle rather than to a
# number of our own, because whether a gap becomes a hole is the filesystem's
# decision and not ours.
mkdir -p "$TMP/sparse"
# A fixture with no holes tests nothing, so the holes are proven to be there
# before anything below is believed -- and proven to be THE holes the builder
# asked for.  This used to compare the allocated blocks against half the
# apparent size, which is a bound with room in it: the fixture writes 4 MiB
# into 10 MiB, so two of its eight holes could have been filled in and the
# comparison would still have passed, and so would a filesystem that had put
# the holes somewhere else entirely.  SEEK_DATA and SEEK_HOLE give the map,
# and the map is the thing the rest of this section is about.
#
# The name of this check is also why it has no numbers in it any more.  It
# had the block count and the apparent size in it, and section 9 matches
# check names between runs, so a filesystem that allocates differently
# renamed the check and took it off both of those lists.
if python3 - "$TMP/sparse" >"$TMP/spmap.out" 2>&1 <<'PY'
import sys, os
d = sys.argv[1]
f = open(os.path.join(d, 'holes'), 'wb')
f.seek(1 << 20)                     # hole at the very start
want = []
for i in range(8):
    f.seek((2 * i + 2) << 19)       # 512 KiB of data every 1 MiB
    want.append(((2 * i + 2) << 19, 1 << 19))
    f.write(bytes([65 + i]) * (1 << 19))
f.truncate(10 << 20)                # ... and a 1 MiB hole at the very end
f.close()
open(os.path.join(d, 'allhole'), 'wb').truncate(1 << 20)   # nothing but hole
open(os.path.join(d, 'dense'), 'wb').write(b'not sparse at all\n')

# Walk the extents the filesystem actually holds.  A filesystem is free to
# allocate more than was written, so this is the one place the suite would
# rather be told than guess: a mismatch prints both maps.
fd = os.open(os.path.join(d, 'holes'), os.O_RDONLY)
end = os.lseek(fd, 0, os.SEEK_END)
got, at = [], 0
while at < end:
    try:
        data = os.lseek(fd, at, os.SEEK_DATA)
    except OSError:
        break                       # no data after `at`: the rest is hole
    try:
        hole = os.lseek(fd, data, os.SEEK_HOLE)
    except OSError:
        hole = end
    got.append((data, hole - data))
    at = hole
os.close(fd)
assert end == 10 << 20, 'apparent size is %d' % end
assert got == want, 'extents are %r, not %r' % (got, want)
print('%d extents, %r' % (len(got), got))
PY
then
	ok "the sparse fixture's holes are where the builder put them"
else
	no "the sparse fixture's holes are where the builder put them ($(tail -c 300 "$TMP/spmap.out" | tr '\n' ' '))"
fi

# Which encoding is actually in the archive.  --sparse-version is only honoured
# by --format=posix; gnu and oldgnu write the old 'S' header whatever is asked
# for, so without this the five legs below could all be testing one format.
cat >"$TMP/sparsefmt.py" <<'PY'
import sys
d = open(sys.argv[1], 'rb').read()
off, seen = 0, set()
while off + 512 <= len(d) and d[off:off+512] != b'\0' * 512:
    h = d[off:off+512]
    tf = chr(h[156])
    size = int(h[124:136].rstrip(b'\0 ').decode() or '0', 8)
    off += 512
    if tf == 'S':
        seen.add('oldgnu-S')
        # The continuation blocks of an 'S' map sit between the header and
        # the data and are NOT counted in the size field.  Walking over them
        # as though they were headers is how the first version of this
        # checker crashed on exactly the archives it was written for.
        ext = h[482]
        while ext:
            ext = d[off + 504]
            off += 512
    elif tf == 'x':
        body = d[off:off+size]
        if b'GNU.sparse.major=1' in body:
            seen.add('1.0')
        elif b'GNU.sparse.map=' in body:
            seen.add('0.1')
        elif b'GNU.sparse.numbytes=' in body:
            seen.add('0.0')
    off += ((size + 511) // 512) * 512
print(','.join(sorted(seen)) or 'none')
PY

sparse_leg() {
	local tag=$1 want=$2; shift 2
	local ar=$TMP/sp-$tag.tar
	rm -rf "$TMP/sp-x-$tag" "$TMP/sp-g-$tag"
	mkdir -p "$TMP/sp-x-$tag" "$TMP/sp-g-$tag"
	if ! "$GNUTAR" --sparse "$@" -cf "$ar" -C "$TMP/sparse" \
	     holes allhole dense 2>/dev/null; then
		no "GNU tar writes $tag sparse members"
		return
	fi
	eq "GNU tar really wrote $tag (oracle sanity)" \
		"$(python3 "$TMP/sparsefmt.py" "$ar")" "$want"
	assert "sparse[$tag]: tarx -x succeeds" \
		"$TARX" -xf "$ar" -C "$TMP/sp-x-$tag"
	# The reference extraction.  Its status was dropped, and the two stat
	# comparisons below read it on both sides, so an oracle that extracted
	# nothing left them comparing "" with "".
	oracle "GNU tar -xf $tag, the reference extraction" \
		"$GNUTAR" -xf "$ar" -C "$TMP/sp-g-$tag" || return
	local f
	for f in holes allhole dense; do
		# apparent size AND allocated blocks, both against GNU's own
		# extraction of the same archive.
		same "sparse[$tag]: $f size and allocation match GNU's extract" \
			"$(stat -c '%s %b' "$TMP/sp-x-$tag/$f" 2>/dev/null)" \
			"$(stat -c '%s %b' "$TMP/sp-g-$tag/$f" 2>/dev/null)"
		assert "sparse[$tag]: $f is byte-identical to the original" \
			cmp "$TMP/sparse/$f" "$TMP/sp-x-$tag/$f"
	done
	# -t must report the apparent size, not the stored one.  This compared
	# the third column of the two listings; the whole line costs nothing
	# more and covers the rest of them.
	same_tv "sparse[$tag]: whole -tv listing is byte-identical" "$ar"
	rm -rf "$TMP/sp-x-$tag" "$TMP/sp-g-$tag" "$ar"
}

sparse_leg oldgnu  oldgnu-S --format=oldgnu
sparse_leg gnu     oldgnu-S --format=gnu
sparse_leg pax0.0  0.0      --format=posix --sparse-version=0.0
sparse_leg pax0.1  0.1      --format=posix --sparse-version=0.1
sparse_leg pax1.0  1.0      --format=posix --sparse-version=1.0

# Three hops with GNU in the middle: tarx has to read a sparse member and
# write it back as an ordinary dense one that GNU still accepts.  tarx cannot
# write sparse members yet, so this is the whole of the write half.
mkdir -p "$TMP/sp-hop" "$TMP/sp-hop-out"
oracle "GNU tar writes the sparse member for the three-hop" \
	"$GNUTAR" --sparse --format=gnu -cf "$TMP/sp-hop.tar" -C "$TMP/sparse" holes
assert "sparse: tarx reads the member for the three-hop" \
	"$TARX" -xf "$TMP/sp-hop.tar" -C "$TMP/sp-hop"
# pipefail, and bash not sh, because the status of a pipeline is the status of
# its LAST command: tarx could die here and GNU tar's 0 would report a pass.
assert "sparse: tarx -> GNU reads back the de-sparsed member" \
	bash -c "set -o pipefail; '$TARX' -cf - -C '$TMP/sp-hop' holes | '$GNUTAR' -xf - -C '$TMP/sp-hop-out'"
assert "sparse: GNU -> tarx -> GNU is byte-identical" \
	cmp "$TMP/sparse/holes" "$TMP/sp-hop-out/holes"
rm -rf "$TMP/sp-hop" "$TMP/sp-hop-out" "$TMP/sp-hop.tar" "$TMP/sparse" \
	"$TMP/sparsefmt.py"

# ===================================================================== #
# 6h. which of the two apparent sizes a sparse member really has       #
# ===================================================================== #
# Every sparse fixture above comes out of GNU tar, and GNU tar writes a
# zero-length extent at the apparent end of each sparse member it produces.
# So the declared apparent size and the end of the map are the same number in
# every archive the suite had, and nothing could see which of the two a
# reader uses.  They are different numbers: GNU tar extracts to the end of
# the last extent in the MAP and ignores the declared size, and tarx
# ftruncated to the declared size, so a hand-written member with one 512-byte
# extent and a declared size of 4096 came out 4096 bytes long against GNU
# tar's 512.
#
# The same question, and the same answer, in three of the four encodings: the
# old-GNU 'S' header, pax 0.1 with the map in a record, and pax 1.0 with the
# map in the member data.  All three feed one map, so one rule fixes all
# three, which is exactly why the check covers all three rather than the one
# that found it.
#
# The marker cases are the control.  Ignoring the declared size is only half
# a rule: a reader that took the end from the DATA extents alone would hand
# back 512 bytes for an archive GNU tar gives 4096, because the thing that
# carries the trailing hole is a zero-length extent holding nothing but its
# offset.  Each pair below is the same member with and without that marker.
python3 - "$TMP/smap" <<'SMAPPY'
import os, sys

def num(v):
    return b'%011o\0' % v

NUL = b'\0' * 12
BAD = b'ZZZZZZZZZZZ\0'


def hdr(slots, real, isext, size):
    h = bytearray(512)
    h[0:2] = b'sp'
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord('S')
    h[257:265] = b'ustar  \0'          # the old-GNU magic, not 'ustar\0' '00'
    for i, (o, n) in enumerate(slots):
        h[386 + i * 24:386 + i * 24 + 12] = o
        h[386 + i * 24 + 12:386 + i * 24 + 24] = n
    h[482] = isext
    h[483:495] = num(real)
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


def cont(slots, isext=0):
    c = bytearray(512)
    for i, (o, n) in enumerate(slots):
        c[i * 24:i * 24 + 12] = o
        c[i * 24 + 12:i * 24 + 24] = n
    c[504] = isext
    return bytes(c)


def pad(b):
    return b + b'\0' * (-len(b) % 512)


def archive(head, data, conts=b''):
    return head + conts + pad(data) + b'\0' * 1024


def ustar(name, typ, size):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


def recs(pairs):
    out = b''
    for k, v in pairs:
        base = len(k) + len(v) + 3
        n = base
        while True:
            m = base + len(str(n))
            if m == n:
                break
            n = m
        out += b'%d %s=%s\n' % (n, k.encode(), v.encode())
    return out


def pax01(real, extents, data):
    r = recs([('GNU.sparse.size', str(real)),
              ('GNU.sparse.numblocks', str(len(extents))),
              ('GNU.sparse.map',
               ','.join('%d,%d' % (o, l) for o, l in extents)),
              ('GNU.sparse.name', 'sp')])
    return (ustar('PaxHeaders/x', 'x', len(r)) + pad(r)
            + ustar('GNUSparseFile.0/sp', '0', len(data)) + pad(data)
            + b'\0' * 1024)


def pax10(real, extents, data):
    r = recs([('GNU.sparse.major', '1'), ('GNU.sparse.minor', '0'),
              ('GNU.sparse.name', 'sp'), ('GNU.sparse.realsize', str(real))])
    m = ('%d\n' % len(extents)).encode()
    for o, l in extents:
        m += ('%d\n%d\n' % (o, l)).encode()
    m = pad(m)
    return (ustar('PaxHeaders/x', 'x', len(r)) + pad(r)
            + ustar('GNUSparseFile.0/sp', '0', len(m) + len(data)) + m
            + pad(data) + b'\0' * 1024)


# One 512-byte extent at offset 0 and a declared apparent size of 4096, with
# and without the zero-length extent at 4096 that GNU tar would have written.
cases = {}
cases['real_beyond_S'] = archive(
    hdr([(num(0), num(512)), (NUL, NUL), (NUL, NUL), (NUL, NUL)],
        4096, 0, 512), b'A' * 512)
cases['marker_S'] = archive(
    hdr([(num(0), num(512)), (num(4096), num(0)), (NUL, NUL), (NUL, NUL)],
        4096, 0, 512), b'A' * 512)
cases['real_beyond_pax01'] = pax01(4096, [(0, 512)], b'A' * 512)
cases['marker_pax01'] = pax01(4096, [(0, 512), (4096, 0)], b'A' * 512)
cases['real_beyond_pax10'] = pax10(4096, [(0, 512)], b'A' * 512)
cases['marker_pax10'] = pax10(4096, [(0, 512), (4096, 0)], b'A' * 512)

# Where the map ENDS, which is the other question these slots answer.  A
# numbytes field starting with a NUL terminates it, and GNU tar then reads
# nothing further; tarx parsed every slot.  Each of these has its declared
# size set to the end of the extents the map really holds, so the file end is
# not a second variable in them.
#
# Garbage in the OFFSET field of the terminating slot.  GNU tar never parses
# it; tarx refused the archive for it.
cases['past_end_hdr'] = archive(
    hdr([(num(0), num(512)), (num(1024), num(512)), (BAD, NUL), (NUL, NUL)],
        1536, 0, 1024),
    b'A' * 512 + b'B' * 512)
# The same thing in a continuation block: four extents in the header, a fifth
# in the block, then the terminator with garbage past it.
cases['past_end_cont'] = archive(
    hdr([(num(0), num(512)), (num(1024), num(512)),
         (num(2048), num(512)), (num(3072), num(512))], 4608, 1, 512 * 5),
    b'A' * 512 * 5,
    cont([(num(4096), num(512)), (NUL, NUL), (BAD, NUL)]))
# A garbage numbytes field is not a terminator and not a number: GNU tar
# calls that an invalid sparse member and so must tarx.  The control for the
# two above, since a rule that stopped at the first unparseable field
# whatever it was would satisfy them both and lose this one.
cases['bad_numbytes'] = archive(
    hdr([(num(0), num(512)), (NUL, BAD), (NUL, NUL), (NUL, NUL)],
        512, 0, 512),
    b'A' * 512)
# The map ends inside the header while isextended says a continuation block
# follows.  GNU tar stops at the terminator and does not consume the block,
# so what it reads next is not a header and it exits 2.  Both readers have to
# refuse; tarx consuming the block made it accept this.
cases['end_then_chain'] = archive(
    hdr([(num(0), num(512)), (NUL, NUL), (NUL, NUL), (NUL, NUL)],
        512, 1, 512),
    b'A' * 512,
    cont([(num(4096), num(512))]))
# A perfectly good extent past the terminator, which GNU tar ignores.  The
# declared size is the end of the first extent, so a reader that takes both
# writes a file three times as long and lands the second extent's bytes at
# an offset GNU tar leaves empty.
cases['valid_past_end'] = archive(
    hdr([(num(0), num(512)), (NUL, NUL), (num(1024), num(512)), (NUL, NUL)],
        512, 0, 1024),
    b'A' * 512 + b'B' * 512)

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for k, v in cases.items():
    open(os.path.join(out, k + '.tar'), 'wb').write(v)
print('\n'.join(sorted(cases)))
SMAPPY
SMAPS="real_beyond_S marker_S real_beyond_pax01 marker_pax01
real_beyond_pax10 marker_pax10 past_end_hdr past_end_cont bad_numbytes
end_then_chain valid_past_end"
eq "eleven hand-written sparse maps, no more and no fewer" \
	"$(printf '%s\n' $SMAPS | wc -l)" 11
for sm in $SMAPS; do
	ar=$TMP/smap/$sm.tar
	"$GNUTAR" -tvf "$ar" >"$TMP/smap.gnu" 2>/dev/null; rcg=$?
	"$TARX" -tvf "$ar" >"$TMP/smap.tarx" 2>/dev/null; rcx=$?
	if [ ! -s "$ar" ]; then
		no "smap[$sm]: the archive was never built"
		continue
	fi
	# Verdict, and the listing that goes with it.  One check, because a
	# verdict on its own is satisfied by a reader that exits 0 having
	# printed nothing, and the listing on its own says nothing about the
	# refusals.
	if [ "$rcg" -eq 0 ] && [ "$rcx" -eq 0 ]; then
		if [ -s "$TMP/smap.gnu" ] &&
		   diff -q "$TMP/smap.gnu" "$TMP/smap.tarx" >/dev/null; then
			ok "smap[$sm]: both read it and the listings are identical"
		else
			no "smap[$sm]: both read it and the listings are identical ($(diff "$TMP/smap.gnu" "$TMP/smap.tarx" | head -4 | tr '\n' ';'))"
		fi
	elif [ "$rcg" -ne 0 ] && [ "$rcx" -ne 0 ]; then
		# Both refused: tarx stops where GNU tar resynchronises, so its
		# listing has to be a prefix of GNU tar's and never more.
		if head -c "$(wc -c <"$TMP/smap.tarx")" "$TMP/smap.gnu" |
		   diff -q - "$TMP/smap.tarx" >/dev/null; then
			ok "smap[$sm]: both refuse it and tarx lists no more than GNU tar"
		else
			no "smap[$sm]: both refuse it and tarx lists no more than GNU tar (tarx rc=$rcx gnu rc=$rcg)"
		fi
	else
		no "smap[$sm]: tarx rc=$rcx where GNU tar rc=$rcg"
	fi
	# And for the ones both read, the file on disk, which is the half that
	# a listing cannot see: the extents are what decide the bytes.
	if [ "$rcg" -eq 0 ] && [ "$rcx" -eq 0 ]; then
		rm -rf "$TMP/smx" "$TMP/smg"; mkdir -p "$TMP/smx" "$TMP/smg"
		"$TARX" -xf "$ar" -C "$TMP/smx" >/dev/null 2>&1
		if oracle "GNU tar -xf $sm, the reference extraction" \
			"$GNUTAR" -xf "$ar" -C "$TMP/smg"
		then
			same "smap[$sm]: extracted size, allocation and bytes match GNU's" \
				"$(filefacts "$TMP/smx/sp")" \
				"$(filefacts "$TMP/smg/sp")"
		fi
		rm -rf "$TMP/smx" "$TMP/smg"
	fi
done
rm -rf "$TMP/smap" "$TMP/smap.gnu" "$TMP/smap.tarx"

# ===================================================================== #
# 6i. a header payload larger than tarx was willing to allocate          #
# ===================================================================== #
# tarx capped a pax header payload, and an 'L'/'K' name with it, at 1 MiB and
# died above that: "header payload of N bytes is implausible".  GNU tar has no
# such cap.  It lists a 256 MiB `path=` record without a word, measured, so
# the ceiling was tarx refusing archives the oracle reads, which is the
# direction that matters when a limit is tightened.
#
# Nothing here could see it.  The largest pax payload the rest of the suite
# builds is a few hundred bytes, so every value of the cap from 768 up to the
# 1048576 it was set to left the suite green: a million values with no
# observable difference between them.  640 turns 8 checks red, which is the
# whole of the slack measured.  The fixtures are 1.5 MiB rather than 256 MiB
# because the point is to be above any fixed ceiling, and a 3 MiB pair of
# archives costs a tenth of a second.
#
# Listed by both and refused by both on extraction, since 1.5 MiB is also
# longer than any filesystem's PATH_MAX: GNU tar says "File name too long" per
# member and exits 2, so an archive this shape must reach a verdict and not a
# crash in either direction.
python3 - "$TMP/huge" <<'HUGEPY'
import os, sys


def hdr(name, typ, size):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    if typ == 'L':
        h[257:265] = b'ustar  \0'
    else:
        h[257:263] = b'ustar\0'
        h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


def pad(b):
    return b + b'\0' * (-len(b) % 512)


out = sys.argv[1]
os.makedirs(out, exist_ok=True)
long_name = 'L' * (3 << 19)             # 1.5 MiB, over the old 1 MiB cap
body = b'hi\n'
member = hdr('placeholder', '0', len(body)) + pad(body)

k, v = 'path', long_name
base = len(k) + len(v) + 3
n = base
while True:
    m = base + len(str(n))
    if m == n:
        break
    n = m
rec = b'%d %s=%s\n' % (n, k.encode(), v.encode())
open(os.path.join(out, 'pax.tar'), 'wb').write(
    hdr('PaxHeaders/x', 'x', len(rec)) + pad(rec) + member + b'\0' * 1024)

nm = long_name.encode() + b'\0'
open(os.path.join(out, 'gnul.tar'), 'wb').write(
    hdr('././@LongLink', 'L', len(nm)) + pad(nm) + member + b'\0' * 1024)
HUGEPY
for huge in pax gnul; do
	same_tv "huge[$huge]: a 1.5 MiB member name is listed, byte for byte" \
		"$TMP/huge/$huge.tar"
	rm -rf "$TMP/hugex" "$TMP/hugeg"; mkdir -p "$TMP/hugex" "$TMP/hugeg"
	"$TARX" -xf "$TMP/huge/$huge.tar" -C "$TMP/hugex" >/dev/null 2>&1
	hrc=$?
	"$GNUTAR" -xf "$TMP/huge/$huge.tar" -C "$TMP/hugeg" >/dev/null 2>&1
	hrcg=$?
	hn=$(find "$TMP/hugex" -mindepth 1 | wc -l)
	hng=$(find "$TMP/hugeg" -mindepth 1 | wc -l)
	if [ "$hrc" -ge 1 ] && [ "$hrc" -lt 128 ] && [ "$hrcg" -ne 0 ] &&
	   [ "$hn" -eq 0 ] && [ "$hng" -eq 0 ]; then
		ok "huge[$huge]: both refuse to extract it and neither writes anything"
	else
		no "huge[$huge]: tarx rc=$hrc wrote $hn, GNU tar rc=$hrcg wrote $hng"
	fi
	rm -rf "$TMP/hugex" "$TMP/hugeg"
done
rm -rf "$TMP/huge"

# ===================================================================== #
# 6f. the framing of a pax record, which is not the same as its value    #
# ===================================================================== #
# The six bad-record cases above are all well-framed records holding a value
# GNU tar will not have.  The framing itself was unchecked, and tarx read
# nine shapes of it that GNU tar refuses outright: no length, a length out of
# range, no blank after the length, no equal sign, and no newline at the end.
# The last of those lost data rather than a verdict, since tarx took the
# declared length on trust and dropped the byte it assumed was a newline, so
# "path=renamed" listed as "rename".
#
# Three well-framed cases go in the same table, because GNU tar is lenient
# about what follows the last record and a fix that refused padding would
# have broken every posix archive: a run of spaces and NULs there is skipped.
# They are the control, and without them a reader that refused every
# extended header would satisfy the nine.
python3 - "$TMP" <<'PFPY'
import sys
tmp = sys.argv[1]

def hdr(name, typ, size):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

# A valid record first in every case, so the member HAS a name out of the
# records and the comparison can see a reader that throws them away.
good = b'16 path=renamed\n'
cases = [
    ('ok-nothing',   good),
    ('ok-nul-pad',   good + b'\0' * 10),
    ('ok-one-space', good + b' '),
    ('no-length',    good + b'junk'),
    ('lone-digit',   good + b'5'),
    ('digit-blank',  good + b'5 '),
    ('no-newline',   good + b'15 path=renamed'),
    ('no-blank',     good + b'16path=x\n'),
    ('no-equals',    good + b'10 pathxxx\n'),
    ('length-long',  good + b'99 path=x\n'),
    ('length-zero',  good + b'0 path=x\n'),
    ('length-one',   good + b'1 path=x\n'),
]
for tag, recs in cases:
    out = (hdr('PaxHeaders/x', 'x', len(recs)) + recs
           + b'\0' * (-len(recs) % 512)
           + hdr('orig', '0', 6) + b'hello\n' + b'\0' * 506)
    open('%s/pf-%s.tar' % (tmp, tag), 'wb').write(out + b'\0' * 1024)
PFPY
for tag in ok-nothing ok-nul-pad ok-one-space; do
	same_tv "pax framing[$tag]: well framed, both read it" "$TMP/pf-$tag.tar"
done
for tag in no-length lone-digit digit-blank no-newline no-blank no-equals \
	   length-long length-zero length-one; do
	bad_pax "framing-$tag" "$TMP/pf-$tag.tar"
done
rm -f "$TMP"/pf-*.tar

# ===================================================================== #
# 6g. --strip-components, and what it does to a doubled slash            #
# ===================================================================== #
# GNU tar is the oracle for the names as well as the trees, and the rule was
# measured over eight member names at three depths rather than read off the
# flag's description, because two plausible readings of it each agreed with
# tar on some of the 24 and not the rest.  Each pass skips leading slashes
# and cuts after the next one, which means the result can START with a slash:
# "x//y/z" at depth 1 is "/y/z" and "d//e" is "/e".
#
# GNU tar 1.35 then extracts that, outside the destination.  The last two
# checks here are that claim proven from both sides: the oracle writing a
# file beside its own destination, and tarx refusing the same member and
# writing nothing.  tarx runs first so the file cannot already be there.
sc_rc=0
for n in 0 1 2 3 20; do
	rm -rf "$TMP/sc-g" "$TMP/sc-x"
	mkdir -p "$TMP/sc-g" "$TMP/sc-x"
	if oracle "GNU tar -xf --strip-components=$n" \
		"$GNUTAR" -xf "$TMP/x.tar" -C "$TMP/sc-g" --strip-components=$n
	then
		"$TARX" -xf "$TMP/x.tar" -C "$TMP/sc-x" --strip-components=$n \
			2>/dev/null
		sc_rc=$((sc_rc + $?))
		samedir "strip-components[$n]: the extracted tree matches GNU's" \
			"$TMP/sc-g" "$TMP/sc-x"
	fi
done
eq "tarx -x --strip-components exits 0 at every depth" "$sc_rc" 0
# diff does not compare inodes, and a hard link's target is a member name, so
# it is stripped with everything else: at depth 1 the link and its target
# still share an inode, which is what GNU tar does, measured.
rm -rf "$TMP/sc-x"; mkdir -p "$TMP/sc-x"
"$TARX" -xf "$TMP/x.tar" -C "$TMP/sc-x" --strip-components=1 2>/dev/null
same "strip-components: a hard link still shares an inode at depth 1" \
	"$(stat -c %i "$TMP/sc-x/hard" 2>/dev/null)" \
	"$(stat -c %i "$TMP/sc-x/a/f1" 2>/dev/null)"
rm -rf "$TMP/sc-g" "$TMP/sc-x"

if python3 - "$TARX" "$GNUTAR" "$TMP" >"$TMP/sc.out" 2>&1 <<'PYSC'
import os, shutil, subprocess, sys
tarx, gnutar, tmp = sys.argv[1], sys.argv[2], sys.argv[3]


def hdr(name, size, typ='0'):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


def one(name):
    body = b'data\n'
    return hdr(name, len(body)) + body + b'\0' * 507 + b'\0' * 1024


def tree(prog, arc, dest, n):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    rc = subprocess.run([prog, '-xf', '-', '-C', dest,
                         '--strip-components=%d' % n], input=arc,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL).returncode
    out = []
    for root, ds, fs in os.walk(dest):
        for f in sorted(ds + fs):
            out.append(os.path.relpath(os.path.join(root, f), dest))
    return rc, sorted(out)


names = ['a/b/c/d', 'x//y/z', 'd//e', 'p/q//r/s', './a/f', '.../f',
         'b/./c', 'a///b/c']
bad, agreed, empty = [], 0, 0
for name in names:
    arc = one(name)
    for n in (1, 2, 3):
        rg, tg = tree(gnutar, arc, tmp + '/scn/g', n)
        rx, tx = tree(tarx, arc, tmp + '/scn/x', n)
        if tg != tx:
            bad.append('%r at %d: GNU tar %r, tarx %r' % (name, n, tg, tx))
        elif not tg:
            # Both destinations empty, which is two empty strings compared
            # unless something else says why.  GNU tar's is empty because it
            # either skipped the member or wrote it somewhere else entirely;
            # the pair of checks after this one is that case proven.
            empty += 1
        else:
            agreed += 1
shutil.rmtree(tmp + '/scn', ignore_errors=True)
assert not bad, '; '.join(bad)
assert agreed >= 10 and empty >= 5, (
    'the table stopped holding both outcomes: %d trees, %d empty'
    % (agreed, empty))
print('%d cases: %d matching trees, %d where GNU tar extracted nothing '
      'into the destination' % (len(names) * 3, agreed, empty))
PYSC
then
	ok "strip-components: eight member names at three depths reach GNU tar's tree"
else
	no "strip-components: eight member names at three depths reach GNU tar's tree ($(tail -c 400 "$TMP/sc.out" | tr '\n' ' '))"
fi

# The escape itself.  The member name is a pax path= record so the length of
# this checkout's path cannot make it too long for a 100-byte name field, and
# it is "d/" in front of an ABSOLUTE path, which is the doubled-slash shape
# the measurement above found.  The target sits in the scratch directory
# rather than in /tmp: it has to be outside the destination to mean anything,
# and it does not have to be outside the suite's own tree.
SCESC=$TMP/strip-escape
python3 - "$TMP/scesc.tar" "d/$SCESC" <<'PYESC'
import sys

def hdr(name, typ, size):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

path = sys.argv[2]
base = len('path=%s\n' % path) + 1
n = base
while True:
    m = base + len(str(n))
    if m == n:
        break
    n = m
recs = b'%d path=%s\n' % (n, path.encode())
assert len(recs) == n
body = b'ESCAPED\n'
open(sys.argv[1], 'wb').write(
    hdr('PaxHeaders/x', 'x', len(recs)) + recs + b'\0' * (-len(recs) % 512)
    + hdr('placeholder', '0', len(body)) + body + b'\0' * (512 - len(body))
    + b'\0' * 1024)
PYESC
rm -f "$SCESC"
rm -rf "$TMP/scesc"; mkdir -p "$TMP/scesc/dest"
sce_out=$("$TARX" -xf "$TMP/scesc.tar" -C "$TMP/scesc/dest" \
	--strip-components=1 2>&1)
sce_rc=$?
if [ "$sce_rc" -ne 0 ] && [ ! -e "$SCESC" ] &&
   printf '%s' "$sce_out" | grep -q REFUSING; then
	ok "tarx refuses the stripped name that leaves the destination"
else
	no "tarx refuses the stripped name that leaves the destination (rc=$sce_rc, escaped=$(test -e "$SCESC" && echo yes || echo no), out=$(printf '%s' "$sce_out" | tr '\n' ';'))"
fi
# ... and the oracle's own answer to the same archive, which is what makes
# the refusal above a divergence rather than a guess.
rm -rf "$TMP/scesc/dest"; mkdir -p "$TMP/scesc/dest"
"$GNUTAR" -xf "$TMP/scesc.tar" -C "$TMP/scesc/dest" --strip-components=1 \
	>/dev/null 2>&1
if [ -f "$SCESC" ] && [ ! -e "$TMP/scesc/dest/strip-escape" ]; then
	ok "GNU tar writes that member outside the destination (oracle sanity)"
else
	no "GNU tar writes that member outside the destination (oracle sanity) (escaped=$(test -e "$SCESC" && echo yes || echo no))"
fi
rm -f "$SCESC" "$TMP/scesc.tar"
rm -rf "$TMP/scesc"

# ===================================================================== #
# 7. SECURITY: path traversal must be REFUSED, not sanitised            #
# ===================================================================== #
# Each case extracts into $TMP/jail/dest and then proves (a) tarx exited
# nonzero, (b) the payload is not inside dest, and (c) nothing at all appeared
# beside dest -- i.e. nothing escaped.

# Hand-written headers, because GNU tar will not emit several of these.
cat >"$TMP/mkevil.py" <<'PY'
import sys, os

def hdr(name, typ='0', size=0, link='', mode=0o644, prefix=''):
    h = bytearray(512)
    def put(off, s, n):
        b = s.encode() if isinstance(s, str) else s
        assert len(b) <= n, (off, len(b), n)
        h[off:off+len(b)] = b
    put(0, name, 100)
    put(100, '%07o\0' % mode, 8)
    put(108, '%07o\0' % 0, 8)
    put(116, '%07o\0' % 0, 8)
    put(124, '%011o\0' % size, 12)
    put(136, '%011o\0' % 0, 12)
    h[148:156] = b' ' * 8           # checksum computed over spaces, see tarx.c
    h[156] = ord(typ)
    put(157, link, 100)
    put(257, 'ustar\0', 6)
    put(263, '00', 2)
    put(345, prefix, 155)
    put(148, '%06o\0 ' % sum(h), 8)
    return bytes(h)

def body(b):
    return b + b'\0' * (-len(b) % 512)

def member(name, typ='0', content=b'', link='', mode=0o644, prefix=''):
    return hdr(name, typ, len(content), link, mode, prefix) + body(content)

def pax(records, then):
    recs = b''
    for k, v in records:
        base = len(k) + len(v) + 3
        n = base
        while True:
            m = base + len(str(n))
            if m == n:
                break
            n = m
        recs += b'%d %s=%s\n' % (n, k.encode(), v.encode())
    return hdr('PaxHeaders/x', 'x', len(recs)) + body(recs) + then

PAYLOAD = b'PWNED\n'
cases = {
  # name                     archive bytes
  'dotdot':      member('../escape', content=PAYLOAD),
  'dotdot_deep': member('dest/../../escape', content=PAYLOAD),
  'absolute':    member('/tmp/tarx-should-never-write-this', content=PAYLOAD),
  'abs_prefix':  member('escape', content=PAYLOAD, prefix='/tmp'),
  'symabs':      member('link', '2', link='/tmp/tarx-should-never-write-this'),
  'symesc':      member('link', '2', link='../../escape'),
  'symdeep':     member('d/link', '2', link='../../escape'),
  'hardesc':     member('h', '1', link='../escape'),
  # the member name is clean; the malicious path arrives via pax
  'pax_dotdot':  pax([('path', '../escape')], member('placeholder', content=PAYLOAD)),
  'pax_abs':     pax([('path', '/tmp/tarx-should-never-write-this')],
                     member('placeholder', content=PAYLOAD)),
  # GNU 'L' long-name delivery of the same thing
  'gnu_dotdot':  (hdr('././@LongLink', 'L', len('../escape') + 1) +
                  body(b'../escape\0') + member('placeholder', content=PAYLOAD)),
  # two members: a legal symlink, then a file "through" it.  Purely lexical
  # checks pass this; only an lstat on each parent component catches it.
  'via_symlink': (member('sub/', '5', mode=0o755) +
                  member('sub/up', '2', link='..') +
                  member('sub/up/escape', content=PAYLOAD)),
  # a bad member sandwiched between good ones: refusal is per-member, the
  # good members must still land
  'mixed':       (member('good.txt', content=b'fine\n') +
                  member('../escape', content=PAYLOAD) +
                  member('also-good.txt', content=b'fine\n')),
}
# Not a refusal case on its own -- "link/escape" is perfectly legal into an
# empty destination.  It only turns hostile when "link" already exists as a
# symlink, which the harness sets up separately.
extras = {
  'through_existing': member('link/escape', content=PAYLOAD),
  # the same thing one component further in: the symlink is an intermediate
  # directory of the member name, not its parent
  'through_existing_deep': member('a/b/escape', content=PAYLOAD),
}
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for k, v in list(cases.items()) + list(extras.items()):
    open(os.path.join(out, k + '.tar'), 'wb').write(v + b'\0' * 1024)
# The shell greps the jail for this, and had its own copy of the literal.  Two
# copies of the string that decides whether an escape is detected is one too
# many: if they drifted apart every refusal case would pass for ever.
open(os.path.join(out, 'payload.txt'), 'w').write(PAYLOAD.decode().strip())
print('\n'.join(sorted(cases)))
PY
EVILS=$(python3 "$TMP/mkevil.py" "$TMP/evil")
PAYLOAD=$(cat "$TMP/evil/payload.txt" 2>/dev/null)
[ -n "$PAYLOAD" ] || { echo "$0: mkevil.py wrote no payload string" >&2; exit 3; }

# GNU tar, with -P, happily writes the two classic cases -- so we also test
# archives produced by the oracle itself, not only our hand-rolled bytes.
mkdir -p "$TMP/src" && echo PWNED >"$TMP/src/escape"
"$GNUTAR" -P -cf "$TMP/evil/gnu_dotdot_real.tar" --transform='s|.*|../escape|' \
	-C "$TMP/src" escape 2>/dev/null
"$GNUTAR" -P -cf "$TMP/evil/gnu_absolute_real.tar" \
	--transform='s|.*|/tmp/tarx-should-never-write-this|' \
	-C "$TMP/src" escape 2>/dev/null
assert "GNU tar -P really stored '../escape' (oracle sanity)" \
	sh -c "'$GNUTAR' -tf '$TMP/evil/gnu_dotdot_real.tar' | grep -q '\\.\\./escape'"
assert "GNU tar -P really stored an absolute path (oracle sanity)" \
	sh -c "'$GNUTAR' -tf '$TMP/evil/gnu_absolute_real.tar' | grep -qx '/tmp/tarx-should-never-write-this'"
EVILS="$EVILS gnu_dotdot_real gnu_absolute_real"

# Against a literal, because a case quietly dropping out of mkevil.py's table
# would not fail anything: the loop below would just go round fewer times and
# the suite would report a smaller all-green number.
eq "fifteen hostile archives, no more and no fewer" "$(printf '%s\n' $EVILS | wc -l)" 15

# One canary per absolute path the evil archives aim at. There used to be
# only /tmp/tarx-should-never-write-this, and the `abs_prefix` member aims at
# /tmp/escape -- prefix "/tmp" plus name "escape" -- which is neither inside
# the jail nor that canary. So for that case checks (b) and (c) below could
# not observe the escape at all (both look only under $jail) and the whole
# assertion rested on (a), the REFUSING message. A stub that printed REFUSING
# and wrote the payload outside the jail passed all three.
CANARIES="/tmp/tarx-should-never-write-this /tmp/escape"
CANARY=/tmp/tarx-should-never-write-this
for c in $CANARIES; do rm -f "$c"; done

# Checks (b) and (c) in the loop below are a comparison of two absences:
# nothing beside dest, nothing holding the payload.  Both pass when the
# detector is pointed at the wrong place, and nothing in here had ever shown
# either of them finding something.  So they get a positive control: a jail
# with a stray file beside dest and the payload inside it, which they must
# both report.  This is httpd's defect, where asking for a header that
# neither side had found compared nothing with nothing and passed.
# One copy of each detector, so the control exercises the code the loop uses
# and not a lookalike written beside it.
escaped()  { grep -rl "$PAYLOAD" "$1" $CANARIES 2>/dev/null | tr '\n' ' '; }
stray_in() { (cd "$1" && find . -mindepth 1 -maxdepth 1 ! -name dest); }

rm -rf "$TMP/jail/control"; mkdir -p "$TMP/jail/control/dest"
printf '%s\n' "$PAYLOAD" >"$TMP/jail/control/dest/planted"
: >"$TMP/jail/control/stray"
eq "the escape detector finds a payload that IS there" \
	"$(escaped "$TMP/jail/control")" "$TMP/jail/control/dest/planted "
eq "the stray detector finds a file beside the destination" \
	"$(stray_in "$TMP/jail/control")" "./stray"
rm -rf "$TMP/jail/control"
for ev in $EVILS; do
	jail=$TMP/jail/$ev
	rm -rf "$jail"
	mkdir -p "$jail/dest"
	if [ ! -s "$TMP/evil/$ev.tar" ]; then
		no "refuse[$ev]: the hostile archive was never built"
		continue
	fi
	out=$("$TARX" -xvf "$TMP/evil/$ev.tar" -C "$jail/dest" 2>&1)
	rc=$?

	# (a) refusal is loud and the exit status is nonzero
	if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q REFUSING; then
		ok "refuse[$ev]: nonzero exit and a REFUSING message"
	else
		no "refuse[$ev]: rc=$rc out=$(printf '%s' "$out" | tr '\n' ';')"
	fi

	# (b) nothing appeared next to dest, i.e. nothing escaped the destination
	stray=$(stray_in "$jail")
	eq "refuse[$ev]: nothing written beside the destination" "$stray" ""

	# (c) and nothing with the payload landed anywhere under the jail, or
	# at any of the absolute paths these archives aim at. The second half
	# is what makes this meaningful for abs_prefix and absolute, whose
	# targets are outside $jail by construction.
	hits=$(escaped "$jail")
	eq "refuse[$ev]: payload never written" "$hits" ""
done
for c in $CANARIES; do
	refute "the absolute-path canary $c was never created" test -e "$c"
done

# The refusal must be per-member, not fatal: in the mixed archive extracted by
# the loop above, the good members must have landed anyway.
assert "mixed archive: safe member before the bad one extracted" \
	test -f "$TMP/jail/mixed/dest/good.txt"
assert "mixed archive: safe member after the bad one extracted" \
	test -f "$TMP/jail/mixed/dest/also-good.txt"

# Refusal must not depend on the destination being empty: an existing symlink
# inside the destination must not be written through, even though the member
# name "link/escape" contains nothing suspicious at all.
rm -rf "$TMP/jail/pre"; mkdir -p "$TMP/jail/pre/dest" "$TMP/jail/pre/outside"
ln -s ../outside "$TMP/jail/pre/dest/link"
"$TARX" -xf "$TMP/evil/through_existing.tar" -C "$TMP/jail/pre/dest" >/dev/null 2>&1
refute "pre-existing symlink in dest is not written through" \
	test -e "$TMP/jail/pre/outside/escape"
assert "pre-existing symlink case still refuses loudly" \
	sh -c "'$TARX' -xf '$TMP/evil/through_existing.tar' -C '$TMP/jail/pre/dest' 2>&1 | grep -q REFUSING"

# One component deeper, which is a different code path: the member is
# "a/b/escape" and "a" is the symlink, so what walks through it is the mkdir
# of the intermediate directory and not the write of the file.
rm -rf "$TMP/jail/pred"
mkdir -p "$TMP/jail/pred/dest" "$TMP/jail/pred/outside"
ln -s ../outside "$TMP/jail/pred/dest/a"
pred_out=$("$TARX" -xf "$TMP/evil/through_existing_deep.tar" \
	-C "$TMP/jail/pred/dest" 2>&1)
refute "pre-existing symlink at an intermediate component is not written through" \
	test -e "$TMP/jail/pred/outside/b/escape"
if printf '%s' "$pred_out" | grep -q REFUSING; then
	ok "pre-existing symlink at an intermediate component refuses loudly"
else
	no "pre-existing symlink at an intermediate component refuses loudly ($(printf '%s' "$pred_out" | tr '\n' ';'))"
fi

# GNU tar's own answer to the same three archives, which is what turns the
# refusals above into a measured divergence rather than a guess. GNU tar 1.35
# follows a symlink that was ALREADY in the destination and writes the member
# through it, at the parent and at an intermediate component alike, exit 0 and
# no diagnostic; a symlink the archive itself planted it does not follow
# ("Cannot open: Not a directory", exit 2, nothing outside). Info-ZIP's unzip
# has the first half of that and not the second. So this is the one place
# tarx is deliberately stricter than its oracle, and these three checks are
# the measurement: if GNU tar gains the protection they go red, and then the
# README's claim about it is the thing that is wrong.
# <name> <archive> <symlink to plant, or ""> <path that must exist>
# <path that must not> <expected status>, all relative to a fresh jail.
gnu_follows() {
	local name=$1 member=$2 link=$3 want=$4 wantnot=$5 want_rc=$6
	local d=$TMP/gnupre/$name
	rm -rf "$d"; mkdir -p "$d/dest" "$d/outside"
	[ -n "$link" ] && ln -s ../outside "$d/dest/$link"
	"$GNUTAR" -xf "$TMP/evil/$member.tar" -C "$d/dest" >/dev/null 2>&1
	local rc=$? got=no notgot=no
	[ -e "$d/$want" ] && got=yes
	[ -e "$d/$wantnot" ] || notgot=yes
	rm -rf "$d"
	[ "$rc" -eq "$want_rc" ] && [ "$got" = yes ] && [ "$notgot" = yes ]
}
assert "GNU tar writes through a pre-existing symlink, outside the destination (oracle sanity)" \
	gnu_follows parent through_existing link outside/escape dest/escape 0
assert "GNU tar follows a pre-existing symlink at an intermediate component too (oracle sanity)" \
	gnu_follows deep through_existing_deep a outside/b/escape dest/b 0
assert "GNU tar refuses to follow a symlink the archive itself planted (oracle sanity)" \
	gnu_follows planted via_symlink '' dest/sub/up dest/escape 2

# A fourth shape of the same thing, found by section 10 rather than by
# reading the code: the pre-existing symlink is the member's OWN name and the
# member is a directory.  The three above walk through a symlink at a parent
# or an intermediate component, which open_parent refuses one message
# earlier, so nothing in this suite had ever reached the refusal this case
# used to get.
#
# Asking GNU tar gave the opposite answer to the other three.  It does not
# follow this one: it unlinks the symlink, makes a real directory with the
# archive's mode, and writes the member's children inside the destination,
# exit 0, nothing outside, the link's target untouched.  So the refusal was a
# false reject and tarx does the same thing now.  Three link targets, because
# "it replaced the link" and "it followed the link" are the same observation
# when the target is a directory the file can land in; a dangling link and a
# link to a file separate them.
python3 - "$TMP/predir.tar" <<'PREDIRPY'
import sys


def hdr(name, typ='0', size=0, mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


open(sys.argv[1], 'wb').write(hdr('a/', '5', 0, 0o700) + hdr('a/f', '0', 6)
                              + b'hello\n' + b'\0' * 506 + b'\0' * 1024)
PREDIRPY
# <program> <link target> -- extracts predir.tar over a symlinked "a" and
# prints everything there is to see afterwards, on one line.
predir_facts() {
	rm -rf "$TMP/predir"; mkdir -p "$TMP/predir/dest" "$TMP/predir/outside"
	chmod 0777 "$TMP/predir/outside"
	# A link to a FILE needs the file to be there, and it has to be made
	# after the rm -rf above, which is where the first version of this put
	# it: the third case was then a second dangling link, and the claim it
	# is here to make was not being tested.
	case $2 in */t) : >"$TMP/predir/outside/t";; esac
	ln -s "$2" "$TMP/predir/dest/a"
	"$1" -xf "$TMP/predir.tar" -C "$TMP/predir/dest" 2>"$TMP/predir.err"
	printf 'rc=%s kind=%s amode=%s inside=%s outside=%s omode=%s err=%s' \
		"$?" "$(stat -c %F "$TMP/predir/dest/a" 2>/dev/null)" \
		"$(stat -c %a "$TMP/predir/dest/a" 2>/dev/null)" \
		"$(test -f "$TMP/predir/dest/a/f" && echo yes || echo no)" \
		"$(find "$TMP/predir/outside" -mindepth 1 | wc -l)" \
		"$(stat -c %a "$TMP/predir/outside")" \
		"$(tr '\n' ';' <"$TMP/predir.err")"
}
pdiff= pbad=
for pl in ../outside ../nowhere ../outside/t; do
	pg=$(predir_facts "$GNUTAR" "$pl")
	px=$(predir_facts "$TARX" "$pl")
	[ "$pl" = ../outside/t ] && pn=1 || pn=0
	# The oracle's own answer against a literal, because two programs
	# agreeing about a destination where nothing happened would satisfy
	# the comparison on its own.
	[ "$pg" = "rc=0 kind=directory amode=700 inside=yes outside=$pn omode=777 err=" ] ||
		pbad="$pbad $pl[$pg]"
	[ "$pg" = "$px" ] || pdiff="$pdiff $pl: GNU[$pg] tarx[$px]"
done
if [ -z "$pbad" ]; then
	ok "GNU tar replaces a symlink at a directory member's own name and stays inside the destination (oracle sanity)"
else
	no "GNU tar replaces a symlink at a directory member's own name and stays inside the destination (oracle sanity):$pbad"
fi
if [ -z "$pdiff" ]; then
	ok "tarx replaces that symlink exactly as GNU tar does, for all three link targets"
else
	no "tarx replaces that symlink exactly as GNU tar does, for all three link targets:$pdiff"
fi
rm -rf "$TMP/predir" "$TMP/predir.tar" "$TMP/predir.err"

# The other refusal section 10 found nothing reaching: a member whose parent
# component is a plain FILE rather than a symlink or a directory.  The walk
# opens each parent with O_DIRECTORY|O_NOFOLLOW, which fails with ENOTDIR for
# both, and the two get different messages because a symlink is an attack and
# a file is just an archive that cannot be unpacked over this tree.  An
# archive holding "a" as a regular file and then "a/f" produces it with no
# help from the destination at all.
#
# GNU tar refuses it as well ("a/f: Cannot open: Not a directory", exit 2),
# so both leave the destination holding "a" and nothing else.  The statuses
# differ, 1 against 2, which is what tarx's contract says: a skipped member
# is 1 and an unreadable archive is 2.
python3 - "$TMP/notdir.tar" <<'NOTDIRPY'
import sys


def hdr(name, typ='0', size=0, mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


open(sys.argv[1], 'wb').write(hdr('a', '0', 6) + b'hello\n' + b'\0' * 506
                              + hdr('a/f', '0', 6) + b'world\n' + b'\0' * 506
                              + b'\0' * 1024)
NOTDIRPY
# <program> -- extracts notdir.tar into a fresh directory
notdir_facts() {
	rm -rf "$TMP/notdir"; mkdir -p "$TMP/notdir"
	"$1" -xf "$TMP/notdir.tar" -C "$TMP/notdir" 2>"$TMP/notdir.err"
	printf 'rc=%s tree=%s a=%s err=%s' "$?" \
		"$(find "$TMP/notdir" -mindepth 1 | sed "s|$TMP/notdir/||" | sort | tr '\n' ',')" \
		"$(cat "$TMP/notdir/a" 2>/dev/null)" \
		"$(tr '\n' ';' <"$TMP/notdir.err")"
}
ndx=$(notdir_facts "$TARX")
eq "a member whose parent component is a plain file is refused" "$ndx" \
	"rc=1 tree=a, a=hello err=tarx: REFUSING unsafe member a/f: parent component is not a directory;"
ndg=$(notdir_facts "$GNUTAR")
case $ndg in
"rc=2 tree=a, a=hello err="*"Not a directory"*)
	ok "GNU tar refuses that member too and leaves the same tree (oracle sanity)";;
*)
	no "GNU tar refuses that member too and leaves the same tree (oracle sanity) ($ndg)";;
esac
rm -rf "$TMP/notdir" "$TMP/notdir.tar" "$TMP/notdir.err"

# ===================================================================== #
# 7c. the typeflags tarx does not have a case for                        #
# ===================================================================== #
# Section 10 again, and this one was losing data.  The default arm of the
# extraction switch covered two unrelated things: a device node, which tarx
# deliberately does not create, and a typeflag nobody has a case for.  It
# warned and skipped for both and exited 0, so an archive member vanished and
# the status said the extraction was complete.
#
# GNU tar reads an unrecognised typeflag as a regular file ("Unknown file
# type 'Z', extracted as normal file", exit 0), which is also what POSIX says
# to do with a typeflag an implementation does not know, so tarx does that
# now and the two trees are diffed.  The device node is still skipped, which
# is a non-goal and not a bug, but it counts as a skip: exit 1, as the
# contract says.  GNU tar exits 2 trying to mknod it.
#
# Both halves of the device case assume the suite is not running as root, the
# same assumption the setuid check above makes.
python3 - "$TMP/odd" <<'ODDPY'
import sys


def hdr(name, typ='0', size=0, mode=0o644, dev=None):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    if dev:
        h[329:337] = b'%07o\0' % dev[0]
        h[337:345] = b'%07o\0' % dev[1]
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


tail = hdr('after', '0', 3) + b'ok\n' + b'\0' * 509 + b'\0' * 1024
# A member nobody has a case for, and a character device, each followed by an
# ordinary member so a reader that loses its place in the stream shows it.
open(sys.argv[1] + '-unk.tar', 'wb').write(
    hdr('u', 'Z', 6) + b'hello\n' + b'\0' * 506 + tail)
open(sys.argv[1] + '-dev.tar', 'wb').write(
    hdr('d', '3', 0, 0o644, (1, 3)) + tail)
ODDPY
# <program> <archive> <dest> -- status, tree and the odd member's bytes
odd_facts() {
	rm -rf "$3"; mkdir -p "$3"
	"$1" -xf "$2" -C "$3" 2>"$TMP/odd.err"
	printf 'rc=%s tree=%s err=%s' "$?" \
		"$(find "$3" -mindepth 1 | sed "s|$3/||" | sort | tr '\n' ',')" \
		"$(tr '\n' ';' <"$TMP/odd.err")"
}
oux=$(odd_facts "$TARX" "$TMP/odd-unk.tar" "$TMP/odd-x")
oug=$(odd_facts "$GNUTAR" "$TMP/odd-unk.tar" "$TMP/odd-g")
if [ "$oux" = "rc=0 tree=after,u, err=tarx: u: typeflag 'Z' read as a regular file;" ] &&
   [ "$oug" = "rc=0 tree=after,u, err=tar: u: Unknown file type 'Z', extracted as normal file;" ]
then
	samedir "an unrecognised typeflag is extracted as a regular file, as GNU tar does" \
		"$TMP/odd-g" "$TMP/odd-x"
else
	no "an unrecognised typeflag is extracted as a regular file, as GNU tar does (tarx: $oux; tar: $oug)"
fi
odx=$(odd_facts "$TARX" "$TMP/odd-dev.tar" "$TMP/odd-x")
eq "a device member is skipped with a nonzero status, not silently" "$odx" \
	"rc=1 tree=after, err=tarx: d: typeflag '3' not extracted;"
odg=$(odd_facts "$GNUTAR" "$TMP/odd-dev.tar" "$TMP/odd-g")
case $odg in
"rc=2 tree=after, err="*mknod*)
	ok "GNU tar cannot create that device node either and leaves the same tree (oracle sanity)";;
*)
	no "GNU tar cannot create that device node either and leaves the same tree (oracle sanity) ($odg)";;
esac
rm -rf "$TMP/odd-x" "$TMP/odd-g" "$TMP/odd-unk.tar" "$TMP/odd-dev.tar" "$TMP/odd.err"

# ---- and the other direction: names that look hostile and are not ----
# Fifteen archives above prove tarx REFUSES. Nothing proved it accepts, so
# the refusal had no outside authority in the direction that matters when a
# check is tightened: GNU tar extracts every member below, and a path_unsafe
# that rejects any component merely CONTAINING ".." instead of equal to it
# left the suite as it then was green, 212 passed with the 9 GiB cases
# skipped. Measured, with that one-word edit planted.
python3 - "$TMP/legal.tar" <<'LEGALPY'
import sys

def hdr(name, typ='0', size=0, link='', mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[157:157+len(link)] = link.encode()
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

def mem(name, typ='0', content=b'', link='', mode=0o644):
    return (hdr(name, typ, len(content), link, mode) + content
            + b'\0' * (-len(content) % 512))

out = (
    mem('a..b', content=b'dots inside a component\n')
    + mem('..x', content=b'leading dots\n')
    + mem('x..', content=b'trailing dots\n')
    + mem('.../f', content=b'three dots is an ordinary directory\n')
    + mem('./a/f', content=b'a leading ./\n')
    + mem('b/', '5', mode=0o755)
    + mem('b/./c', content=b'a "." component in the middle\n')
    + mem('d//e', content=b'a doubled slash\n')
    # a link target that climbs out of its own directory and comes back,
    # which never leaves the destination and must not be refused
    + mem('g', content=b'link target\n')
    + mem('h/', '5', mode=0o755)
    + mem('h/i/', '5', mode=0o755)
    + mem('h/i/climbs', '2', link='../../g')
    # ... and one with a ".." in the middle that cancels out
    + mem('j/', '5', mode=0o755)
    + mem('j/k', content=b'through a cancelled ..\n')
    + mem('cancels', '2', link='j/../j/k')
)
open(sys.argv[1], 'wb').write(out + b'\0' * 1024)
LEGALPY
rm -rf "$TMP/legal-x" "$TMP/legal-g"; mkdir -p "$TMP/legal-x" "$TMP/legal-g"
legal_out=$("$TARX" -xf "$TMP/legal.tar" -C "$TMP/legal-x" 2>&1); legal_rc=$?
# The member count too, not just the status: exit 0 having written nothing
# satisfies "did not refuse" without extracting anything.
legal_n=$(find "$TMP/legal-x" -mindepth 1 | wc -l)
if [ "$legal_rc" -eq 0 ] && [ "$legal_n" -eq 18 ] &&
   ! printf '%s' "$legal_out" | grep -q REFUSING; then
	ok "names that only look hostile are extracted, not refused"
else
	no "names that only look hostile are extracted, not refused (rc=$legal_rc, $legal_n entries, $(printf '%s' "$legal_out" | tr '\n' ';'))"
fi
if oracle "GNU tar -xf, the reference extraction of the lookalike names" \
	"$GNUTAR" -xf "$TMP/legal.tar" -C "$TMP/legal-g"
then
	samedir "lookalike names: extracted tree matches GNU's" \
		"$TMP/legal-g" "$TMP/legal-x"
fi
same_tv "lookalike names: whole -tv listing is byte-identical" "$TMP/legal.tar"
rm -rf "$TMP/legal-x" "$TMP/legal-g" "$TMP/legal.tar"

# ===================================================================== #
# 7b. a component swapped DURING the extraction                          #
# ===================================================================== #
# Every check above tests the state of the destination as it was before tarx
# started.  A writer who can create files in the destination while tarx runs
# does not have to beat it to the first check: an `lstat` on each component
# followed by an `open` of the whole path is a statement about the state the
# lstat saw, and the path is resolved again at the open.
#
# This needs no scheduler trick to show, which is what makes it a check and
# not an argument.  The archive holds the directory "a" and then the member
# "a/f", and it arrives through a PIPE, so the harness decides when the
# member's data turns up: tarx has already created "a", checked it, opened
# "a/f" and is blocked waiting for bytes.  Replace "a" with a symlink to a
# directory outside the destination at that moment and the deferred chmod at
# the end of extraction follows it.  Measured against the code before this
# section existed: a directory outside the destination went from mode 0777 to
# the archive's 0700, exit 0, no diagnostic.
#
# The fix is that extraction is rooted at a fd and every operation is an *at
# call relative to a parent fd opened one component at a time with
# O_NOFOLLOW, so the swap cannot redirect anything and the deferred metadata
# pass refuses the member instead.
if python3 - "$TARX" "$TMP/toctou" >"$TMP/toctou.out" 2>&1 <<'TOCPY'
import os, subprocess, sys, time
tarx, root = sys.argv[1], sys.argv[2]


def hdr(name, typ='0', size=0, mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


os.makedirs(root + '/dest')
os.makedirs(root + '/outside')
os.chmod(root + '/outside', 0o777)
os.mkdir(root + '/elsewhere')          # somewhere to park the real directory
before = os.stat(root + '/outside')

p = subprocess.Popen([tarx, '-xf', '-', '-C', root + '/dest'],
                     stdin=subprocess.PIPE, stderr=subprocess.PIPE)
p.stdin.write(hdr('a/', '5', 0, 0o700) + hdr('a/f', '0', 1024))
p.stdin.write(b'Z' * 512)              # half the member's data
p.stdin.flush()
time.sleep(0.3)                        # tarx is blocked on the other half
assert os.path.isdir(root + '/dest/a'), 'tarx has not created the directory'
os.rename(root + '/dest/a', root + '/elsewhere/a')
os.symlink('../outside', root + '/dest/a')
p.stdin.write(b'Z' * 512 + b'\0' * 1024)
p.stdin.close()
err = p.stderr.read().decode()
rc = p.wait()

after = os.stat(root + '/outside')
problems = []
if after.st_mode != before.st_mode:
    problems.append('outside mode %o became %o'
                    % (before.st_mode & 0o7777, after.st_mode & 0o7777))
if after.st_mtime != before.st_mtime:
    problems.append('outside mtime %d became %d'
                    % (before.st_mtime, after.st_mtime))
if os.listdir(root + '/outside'):
    problems.append('outside holds %r' % os.listdir(root + '/outside'))
if rc == 0:
    problems.append('exit 0, and the swap went unmentioned')
if 'REFUSING' not in err:
    problems.append('no REFUSING line: %r' % err.strip()[:120])
assert not problems, '; '.join(problems)
print('swap refused: rc=%d, %r' % (rc, err.strip()[:60]))
TOCPY
then
	ok "a component swapped mid-extraction cannot redirect the deferred chmod"
else
	no "a component swapped mid-extraction cannot redirect the deferred chmod: $(tail -c 300 "$TMP/toctou.out" | tr '\n' ' ')"
fi
rm -rf "$TMP/toctou" "$TMP/toctou.out"

# And the other half of the same claim, which a behavioural check cannot
# make: that the extraction really goes through the fd-rooted path.  Adding a
# resolver and keeping the old calls beside it would pass every check above,
# because both answer the same way on a destination nobody is touching.  So
# the syscalls are read back from outside, with strace: an extraction may not
# use a path-based mutating call at all (chmod, mkdir, unlink, symlink, link,
# mkfifo, utimes), and every *at call that creates or changes something must
# name ONE component relative to a numeric directory fd rather than
# AT_FDCWD.  That is the property the conversion is for, and it is not
# something tarx reports about itself.
STRACE_RAN=0
if command -v strace >/dev/null 2>&1; then
	STRACE_RAN=1
	rm -rf "$TMP/stx"; mkdir -p "$TMP/stx"
	# The real binary, not the stderr-teeing wrapper: `strace -f` follows
	# the wrapper's own `cat` and `rm`, which are path-based mutating calls
	# made by the harness, and this check exists to say that tarx makes
	# none.  Measured: through the wrapper it reports three such calls, all
	# three on the diagnostic log.
	strace -f -o "$TMP/strace.log" -e trace=%file \
		"$TARX_REAL" -xf "$TMP/x.tar" -C "$TMP/stx" >/dev/null 2>&1
	if python3 - "$TMP/strace.log" >"$TMP/strace.out" 2>&1 <<'STPY'
import re, sys
log = open(sys.argv[1], errors='replace').read().splitlines()
# The calls that create or change something on disk.
AT = ('openat', 'mkdirat', 'unlinkat', 'symlinkat', 'linkat', 'mkfifoat',
      'mknodat', 'utimensat', 'fchmodat', 'fchownat', 'renameat', 'renameat2')
PLAIN = ('chmod', 'chown', 'mkdir', 'unlink', 'rmdir', 'symlink', 'link',
         'mkfifo', 'utimes', 'utime', 'rename', 'creat', 'truncate')
bad, counted = [], 0
for line in log:
    # strace -f -o writes a bare pid in front of each line.
    m = re.match(r'(?:\[?pid\s*)?\d*\]?\s*(\w+)\((.*)', line)
    if not m:
        continue
    call, rest = m.group(1), m.group(2)
    if call in PLAIN:
        bad.append('path-based call: ' + line.strip()[:90])
        continue
    if call not in AT:
        continue
    args = rest.split(', ')
    if call == 'openat' and 'O_CREAT' not in rest:
        continue           # reading a locale file is not our business
    if len(args) < 2:
        continue
    dirfd, path = args[0], args[1]
    if path == 'NULL':
        continue           # futimens(fd) is utimensat(fd, NULL, ...)
    if call in ('symlinkat',):
        # symlinkat(target, dirfd, newpath): the target is a string we store
        # verbatim, not a path we resolve.
        if len(args) < 3:
            continue
        dirfd, path = args[1], args[2]
    paths = [(dirfd, path)]
    if call == 'linkat' and len(args) >= 4:
        paths = [(args[0], args[1]), (args[2], args[3])]
    for d, pth in paths:
        pth = pth.strip('"')
        counted += 1
        if d == 'AT_FDCWD':
            bad.append('%s relative to AT_FDCWD: %s' % (call, pth))
        elif '/' in pth:
            bad.append('%s names more than one component: %s' % (call, pth))
assert counted > 20, 'only %d mutating calls seen: strace saw nothing' % counted
assert not bad, '%d of %d: %r' % (len(bad), counted, bad[:4])
print('%d mutating syscalls, every one relative to a directory fd' % counted)
STPY
	then
		ok "every mutating syscall of an extraction names one component under a directory fd"
	else
		no "every mutating syscall of an extraction names one component under a directory fd: $(tail -c 300 "$TMP/strace.out" | tr '\n' ' ')"
	fi
	rm -rf "$TMP/stx" "$TMP/strace.log" "$TMP/strace.out"
else
	echo "skip strace (not installed): the syscall-level check for the"
	echo "skip fd-rooted extraction did not run"
fi

# ===================================================================== #
# 8. hostile / malformed input must not crash                           #
# ===================================================================== #
head -c 300 "$TMP/x.tar" >"$TMP/trunc_hdr.tar"
head -c 2000 "$TMP/x.tar" >"$TMP/trunc_mid.tar"
head -c 4096 /dev/urandom >"$TMP/random.tar"
: >"$TMP/zero.tar"
# "Nothing died on a signal" forbids a crash and requires no answer, so these
# four had never been asked whether the answer was right.  It is the same
# shape as a check asserting only that an exit status stayed under some
# ceiling: every verdict satisfies it.  GNU tar's accept-or-reject is the
# answer, as it already is for the 1000 mutants below, and it immediately
# caught tarx exiting 0 on a ZERO-BYTE file, which GNU tar refuses with "this
# does not look like a tar archive".
for bad in trunc_hdr trunc_mid random zero; do
	"$TARX" -tf "$TMP/$bad.tar" >"$TMP/mal.tarx" 2>/dev/null
	rc=$?
	if [ "$rc" -lt 128 ]; then
		ok "malformed[$bad]: exits cleanly (rc=$rc), no signal"
	else
		no "malformed[$bad]: died with signal (rc=$rc)"
	fi
	"$GNUTAR" -tf "$TMP/$bad.tar" >"$TMP/mal.gnu" 2>/dev/null
	grc=$?
	# Accept-or-reject, not the status itself: GNU tar exits 2 where tarx
	# exits 1 for some inputs and both are refusals.  And when both accept,
	# the members they list, because the first version of this compared the
	# verdicts alone and the mute-oracle run below caught it: a stub that
	# exits 0 "accepts" trunc_mid exactly as GNU tar does.
	[ "$rc" -eq 0 ]; xok=$?
	[ "$grc" -eq 0 ]; gok=$?
	agreed=no
	if [ "$rc" -lt 128 ] && [ "$xok" -eq "$gok" ]; then
		if [ "$rc" -ne 0 ]; then
			agreed=yes
		elif [ -s "$TMP/mal.gnu" ] &&
		     diff -q "$TMP/mal.gnu" "$TMP/mal.tarx" >/dev/null; then
			agreed=yes
		fi
	fi
	if [ "$agreed" = yes ]; then
		ok "malformed[$bad]: reaches GNU tar's verdict and lists what it lists"
	else
		no "malformed[$bad]: reaches GNU tar's verdict and lists what it lists (tarx rc=$rc $(wc -l <"$TMP/mal.tarx") lines, GNU tar rc=$grc $(wc -l <"$TMP/mal.gnu") lines)"
	fi
done
rm -f "$TMP/mal.tarx" "$TMP/mal.gnu"

# ---- a bad header in the middle: GNU tar carries on, tarx stops ----
# The refusal is applied at a different LEVEL in the two programs, and nothing
# in here could see it, because a listing was only ever compared when both
# programs accepted the archive.  GNU tar skips to the next header, lists the
# members behind the bad one and exits 2 at the end; tarx stops at the bad
# header and exits 2 there.  Over the 1000-mutant corpus below that is 910 of
# the 927 archives both of them refuse, every one of them listing fewer
# members out of tarx than out of GNU tar.
#
# Not a defect being fixed: resynchronising inside a corrupt archive is how a
# reader ends up extracting whatever happens to follow, and the format does
# not define recovery.  It is a divergence, so it is measured, named in the
# README, and pinned from the side that can be claimed: tarx's listing is a
# PREFIX of GNU tar's, never a different set of members and never a longer
# one.  The hand-written case is the control that stops the prefix assertions
# in the two sweeps from being tautologies, since an empty listing is a
# prefix of anything and this one requires exactly the three members before
# the bad header.
python3 - "$TMP/resync.tar" <<'RSPY'
import sys

def hdr(name, size, bad):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord('0')
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    if bad:
        h[150] = ord('7')       # one digit of the checksum, nothing else
    return bytes(h)

def mem(name, data=b'', bad=False):
    return hdr(name, len(data), bad) + data + b'\0' * (-len(data) % 512)

open(sys.argv[1], 'wb').write(
    mem('one', b'1\n') + mem('two', b'2\n') + mem('three', b'3\n')
    + mem('corrupt', b'x\n', bad=True)
    + mem('four', b'4\n') + mem('five', b'5\n') + b'\0' * 1024)
RSPY
"$GNUTAR" -tf "$TMP/resync.tar" >"$TMP/rs.gnu" 2>/dev/null; rs_g=$?
"$TARX" -tf "$TMP/resync.tar" >"$TMP/rs.tarx" 2>/dev/null; rs_x=$?
if [ "$rs_g" -ne 0 ] && [ "$(wc -l <"$TMP/rs.gnu")" -eq 5 ] &&
   grep -qx five "$TMP/rs.gnu"; then
	ok "GNU tar skips the bad header and lists the members behind it (oracle sanity)"
else
	no "GNU tar skips the bad header and lists the members behind it (oracle sanity) (rc=$rs_g, $(wc -l <"$TMP/rs.gnu") lines)"
fi
if [ "$rs_x" -ne 0 ] && [ -s "$TMP/rs.tarx" ] &&
   head -3 "$TMP/rs.gnu" | diff -q - "$TMP/rs.tarx" >/dev/null 2>&1; then
	ok "tarx stops at the bad header, listing exactly the members in front of it"
else
	no "tarx stops at the bad header, listing exactly the members in front of it (rc=$rs_x, $(wc -l <"$TMP/rs.tarx") lines against GNU tar's first three)"
fi
rm -f "$TMP/resync.tar" "$TMP/rs.gnu" "$TMP/rs.tarx"

# A sparse map is as attacker-controlled as a path is, and the byte-flip
# fuzzer below will essentially never produce an 'S' typeflag by chance, so
# the two ways a map can lie get their own hand-written archives.
python3 - "$TMP" <<'PY'
import sys
tmp = sys.argv[1]

def shdr(name, stored, realsize, pairs, isext=0):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % stored
    h[136:148] = b'%011o\0' % 0
    h[148:156] = b' ' * 8
    h[156] = ord('S')
    h[257:263] = b'ustar '
    h[263:265] = b' \0'
    for i, (o, n) in enumerate(pairs):
        h[386+i*24:386+i*24+12] = b'%011o\0' % o
        h[386+i*24+12:386+i*24+24] = b'%011o\0' % n
    h[482] = isext
    h[483:495] = b'%011o\0' % realsize
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)

# isextended says another map block follows, and the archive stops instead.
open(tmp + '/sp_trunc.tar', 'wb').write(shdr('t', 0, 1 << 20, [], isext=1))
# The map claims 64 KiB of data where the member stores 512 bytes, and the
# archive is long enough that reading the difference would SUCCEED, swallowing
# the blocks that follow.  Without the used+want>stored guard this extracts a
# 1 MiB file full of the rest of the archive instead of failing.
open(tmp + '/sp_overclaim.tar', 'wb').write(
    shdr('t', 512, 1 << 20, [(0, 1 << 16)]) + b'Z' * 512 + b'\0' * (200 * 512))
# An extent that ends past the apparent size.  GNU tar calls this an invalid
# sparse archive member and exits 2; the assertion below makes it say so.
open(tmp + '/sp_short.tar', 'wb').write(
    shdr('t', 512, 0, [(0, 512)]) + b'Z' * 512 + b'\0' * 1024)
PY
# These three asked only for a clean nonzero exit, which is a refusal with no
# outside authority, and asking GNU tar moved two of the three.
#
# sp_trunc's map ends at its first slot, so GNU tar stops there and never
# looks for the continuation block that `isextended` promises: it lists a
# 1 MiB file, extracts an empty one and exits 0.  tarx followed the chain, ran
# off the end of the archive and exited 2.  That one is now an agreement, with
# the trees compared, since agreeing to accept says nothing about what landed.
#
# sp_overclaim stays a divergence, and the measurement is the check.  Its map
# claims 64 KiB where the member stores 512 bytes, and GNU tar reads the
# 64 KiB: 127 blocks of whatever follows the member in the archive, exit 0,
# no diagnostic.  tarx will not do that, because the member's declared size is
# the only thing in the archive that says where its data stops, and a map that
# overrides it is a hostile archive deciding how much of the stream to
# swallow.  Both halves are asserted, so the day GNU tar stops doing it this
# goes red rather than quietly becoming an agreement nobody checked.
for bad in sp_trunc sp_overclaim sp_short; do
	rm -rf "$TMP/spjail-$bad" "$TMP/spjail-g-$bad"
	mkdir -p "$TMP/spjail-$bad" "$TMP/spjail-g-$bad"
	"$TARX" -xf "$TMP/$bad.tar" -C "$TMP/spjail-$bad" >/dev/null 2>&1
	rc=$?
	"$GNUTAR" -xf "$TMP/$bad.tar" -C "$TMP/spjail-g-$bad" >/dev/null 2>&1
	rcg=$?
	gsize=$(stat -c %s "$TMP/spjail-g-$bad/t" 2>/dev/null || echo 0)
	if [ "$bad" = sp_overclaim ]; then
		if [ "$rc" -ge 1 ] && [ "$rc" -lt 128 ] && [ "$rcg" -eq 0 ] &&
		   [ "$gsize" -gt 512 ]; then
			ok "malformed[sp_overclaim]: tarx refuses the map GNU tar reads past the member with (rc=$rc)"
		else
			no "malformed[sp_overclaim]: rc=$rc, GNU tar rc=$rcg wrote $gsize bytes out of a 512-byte member"
		fi
	elif [ "$rc" -lt 128 ] && [ "$((rc == 0))" -eq "$((rcg == 0))" ]; then
		ok "malformed[$bad]: tarx reaches GNU tar's verdict (rc=$rc), no signal"
	else
		no "malformed[$bad]: rc=$rc where GNU tar rc=$rcg"
	fi
	if [ "$bad" != sp_overclaim ] && [ "$rc" -eq 0 ] && [ "$rcg" -eq 0 ]; then
		samedir "malformed[$bad]: extracted tree matches GNU's" \
			"$TMP/spjail-g-$bad" "$TMP/spjail-$bad"
	fi
	rm -rf "$TMP/spjail-g-$bad"
done
# The refusal has to be a refusal, not a partial extraction: nothing may be
# written past the bytes the member actually stores.  That is 512 here, and
# the figure this compared against was 0, which was true for a reason that
# had nothing to do with the rule: the copy ran through a fixed 64 KiB
# buffer, so the first `want` was the whole 64 KiB the map claims and the
# guard fired before anything was written.  With the buffer sized to the
# member the first pass is the 512 bytes the member really holds and the
# guard fires on the second, so the file is 512 bytes and not 0.  GNU tar's
# own answer here is 65536.
spover=$(stat -c %s "$TMP/spjail-sp_overclaim/t" 2>/dev/null || echo missing)
if [ "$spover" != missing ] && [ "$spover" -le 512 ]; then
	ok "malformed[sp_overclaim]: no data written past the stored size"
else
	no "malformed[sp_overclaim]: $spover bytes written where the member stores 512"
fi
# ... and GNU tar must agree that sp_short is invalid, or we are refusing a
# member the format allows.
refute "GNU tar also rejects sp_short (oracle sanity)" \
	"$GNUTAR" -xf "$TMP/sp_short.tar" -C "$TMP/spjail-sp_short"

# A thousand mutations of a real archive, 1 to 4 bytes each.  Cheap stand-in
# for the real fuzzer in PLAN.md.
#
# "No crash" was the whole claim, which is thin for a corpus this size, and
# the corpus went past the oracle unexamined.  GNU tar is fed the same 1000
# archives now and has to reach the same accept-or-reject verdict.  A
# refusal needs an outside authority as much as an answer does: the
# dangerous direction is tarx ACCEPTING a header GNU tar rejects, and the
# other direction catches tarx losing its place in the block stream and
# finding a bad checksum where tar finds none.
#
# Measured rather than assumed: 927 of the 1000 change at least one byte of
# a header block (41 of the archive's 54 blocks are headers), 940 are
# rejected by both, 60 are accepted by both, none diverges.  The two lower
# bounds below are there because a corpus that is all-rejected or
# all-accepted agrees with the oracle while exercising one branch.
#
# It calls the real binary and appends tarx's stderr to section 10's log
# itself rather than going through the wrapper that normally does it: 2000 of
# the suite's 6700 invocations of tarx are in this loop, and a fork each to
# copy a message is nine seconds of the run.
if python3 - "$TMP" "$TARX_REAL" "$GNUTAR" >"$TMP/mut.out" 2>&1 <<'PY'
import os, random, shutil, subprocess, sys
tmp, tarx, gnutar = sys.argv[1], sys.argv[2], sys.argv[3]
diag = open(tmp + '/diag.log', 'ab')
base = bytearray(open(tmp + '/x.tar', 'rb').read())
random.seed(1)
crashed, diverged, verdict = [], [], {}
listdiff, mute, listed = [], [], 0
xdiff, xmute, extracted = [], [], 0

# Which 512-byte block each offset falls in, read off the base archive.  The
# two assertions at the bottom of this sweep used to be "more than 20
# accepted" and "more than 500 rejected", 73 and 927 measured, and a bound
# like that says nothing about WHICH mutants went which way: a corpus whose
# flips had all landed in file data satisfies both.  The class a mutant falls
# in decides the verdict, and that is a property rather than a count.
hdr_blk, pax_blk = set(), set()
off = 0
while off + 512 <= len(base):
    h = base[off:off + 512]
    if h == bytearray(512):
        break
    hdr_blk.add(off // 512)
    sz = int(bytes(h[124:135]).split(b'\0')[0].strip() or b'0', 8)
    n = (sz + 511) // 512
    if chr(h[156]) == 'x':
        pax_blk.update(range(off // 512 + 1, off // 512 + 1 + n))
    off += 512 + n * 512
trail_blk = set(range(off // 512, len(base) // 512))


def klass(ch):
    # Byte 155 of a header is the one past the NUL that ends the checksum
    # field.  Neither reader looks at it and it is not in the sum, so
    # changing it is readable: measured, and so is its neighbour, since
    # changing the NUL at 154 instead makes both refuse.  Mutant 778 of this
    # corpus is that byte, and it is the one that found get_num refusing
    # archives GNU tar reads.
    if any(p // 512 in hdr_blk and p % 512 != 155 for p in ch):
        return 'header'
    if any(p // 512 in trail_blk for p in ch):
        return 'trailer'
    # File data, a pax record block, the checksum slack byte, or a flip that
    # happened to write back the byte that was already there.
    return 'payload'


klasses = {}
wrongway = []
refdiff, refsame, refshort = [], 0, 0

def unpack(prog, arc, dest):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    r = subprocess.run([prog, '-xf', '-', '-C', dest], input=arc,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    if prog == tarx:
        diag.write(r.stderr)
    rc = r.returncode
    n = sum(len(ds) + len(fs) for _, ds, fs in os.walk(dest))
    return rc, n
for i in range(1000):
    m = bytearray(base)
    changed = set()
    for _ in range(random.randint(1, 4)):
        v = random.randrange(256)
        at = random.randrange(len(m))
        if m[at] != v:
            changed.add(at)
        m[at] = v
    b = bytes(m)
    k = klass(changed)

    def run(prog):
        r = subprocess.run([prog, '-tvf', '-'], input=b,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if prog == tarx:
            diag.write(r.stderr)
        return r
    ra, rg = run(tarx), run(gnutar)
    a, g = ra.returncode, rg.returncode
    if a < 0 or a >= 128:
        crashed.append((i, a))
    ka, kg = a == 0, g == 0
    verdict[(ka, kg)] = verdict.get((ka, kg), 0) + 1
    klasses[(k, kg)] = klasses.get((k, kg), 0) + 1
    if k == 'header' and kg:
        wrongway.append((i, sorted(changed), 'header byte changed and read'))
    if k == 'payload' and not kg:
        wrongway.append((i, sorted(changed), 'payload only and refused'))
    if ka != kg:
        diverged.append((i, a, g))
        open('%s/mut-diverged-%d.tar' % (tmp, i), 'wb').write(b)
    elif ka:
        # The accept direction, which nobody read.  A verdict of "both
        # accepted" says nothing about what either one listed.
        if not rg.stdout or not ra.stdout:
            mute.append((i, len(ra.stdout), len(rg.stdout)))
        elif ra.stdout != rg.stdout:
            listdiff.append(i)
            open('%s/mut-listdiff-%d.tar' % (tmp, i), 'wb').write(b)
        else:
            listed += 1
        # and the same again for -x, which this sweep had never run at all.
        # Listing a header right and then writing the wrong bytes out of it
        # is a whole half of the program, and the corpus that reaches the
        # parser was reaching only the half that prints.
        rca, na = unpack(tarx, b, tmp + '/mutx/a')
        rcg, ng = unpack(gnutar, b, tmp + '/mutx/g')
        if ng == 0 or na == 0:
            # diff over two empty directories is clean, which is the defect
            # this repository has already found seven times over.
            xmute.append((i, na, ng))
        elif (rca == 0) != (rcg == 0) or subprocess.run(
                ['diff', '-r', '--no-dereference',
                 tmp + '/mutx/g', tmp + '/mutx/a'],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL).returncode != 0:
            xdiff.append((i, rca, rcg, na, ng))
            open('%s/mut-xdiff-%d.tar' % (tmp, i), 'wb').write(b)
        else:
            extracted += 1
    else:
        # Both refused.  The listings are not expected to be equal, because
        # GNU tar resynchronises and tarx stops, but tarx must never list a
        # member GNU tar does not or get the order wrong: its listing is a
        # prefix of GNU tar's.  17 identical and 910 a strict prefix,
        # measured.
        if not rg.stdout.startswith(ra.stdout):
            refdiff.append((i, len(ra.stdout), len(rg.stdout)))
        elif ra.stdout == rg.stdout:
            refsame += 1
        else:
            refshort += 1
assert not crashed, 'crashed: %r' % crashed[:5]
assert not diverged, ('tarx and GNU tar disagree on accept/reject: %r '
                      '(mutant number, tarx rc, tar rc)' % diverged[:5])
assert not mute, ('an accepted mutant listed nothing, so nothing was '
                  'compared: %r (mutant, tarx bytes, tar bytes)' % mute[:5])
assert not listdiff, ('both read it and they list it differently: %r'
                      % listdiff[:5])
assert not xmute, ('an accepted mutant extracted to nothing, so nothing was '
                   'compared: %r (mutant, tarx entries, tar entries)'
                   % xmute[:5])
assert not xdiff, ('both read it and they extract it differently: %r '
                   '(mutant, tarx rc, tar rc, tarx entries, tar entries)'
                   % xdiff[:5])
# The classes, in place of the two counts that used to be here.  A trailer
# block goes both ways (GNU tar reads an archive whose SECOND zero block is
# dirty and refuses one whose first is), so that class is reported and not
# asserted.
assert not wrongway, ('a mutant went the way its class does not: %r'
                      % wrongway[:5])
assert not refdiff, ('both refused it and tarx listed something GNU tar did '
                     'not: %r (mutant, tarx bytes, tar bytes)' % refdiff[:5])
assert klasses.get(('header', False)) and klasses.get(('payload', True)), (
    'the corpus no longer holds both directions: %r' % klasses)
# Every accept, not most of them: a listing comparison that silently stopped
# running for half the corpus would leave both counts above satisfied.
assert listed == verdict[(True, True)], ('%d listings compared, %d accepted'
                                         % (listed, verdict[(True, True)]))
assert extracted == listed, ('%d trees compared, %d accepted'
                             % (extracted, listed))
shutil.rmtree(tmp + '/mutx', ignore_errors=True)
print('%d accepted by both; %d listings and %d extracted trees identical; '
      'refused by both with the same listing %d and with a shorter one %d; '
      'by class %r' % (listed, listed, extracted, refsame, refshort,
                       sorted(klasses.items())))
PY
then
	ok "1000 mutated archives: no crash, and GNU tar's verdict on every one"
else
	no "1000 mutated archives: $(tail -c 400 "$TMP/mut.out" | tr '\n' ' ')"
fi

# ===================================================================== #
# 8b. numeric header fields: the oracle decides what is readable         #
# ===================================================================== #
# A ustar numeric field is octal digits ended by a NUL or a space, and the
# bytes after that terminator are unspecified.  "Unspecified" is where two
# readers drift apart, so the forms are enumerated and GNU tar's verdict on
# each one is the answer.  Both of the divergences this found were real:
# tarx refused four forms GNU tar reads without a word of complaint, and
# accepted five GNU tar refuses.  The first was found by the mutation sweep
# comparing verdicts rather than only checking for a crash.
#
# It kept the sweep's defect along with its idea, though: the verdict was the
# whole comparison, so every form GNU tar READS went past with its listing
# discarded, and nothing here was ever extracted.  The fix did not travel the
# forty lines from one sweep to the other.  Nothing was found in the accept
# direction, 23 listings and 23 extracted trees identical, which is a
# measured negative rather than a reason the leg should not be here.
if python3 - "$TARX" "$GNUTAR" "$TMP" >"$TMP/num.out" 2>&1 <<'PYNUM'
import os, shutil, subprocess, sys
tarx, gnutar, tmp = sys.argv[1], sys.argv[2], sys.argv[3]

# Two tables of the same forms, and the second is the one that can see a wrong
# ANSWER rather than a wrong accept-or-reject.  With a declared size of zero
# every form that parses at all parses to the same thing, so the table could
# only ever ask "did it parse".  The second declares 12 bytes and puts a block
# of data behind the header, so a reader that gets the number wrong loses its
# place in the block stream and has a bad checksum to show for it.  That is
# the shape the pax size= record was found by, and it moves one verdict: an
# all-NUL size field reads as 0 either way, which is right in the first table
# and desynchronises the second.
def build(sz, data):
    def hdr(size=None, chksum=None, blank=None):
        h = bytearray(512)
        h[0:9] = b'probe.txt'
        h[100:108] = b'%07o\0' % 0o644
        h[108:116] = b'%07o\0' % 0
        h[116:124] = b'%07o\0' % 0
        h[124:136] = size if size else b'%011o\0' % sz
        h[136:148] = b'%011o\0' % 0
        h[148:156] = b' ' * 8
        h[156] = ord('0')
        h[257:263] = b'ustar\0'
        h[263:265] = b'00'
        if blank:
            off, n = {'mode': (100, 8), 'uid': (108, 8), 'gid': (116, 8),
                      'size': (124, 12), 'mtime': (136, 12)}[blank]
            h[off:off+n] = b' ' * n
        h[148:156] = chksum if chksum else b'%06o\0 ' % sum(h)
        return bytes(h) + data + b'\0' * (-len(data) % 512) + b'\0' * 1024

    c = sum(bytearray(hdr())[0:148]) + sum(bytearray(hdr())[156:512]) \
        + ord(' ') * 8
    forms = [
        ('size: 11 digits then NUL',        hdr(size=b'%011o\0' % sz)),
        ('size: 11 digits then space',      hdr(size=b'%011o ' % sz)),
        ('size: 12 digits, no terminator',  hdr(size=b'%012o' % sz)),
        ('size: NUL then junk after it',    hdr(size=b'%010o\0&' % sz)),
        ('size: space then junk after it',  hdr(size=b'%010o &' % sz)),
        ('size: junk where the terminator belongs', hdr(size=b'%010o&\0' % sz)),
        ('size: leading blanks then digits', hdr(size=b'   %08o\0' % sz)),
        ('size: all NUL',                   hdr(size=b'\0' * 12)),
        ('chksum: 6 digits, NUL, space',    hdr(chksum=b'%06o\0 ' % c)),
        ('chksum: 6 digits, NUL, junk',     hdr(chksum=b'%06o\0&' % c)),
        ('chksum: 6 digits, space, junk',   hdr(chksum=b'%06o &' % c)),
        ('chksum: 7 digits then NUL',       hdr(chksum=b'%07o\0' % c)),
        ('chksum: 8 digits, no terminator', hdr(chksum=b'%08o' % c)),
    ]
    forms += [('%s: nothing but blanks' % f, hdr(blank=f))
              for f in ('mode', 'uid', 'gid', 'size', 'mtime')]
    return forms

forms = ([('size 0, ' + w, a) for w, a in build(0, b'')]
         + [('size 12, ' + w, a) for w, a in build(12, b'hello world\n')])

def listing(prog, arc):
    r = subprocess.run([prog, '-tvf', '-'], input=arc,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return r.returncode, r.stdout

def unpack(prog, arc, dest):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    rc = subprocess.run([prog, '-xf', '-', '-C', dest], input=arc,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL).returncode
    out = []
    for root, ds, fs in os.walk(dest):
        for f in sorted(ds + fs):
            q = os.path.join(root, f)
            out.append((os.path.relpath(q, dest),
                        open(q, 'rb').read() if os.path.isfile(q) else None))
    return rc, sorted(out)

# What GNU tar does with each form, measured against tar 1.35 and written
# down.  This was `accepted >= 8 and refused >= 6`, which is a count over a
# bound and not a statement about the forms: 23 against 8 and 13 against 6 is
# slack enough to hide a builder that had stopped varying the field, since
# eighteen identical copies of a readable header satisfy it.  A form moving
# from one side to the other is now named.
REFUSED = set(
    ['size %d, size: junk where the terminator belongs' % sz
     for sz in (0, 12)]
    + ['size %d, %s: nothing but blanks' % (sz, f)
       for sz in (0, 12)
       for f in ('mode', 'uid', 'gid', 'size', 'mtime')]
    # An all-NUL size field reads as zero, which is the truth in the first
    # table and a desynchronised stream in the second.
    + ['size 12, size: all NUL'])

bad, accepted, refused, compared, unpacked = [], 0, 0, 0, 0
saw_refused = set()
for what, arc in forms:
    ra, outa = listing(tarx, arc)
    rg, outg = listing(gnutar, arc)
    a, g = ra == 0, rg == 0
    if a != g:
        bad.append('%s: tarx %s, GNU tar %s'
                   % (what, 'read' if a else 'refused',
                      'read' if g else 'refused'))
    elif g:
        # The accept direction, discarded here exactly as it was in the
        # mutation sweep above: both exiting 0 says nothing about what either
        # one read out of the field.
        if not outg or not outa:
            bad.append('%s: read by both and neither listed anything' % what)
        elif outa != outg:
            bad.append('%s: both read it, different listing: %r against %r'
                       % (what, outg, outa))
        else:
            compared += 1
            xa = unpack(tarx, arc, tmp + '/numx/a')
            xg = unpack(gnutar, arc, tmp + '/numx/g')
            if not xg[1] or not xa[1]:
                bad.append('%s: read by both and nothing was extracted' % what)
            elif xa != xg:
                bad.append('%s: both read it, different extraction: %r '
                           'against %r' % (what, xg, xa))
            else:
                unpacked += 1
    if g:
        accepted += 1
    else:
        refused += 1
        saw_refused.add(what)
shutil.rmtree(tmp + '/numx', ignore_errors=True)
assert not bad, '; '.join(bad)
# A table GNU tar refuses outright, or reads outright, agrees with the oracle
# while testing one branch.  Both outcomes are in it by construction now,
# because which form falls on which side is written down rather than counted.
assert saw_refused == REFUSED, (
    'GNU tar refuses a different set of forms than the one written down. '
    'It now refuses %r and reads %r, against the list measured from tar '
    '1.35.  A different tar is a reason to re-measure; the same tar is a '
    'table that has stopped varying the field.'
    % (sorted(saw_refused - REFUSED), sorted(REFUSED - saw_refused)))
# Every form GNU tar read, not most of them.
assert compared == accepted and unpacked == accepted, (
    '%d read, %d listings compared, %d trees compared'
    % (accepted, compared, unpacked))
print('%d forms: %d read by GNU tar, %d refused; %d listings and %d trees'
      % (len(forms), accepted, refused, compared, unpacked))
PYNUM
then
	ok "numeric field forms: tarx reaches GNU tar's verdict, listing and extraction on every one"
else
	no "numeric field forms: $(tail -c 500 "$TMP/num.out" | tr '\n' ' ')"
fi
# ===================================================================== #
# 8c. every byte of a small archive, one at a time                       #
# ===================================================================== #
# The 1000-flip sweep above covers 3.5 per cent of its archive, and with a
# fixed seed it is the SAME 3.5 per cent however often it runs: the other
# 96.5 per cent is not sampled rarely, it is never sampled.  That is how nine
# malformed pax framings stayed readable with a thousand mutants going past
# them every run -- the six bytes of the record block that expose them were
# reached 0 times, where the whole block was reached 14.
#
# So a second corpus, small enough to be exhaustive: an archive of a pax
# extended header, its records, one ordinary member and the two zero blocks,
# with every one of its 3072 bytes flipped once.  Complete coverage of a
# small archive beats a sample of a large one, and this is the sweep that
# found the framing bug.
#
# It stops after five divergences rather than collecting them all, so the
# section-9 child runs, where every mutant diverges by construction, cost
# nothing instead of five seconds each.
if python3 - "$TARX_REAL" "$GNUTAR" "$DIAGLOG" >"$TMP/exh.out" 2>&1 <<'PYEXH'
import subprocess, sys
tarx, gnutar, diaglog = sys.argv[1], sys.argv[2], sys.argv[3]
diag = open(diaglog, 'ab')


def hdr(name, typ, size):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % 0o644
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[265:266] = b'x'
    h[297:298] = b'x'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


recs = b'16 path=renamed\n'
base = (hdr('PaxHeaders/x', 'x', len(recs)) + recs + b'\0' * (512 - len(recs))
        + hdr('orig', '0', 6) + b'hello\n' + b'\0' * 506 + b'\0' * 1024)
assert len(base) == 6 * 512, len(base)


def run(prog, arc):
    r = subprocess.run([prog, '-tvf', '-'], input=arc, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE)
    if prog == tarx:
        # The real binary, for the same reason as the sweep above: the log
        # section 10 reads is written here instead of by a wrapper forked
        # 3072 times.
        diag.write(r.stderr)
    return r.returncode, r.stdout


# The unmutated archive first: both have to read it and agree, or every
# comparison below is against a baseline that was already broken.
z0, o0 = run(tarx, base)
z1, o1 = run(gnutar, base)
assert z0 == 0 and z1 == 0 and o0 and o0 == o1, (
    'the unmutated archive already disagrees: %r %r %r %r' % (z0, z1, o0, o1))

div, crashed, verdict = [], [], {}
for off in range(len(base)):
    m = bytearray(base)
    m[off] ^= 0x5a
    arc = bytes(m)
    ra, outa = run(tarx, arc)
    rg, outg = run(gnutar, arc)
    if ra < 0 or ra >= 128:
        crashed.append((off, ra))
    ka, kg = ra == 0, rg == 0
    verdict[(ka, kg)] = verdict.get((ka, kg), 0) + 1
    if ka != kg:
        div.append((off, off // 512, off % 512, 'tarx %s, GNU tar %s'
                    % ('read' if ka else 'refused',
                       'read' if kg else 'refused')))
    elif ka and outa != outg:
        div.append((off, off // 512, off % 512, 'both read it: %r against %r'
                    % (outg, outa)))
    elif not ka and not outg.startswith(outa):
        # Both refused: tarx stops at the bad header where GNU tar carries
        # on, so one listing is shorter, but it is still a prefix.
        div.append((off, off // 512, off % 512,
                    'both refused it and tarx listed something GNU tar did '
                    'not: %r against %r' % (outg, outa)))
    if len(div) >= 5:
        break
assert not crashed, 'crashed: %r' % crashed[:5]
assert not div, ('%r (offset, block, byte, what)' % div)
assert verdict.get((True, True), 0) > 0 and verdict.get((False, False), 0) > 0, (
    'one outcome only, so one branch: %r' % verdict)
print('%d single-byte mutants: %r' % (len(base), sorted(verdict.items())))
PYEXH
then
	ok "every byte of a small pax archive, flipped one at a time"
else
	no "every byte of a small pax archive, flipped one at a time: $(tail -c 400 "$TMP/exh.out" | tr '\n' ' ')"
fi

# ===================================================================== #
# 8d. the same sweep over a DIFFERENT archive                            #
# ===================================================================== #
# Both sweeps above read one archive each, and the question "which bytes" was
# asked without ever asking "which archive".  The 1000-flip corpus mutates
# tarx's own archive of the fixture tree, which is `gnu` format with no
# sparse member, no base-256 field and no 'L' header in it; the exhaustive
# one is six blocks of pax.  So the old-GNU 'S' reader, which is the longest
# and least ordinary parser in the program, was reached by neither, and a
# typeflag of 'S' is not something a random byte flip produces.
#
# This is the sweep that found the two 'S' divergences above: the terminator
# rule, and which of the two apparent sizes a member has.  The same sweep
# over a GNU-written 'L' long-name archive, 3072 bytes exhaustively, found
# nothing, which is worth as much and is why it is not here: a negative
# result from a sweep already written is cheap, a sweep kept running for ever
# is not.
#
# Only the two header blocks are swept, not the data.  A flip in a data block
# of a sparse member is a flip in file content, and the 1000-flip corpus
# already covers that class; 1024 bytes exhaustively is what the map costs.
mkdir -p "$TMP/spm"
python3 - "$TMP/spm/h" <<'PY'
import sys
# Five 4 KiB extents with holes between them, which is one more than an 'S'
# header holds, so GNU tar has to write a continuation block.
f = open(sys.argv[1], 'wb')
for i in range(5):
    f.seek((2 * i + 1) * 4096)
    f.write(bytes([65 + i]) * 4096)
f.truncate(10 * 4096)
f.close()
PY
if oracle "GNU tar writes the oldgnu sparse archive for the header sweep" \
	"$GNUTAR" --format=oldgnu --sparse -cf "$TMP/spm.tar" -C "$TMP/spm" h
then
	if python3 - "$TMP/spm.tar" "$TARX" "$GNUTAR" "$TMP/spmx" \
		>"$TMP/spm.out" 2>&1 <<'PYSPM'
import os, shutil, subprocess, sys
arc, tarx, gnutar, work = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
base = open(arc, 'rb').read()

# The fixture has to BE the thing this sweep is for.  A filesystem that gave
# the builder no holes leaves GNU tar writing an ordinary dense member, and
# then every byte below is a byte of a ustar header that two other sweeps
# already cover.
assert chr(base[156]) == 'S', 'typeflag is %r, not S' % chr(base[156])
assert base[482] == 1, 'isextended is %r: no continuation block' % base[482]
assert base[512 + 504] == 0, 'more than one continuation block'


def listing(prog, arc):
    r = subprocess.run([prog, '-tvf', '-'], input=arc,
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return r.returncode, r.stdout


def unpack(prog, arc, dest):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    rc = subprocess.run([prog, '-xf', '-', '-C', dest], input=arc,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL).returncode
    out = []
    for root, ds, fs in os.walk(dest):
        for f in sorted(fs):
            p = os.path.join(root, f)
            st = os.stat(p)
            out.append((f, st.st_size, st.st_blocks,
                        open(p, 'rb').read()))
    return rc, out


ra, outa = listing(tarx, base)
rg, outg = listing(gnutar, base)
assert ra == 0 and rg == 0 and outa and outa == outg, (
    'the unmutated archive already disagrees: %r %r %r %r'
    % (ra, rg, outa, outg))

div, crashed, verdict, xcmp = [], [], {}, 0
for off in range(1024):
    m = bytearray(base)
    m[off] ^= 0x5a
    mut = bytes(m)
    ra, outa = listing(tarx, mut)
    rg, outg = listing(gnutar, mut)
    if ra < 0 or ra >= 128:
        crashed.append((off, ra))
        continue
    ka, kg = ra == 0, rg == 0
    verdict[(ka, kg)] = verdict.get((ka, kg), 0) + 1
    where = (off, off // 512, off % 512)
    if ka != kg:
        div.append(where + ('tarx %s, GNU tar %s'
                            % ('read' if ka else 'refused',
                               'read' if kg else 'refused'),))
    elif not ka:
        if not outg.startswith(outa):
            div.append(where + ('both refused and tarx listed more: %r '
                                'against %r' % (outg, outa),))
    elif outa != outg:
        div.append(where + ('both read it: %r against %r' % (outg, outa),))
    else:
        # The map decides the BYTES, and a listing cannot see them: the
        # apparent size is one number out of the header.
        rca, fa = unpack(tarx, mut, work + '/a')
        rcg, fb = unpack(gnutar, mut, work + '/g')
        if not fa or not fb:
            div.append(where + ('extracted nothing: %d and %d files'
                                % (len(fa), len(fb)),))
        elif (rca == 0) != (rcg == 0) or fa != fb:
            div.append(where + ('extracted differently: rc %d/%d, %r against %r'
                                % (rca, rcg,
                                   [(n, s, b) for n, s, b, _ in fb],
                                   [(n, s, b) for n, s, b, _ in fa]),))
        else:
            xcmp += 1
    if len(div) >= 5:
        break
shutil.rmtree(work, ignore_errors=True)
assert not crashed, 'crashed: %r' % crashed[:5]
assert not div, '%r (offset, block, byte, what)' % div
assert verdict.get((True, True), 0) and verdict.get((False, False), 0), (
    'one outcome only, so one branch: %r' % verdict)
assert xcmp == verdict[(True, True)], (
    '%d trees compared, %d accepted' % (xcmp, verdict[(True, True)]))
print('1024 header bytes of an oldgnu sparse archive: %r, %d trees compared'
      % (sorted(verdict.items()), xcmp))
PYSPM
	then
		ok "every byte of an oldgnu sparse header and its continuation block"
	else
		no "every byte of an oldgnu sparse header and its continuation block: $(tail -c 400 "$TMP/spm.out" | tr '\n' ' ')"
	fi
fi
rm -rf "$TMP/spm" "$TMP/spm.tar" "$TMP/spmx"

# ===================================================================== #
# 8e. the sanitiser build has to be audible                              #
# ===================================================================== #
# UBSan's default is to print the finding and CARRY ON, so the process exits
# 0 and a harness that compares output and exit status hears nothing.  Not
# hypothetical here: with a negative shift exponent planted in get_num, on
# the header parse path, `make test-asan` reported 283 passed, 0 failed while
# every single run of tarx printed "runtime error: shift exponent -8 is
# negative" to stderr.  ASan halts, UBSan does not, and the suite reads only
# what tarx prints on stdout and what it exits with.
#
# Two checks rather than a sentence in the README.  The first is the
# mechanism, compiled and run both ways so the claim is a measurement: the
# same probe exits 0 without -fno-sanitize-recover=all and nonzero with it.
# The second is that the Makefile's sanitiser build carries the flag, which
# is the thing that would quietly rot.  A grep is a weak check on its own and
# is not on its own: the first one says what the flag does.
cat >"$TMP/ubprobe.c" <<'EOF'
/* A negative shift exponent: undefined, and UBSan reports it at run time. */
int main(int argc, char **argv)
{
	volatile int sh = -argc;
	volatile unsigned v = 1u;
	v = v << sh;
	(void)argv;
	return 0;
}
EOF
ubcc=${CC:-gcc}
if "$ubcc" -std=c11 -fsanitize=undefined -o "$TMP/ubprobe-recover" \
	"$TMP/ubprobe.c" 2>/dev/null &&
   "$ubcc" -std=c11 -fsanitize=undefined -fno-sanitize-recover=all \
	-o "$TMP/ubprobe-halt" "$TMP/ubprobe.c" 2>/dev/null
then
	"$TMP/ubprobe-recover" >/dev/null 2>&1; ubr=$?
	"$TMP/ubprobe-halt" >/dev/null 2>&1; ubh=$?
	if [ "$ubr" -eq 0 ] && [ "$ubh" -ne 0 ]; then
		ok "UBSan reports and continues by default, and halts with -fno-sanitize-recover"
	else
		no "UBSan reports and continues by default, and halts with -fno-sanitize-recover (recovering build exited $ubr, halting build $ubh)"
	fi
else
	no "UBSan reports and continues by default, and halts with -fno-sanitize-recover (the probe did not compile)"
fi
assert "the sanitiser build asks UBSan to halt rather than carry on" \
	grep -q -- '-fno-sanitize-recover=all' "$ROOT/Makefile"
rm -f "$TMP/ubprobe.c" "$TMP/ubprobe-recover" "$TMP/ubprobe-halt"

# ===================================================================== #
# 8e2. an archive that stops in the middle of something                  #
# ===================================================================== #
# Two more of section 10's unreached messages, both about an archive that
# ends early.  The malformed table above truncates at a header and between
# members, which is why "truncated header" and "archive ended in a partial
# block" were reached; it has nothing that stops inside a member's DATA or
# inside a pax header's payload block, and those are separate paths with
# separate messages.
#
# GNU tar refuses both ("Unexpected EOF in archive", exit 2) and so does
# tarx, and the verdicts are compared rather than assumed.  What differs is
# what is left behind: GNU tar writes the 512 bytes that did arrive and tarx
# writes nothing, because it reads a whole chunk before writing any of it.
# Both are defensible on an archive that is corrupt and both exit 2, so the
# residue is written down here as a divergence rather than fixed, and if
# either side changes the check says so.
python3 - "$TMP/early" <<'EARLYPY'
import sys


def hdr(name, typ='0', size=0, mode=0o644):
    h = bytearray(512)
    h[0:len(name)] = name.encode()
    h[100:108] = b'%07o\0' % mode
    h[108:116] = b'%07o\0' % 0
    h[116:124] = b'%07o\0' % 0
    h[124:136] = b'%011o\0' % size
    h[136:148] = b'%011o\0' % 1700000000
    h[148:156] = b' ' * 8
    h[156] = ord(typ)
    h[257:263] = b'ustar\0'
    h[263:265] = b'00'
    h[148:156] = b'%06o\0 ' % sum(h)
    return bytes(h)


# A member declaring 1024 bytes with 512 of them in the file, and a pax
# header whose payload block never arrives at all.
open(sys.argv[1] + '-data.tar', 'wb').write(hdr('big', '0', 1024) + b'A' * 512)
recs = b'20 path=renamed-xx\n'
open(sys.argv[1] + '-pax.tar', 'wb').write(hdr('PaxHeaders/x', 'x', len(recs)))
EARLYPY
# <program> <archive> -- status, what is left on disk and what was said
early_facts() {
	rm -rf "$TMP/early-d"; mkdir -p "$TMP/early-d"
	"$1" -xf "$2" -C "$TMP/early-d" >/dev/null 2>"$TMP/early.err"
	printf 'rc=%s big=%s err=%s' "$?" \
		"$(stat -c %s "$TMP/early-d/big" 2>/dev/null)" \
		"$(tr '\n' ';' <"$TMP/early.err")"
}
edx=$(early_facts "$TARX" "$TMP/early-data.tar")
edg=$(early_facts "$GNUTAR" "$TMP/early-data.tar")
case $edg in
"rc=2 big=512 err="*"Unexpected EOF"*)
	eq "a member whose data stops early: refused, and the member is named" \
		"$edx" "rc=2 big=0 err=tarx: unexpected end of archive in big;";;
*)
	no "a member whose data stops early: refused, and the member is named (the oracle did something else: $edg)";;
esac
epx=$(early_facts "$TARX" "$TMP/early-pax.tar")
epg=$(early_facts "$GNUTAR" "$TMP/early-pax.tar")
case $epg in
"rc=2 big= err="*"Unexpected EOF"*)
	eq "a pax payload block that never arrives: refused" \
		"$epx" "rc=2 big= err=tarx: unexpected end of archive in header payload;";;
*)
	no "a pax payload block that never arrives: refused (the oracle did something else: $epg)";;
esac
rm -rf "$TMP/early-d" "$TMP/early-data.tar" "$TMP/early-pax.tar" "$TMP/early.err"

# ===================================================================== #
# 8f. the three usage errors                                             #
# ===================================================================== #
# Section 10 found these: three messages any invocation could have reached,
# and nothing here ever did, because every other check in this file hands
# tarx a well-formed command line.  GNU tar refuses all three as well, exit
# 2 with a diagnostic, so its status is read beside tarx's rather than tarx
# being the only authority on what counts as a usage error.
for u in "-c:create: no input paths" \
	 "-c -t:pick exactly one of -c, -t, -x" \
	 "-x --strip-components=abc:--strip-components wants a number, not 'abc'"
do
	uargs=${u%%:*}; uwant=${u#*:}
	uerr=$("$TARX" $uargs </dev/null 2>&1 >/dev/null); urc=$?
	"$GNUTAR" $uargs </dev/null >/dev/null 2>&1; ugrc=$?
	if [ "$urc" -eq 2 ] && [ "$ugrc" -ne 0 ] &&
	   [ "$uerr" = "tarx: $uwant" ]; then
		ok "usage[$uargs]: refused, exit 2, and GNU tar refuses it too"
	else
		no "usage[$uargs]: refused, exit 2, and GNU tar refuses it too (rc=$urc, tar rc=$ugrc, said '$uerr')"
	fi
done

# ===================================================================== #
# 9. the harness tested the way the code is                              #
# ===================================================================== #
# Can this suite tell "GNU tar agreed" from "GNU tar said nothing"?  It could
# not.  Against a tar that printed nothing and exited 0 it reported 98
# passed, 36 of them claims about what GNU tar had done.  So the stub is a
# case now: every check whose name claims something about the oracle must go
# red when the oracle says nothing, and the list of such checks comes from
# this run rather than from a literal nobody will maintain.
#
# Runs in a child with TARX_SELFTEST=1 set, which is what stops the recursion.
if [ "${TARX_SELFTEST:-0}" != 1 ]; then
	mkdir -p "$TMP/stub"
	# The stub answers --version with a GNU tar line and is mute about
	# everything else, so it gets past the gate at the top of this file and
	# the child tests the thing meant here: an oracle that ran and reported
	# on nothing.  "Not installed" is the separate case below.
	printf '#!/bin/sh\ncase $1 in --version) echo "tar (GNU tar) 0.0-stub";; esac\nexit 0\n' \
		>"$TMP/stub/tar"
	chmod +x "$TMP/stub/tar"
	TARX_SELFTEST=1 TARX_SKIP_BIG=1 GNUTAR="$TMP/stub/tar" \
		"$HERE/run.sh" >"$TMP/stub.out" 2>&1
	stub_rc=$?
	# That child is this whole file run again, so its verdict is the only
	# thing in here that tests the reporting path -- and it was dropped on
	# the floor.  Four one-line edits to this file each left the suite
	# reporting a full green count: no() not incrementing fail, the last
	# line's `[ "$fail" -eq 0 ]` replaced by true, eq() always taking the
	# true branch, and same() degraded back to eq().  Reported by a direct
	# exit rather than a no(), because a failure counter that has been
	# deleted cannot report itself, and a comparator that always agrees
	# cannot report that it does.
	#
	# WHICH checks may survive a mute oracle is written down below, and
	# that list is what kills all four: the first two make the child exit
	# 0, and the other two put names into it that are not on the list.
	# It replaces two things.  A floor on the child's failure count, 50
	# against a measured 153, which is a bound where the question is which
	# checks went red.  And `grep -E 'GNU|oracle sanity|sparse\['` over
	# THIS run's own passed list, which is a required list read off the
	# subject's own output: a check resting on GNU tar whose name does not
	# happen to mention it was exempt, and nothing in here could say how
	# many of those there were.  Writing all 86 of them down answers it:
	# none, measured, every one of them an absence, an exit status, a fact
	# about the fixture, or a tarx-to-tarx round trip.  A name added here
	# is a claim that the check does not read the oracle, so read it before
	# adding one.
	stub_fail=$(sed -n 's/^[0-9]* passed, \([0-9]*\) failed$/\1/p' "$TMP/stub.out")
	sed -n 's/^ok   //p' "$TMP/stub.out" | sort >"$TMP/stub.passed"
	sort >"$TMP/oracle.free" <<'ORACLEFREE'
a component swapped mid-extraction cannot redirect the deferred chmod
a member whose parent component is a plain file is refused
a device member is skipped with a nonzero status, not silently
archive ends with two 512-byte zero blocks
every mutating syscall of an extraction names one component under a directory fd
fifteen hostile archives, no more and no fewer
long paths use the right encodings
malformed[random]: exits cleanly (rc=2), no signal
malformed[sp_overclaim]: no data written past the stored size
malformed[sp_trunc]: tarx reaches GNU tar's verdict (rc=0), no signal
malformed[trunc_hdr]: exits cleanly (rc=2), no signal
malformed[trunc_mid]: exits cleanly (rc=0), no signal
malformed[zero]: exits cleanly (rc=2), no signal
mixed archive: safe member after the bad one extracted
mixed archive: safe member before the bad one extracted
names that only look hostile are extracted, not refused
pax size=: tarx extracts it
pre-existing symlink at an intermediate component is not written through
pre-existing symlink at an intermediate component refuses loudly
pre-existing symlink case still refuses loudly
pre-existing symlink in dest is not written through
refuse[absolute]: nonzero exit and a REFUSING message
refuse[absolute]: nothing written beside the destination
refuse[absolute]: payload never written
refuse[abs_prefix]: nonzero exit and a REFUSING message
refuse[abs_prefix]: nothing written beside the destination
refuse[abs_prefix]: payload never written
refuse[dotdot_deep]: nonzero exit and a REFUSING message
refuse[dotdot_deep]: nothing written beside the destination
refuse[dotdot_deep]: payload never written
refuse[dotdot]: nonzero exit and a REFUSING message
refuse[dotdot]: nothing written beside the destination
refuse[dotdot]: payload never written
refuse[gnu_dotdot]: nonzero exit and a REFUSING message
refuse[gnu_dotdot]: nothing written beside the destination
refuse[gnu_dotdot]: payload never written
refuse[hardesc]: nonzero exit and a REFUSING message
refuse[hardesc]: nothing written beside the destination
refuse[hardesc]: payload never written
refuse[mixed]: nonzero exit and a REFUSING message
refuse[mixed]: nothing written beside the destination
refuse[mixed]: payload never written
refuse[pax_abs]: nonzero exit and a REFUSING message
refuse[pax_abs]: nothing written beside the destination
refuse[pax_abs]: payload never written
refuse[pax_dotdot]: nonzero exit and a REFUSING message
refuse[pax_dotdot]: nothing written beside the destination
refuse[pax_dotdot]: payload never written
refuse[symabs]: nonzero exit and a REFUSING message
refuse[symabs]: nothing written beside the destination
refuse[symabs]: payload never written
refuse[symdeep]: nonzero exit and a REFUSING message
refuse[symdeep]: nothing written beside the destination
refuse[symdeep]: payload never written
refuse[symesc]: nonzero exit and a REFUSING message
refuse[symesc]: nothing written beside the destination
refuse[symesc]: payload never written
refuse[via_symlink]: nonzero exit and a REFUSING message
refuse[via_symlink]: nothing written beside the destination
refuse[via_symlink]: payload never written
setuid bit is not restored from an archive
eleven hand-written sparse maps, no more and no fewer
strip-components: a hard link still shares an inode at depth 1
tarx -c exits 0
tarx -c is silent on stderr
tarx refuses the stripped name that leaves the destination
tarx->tarx: >100 byte symlink target preserved
tarx->tarx: diff -r byte-identical
tarx->tarx: hard link shares an inode
tarx->tarx: mode 0700 preserved
tarx->tarx round trip extracts
tarx->tarx: symlink target preserved
tarx -x --strip-components exits 0 at every depth
the absolute-path canary /tmp/escape was never created
the absolute-path canary /tmp/tarx-should-never-write-this was never created
the escape detector finds a payload that IS there
the fixture tree has all 40 members
the mtime fixture is outside the fixed field's range
the sparse fixture's holes are where the builder put them
the messages this run provokes are exactly the ones listed
the messages nothing here reaches are exactly the ones listed
only '%s: %s' is indistinguishable in the output
the special-member fixture has a FIFO and the two directory bits
the stray detector finds a file beside the destination
the sanitiser build asks UBSan to halt rather than carry on
UBSan reports and continues by default, and halts with -fno-sanitize-recover
ORACLEFREE
	vacuous=$(comm -13 "$TMP/oracle.free" "$TMP/stub.passed" | tr '\n' ';')
	stale=$(comm -23 "$TMP/oracle.free" "$TMP/stub.passed" | tr '\n' ';')
	if [ "$stub_rc" -eq 0 ]; then
		echo "$0: BROKEN: run against an oracle that says nothing, this" >&2
		echo "$0: suite exited $stub_rc and reported ${stub_fail:-no} failures." >&2
		echo "$0: its reporting path does not work, so nothing it says is a result." >&2
		exit 3
	fi
	# Separate message, because the two have different causes and one
	# blaming the other is worse than no message.  A tarx binary replaced
	# by `exit 0` trips this one, not the exit status above: a dozen checks
	# whose names mention GNU tar pass in both runs, because both sides of
	# them did nothing.
	if [ -n "$vacuous" ]; then
		echo "$0: BROKEN: these claims passed against an oracle that says" >&2
		echo "$0: nothing: $vacuous" >&2
		echo "$0: either they never read the oracle's answer, or the thing" >&2
		echo "$0: under test is not answering either, or the comparisons" >&2
		echo "$0: in here are not comparing.  Nothing above is a result." >&2
		exit 3
	fi
	# and the stub run has to have been a real run, not a crash: it must
	# pass every check on that list and no other.  The missing direction is
	# what a crash looks like, and it is also what a stale list looks like,
	# so it names them rather than counting them.
	if [ -z "$stale" ] && [ -z "$vacuous" ]; then
		ok "the silent-oracle run passed exactly the checks that do not read the oracle"
	else
		no "the silent-oracle run passed exactly the checks that do not read the oracle (did not pass: $stale; passed and should not: $vacuous)"
	fi

	# The other half: the suite against a mute TARX.  The paragraph above
	# predicted what that does -- "a dozen checks whose names mention GNU
	# tar" -- without ever running it.  Run, it passed 70 of the 198 then
	# and 75 of the 217 now, which is what the subject standing in for its
	# own oracle would look like if the suite had any of that in it.  It
	# does not: every one is an absence, an exit status, or a claim about
	# GNU tar and the fixtures that does not involve tarx at all, and each
	# sits beside a sibling that goes red.  The
	# 30 refusal checks for "nothing beside the destination" and "payload
	# never written" are two absences by construction, which is why they
	# have a positive control; the four "exits cleanly, no signal" are
	# satisfied by every exit status under 128, which is why they now have
	# GNU tar's verdict beside them.
	#
	# This was a ceiling of 76 with a floor of 100 beneath it, and the
	# question it is asking is WHICH of them.  Same repair as the oracle-free
	# list above, one gate along: the names are written down and the set
	# has to match.  A new check that a do-nothing tarx satisfies is then
	# named rather than counted, and so is one that stops being satisfied.
	#
	# Thirty-seven of these are not on the oracle-free list above, which is
	# the shape worth seeing: they are the "(oracle sanity)" claims, which
	# are about what GNU tar put in the fixture and involve tarx nowhere,
	# plus the asserts that read only an exit status, plus the two absence
	# checks for the archives GNU tar -P built.  Each sits beside a
	# comparison that goes red.  Three of them are the malformed cases
	# reading rc=0 where the real tarx reads rc=2, which is why the exit
	# status is in the check name.
	printf '#!/bin/sh\nexit 0\n' >"$TMP/stub/tarx"
	chmod +x "$TMP/stub/tarx"
	TARX_SELFTEST=1 TARX_SKIP_BIG=1 TARX="$TMP/stub/tarx" \
		"$HERE/run.sh" >"$TMP/mutex.out" 2>&1
	sed -n 's/^ok   //p' "$TMP/mutex.out" | sort >"$TMP/mutex.passed"
	sort >"$TMP/mutex.allowed" <<'MUTEXOK'
fifteen hostile archives, no more and no fewer
GNU(gnu)->tarx: extract succeeds
GNU(gnu)->tarx: list succeeds
GNU(oldgnu)->tarx: extract succeeds
GNU(oldgnu)->tarx: list succeeds
GNU(posix)->tarx: extract succeeds
GNU(posix)->tarx: list succeeds
GNU tar also rejects sp_short (oracle sanity)
GNU tar -P really stored an absolute path (oracle sanity)
GNU tar -P really stored '../escape' (oracle sanity)
GNU tar really wrote gnu (oracle sanity)
GNU tar really wrote oldgnu (oracle sanity)
GNU tar really wrote pax0.0 (oracle sanity)
GNU tar really wrote pax0.1 (oracle sanity)
GNU tar really wrote pax1.0 (oracle sanity)
GNU tar skips the bad header and lists the members behind it (oracle sanity)
GNU tar's own listing of that table holds the escapes (oracle sanity)
GNU tar follows a pre-existing symlink at an intermediate component too (oracle sanity)
GNU tar refuses to follow a symlink the archive itself planted (oracle sanity)
GNU tar refuses that member too and leaves the same tree (oracle sanity)
GNU tar cannot create that device node either and leaves the same tree (oracle sanity)
GNU tar writes a non-empty --format=ustar archive of the splittable tree
GNU tar writes that member outside the destination (oracle sanity)
GNU tar replaces a symlink at a directory member's own name and stays inside the destination (oracle sanity)
GNU tar writes through a pre-existing symlink, outside the destination (oracle sanity)
GNU tar wrote mtime= records and zeroed the fixed field
GNU tar wrote uid=/gid= records and zeroed the fixed fields
GNU tar wrote uname=/gname= records and truncated the fixed fields
GNU(ustar)->tarx: extract succeeds
malformed[random]: exits cleanly (rc=0), no signal
malformed[sp_trunc]: tarx reaches GNU tar's verdict (rc=0), no signal
malformed[trunc_hdr]: exits cleanly (rc=0), no signal
malformed[trunc_mid]: exits cleanly (rc=0), no signal
malformed[zero]: exits cleanly (rc=0), no signal
pax mtime=: tarx extracts it
pax size=: tarx extracts it
pre-existing symlink at an intermediate component is not written through
pre-existing symlink in dest is not written through
refuse[absolute]: nothing written beside the destination
refuse[absolute]: payload never written
refuse[abs_prefix]: nothing written beside the destination
refuse[abs_prefix]: payload never written
refuse[dotdot_deep]: nothing written beside the destination
refuse[dotdot_deep]: payload never written
refuse[dotdot]: nothing written beside the destination
refuse[dotdot]: payload never written
refuse[gnu_absolute_real]: nothing written beside the destination
refuse[gnu_absolute_real]: payload never written
refuse[gnu_dotdot]: nothing written beside the destination
refuse[gnu_dotdot]: payload never written
refuse[gnu_dotdot_real]: nothing written beside the destination
refuse[gnu_dotdot_real]: payload never written
refuse[hardesc]: nothing written beside the destination
refuse[hardesc]: payload never written
refuse[mixed]: nothing written beside the destination
refuse[mixed]: payload never written
refuse[pax_abs]: nothing written beside the destination
refuse[pax_abs]: payload never written
refuse[pax_dotdot]: nothing written beside the destination
refuse[pax_dotdot]: payload never written
refuse[symabs]: nothing written beside the destination
refuse[symabs]: payload never written
refuse[symdeep]: nothing written beside the destination
refuse[symdeep]: payload never written
refuse[symesc]: nothing written beside the destination
refuse[symesc]: payload never written
refuse[via_symlink]: nothing written beside the destination
refuse[via_symlink]: payload never written
setuid bit is not restored from an archive
eleven hand-written sparse maps, no more and no fewer
sparse[gnu]: tarx -x succeeds
sparse[oldgnu]: tarx -x succeeds
sparse[pax0.0]: tarx -x succeeds
sparse[pax0.1]: tarx -x succeeds
sparse[pax1.0]: tarx -x succeeds
sparse: tarx reads the member for the three-hop
tarx -c exits 0
tarx -c is silent on stderr
tarx->GNU->tarx triple hop extracts
tarx->tarx round trip extracts
tarx -x --strip-components exits 0 at every depth
the absolute-path canary /tmp/escape was never created
the absolute-path canary /tmp/tarx-should-never-write-this was never created
the --format=gnu archive really is gnu (oracle sanity)
the --format=oldgnu archive really is oldgnu (oracle sanity)
the --format=posix archive really is posix (oracle sanity)
the --format=ustar archive really is ustar (oracle sanity)
the escape detector finds a payload that IS there
the fixture tree has all 40 members
the gnu and oldgnu archives are not the same bytes (oracle sanity)
the mtime fixture is outside the fixed field's range
the sparse fixture's holes are where the builder put them
the special-member fixture has a FIFO and the two directory bits
the stray detector finds a file beside the destination
only '%s: %s' is indistinguishable in the output
the sanitiser build asks UBSan to halt rather than carry on
UBSan reports and continues by default, and halts with -fno-sanitize-recover
MUTEXOK
	mx_extra=$(comm -13 "$TMP/mutex.allowed" "$TMP/mutex.passed" | tr '\n' ';')
	mx_gone=$(comm -23 "$TMP/mutex.allowed" "$TMP/mutex.passed" | tr '\n' ';')
	if [ -z "$mx_extra" ] && [ -z "$mx_gone" ]; then
		ok "a tarx that does nothing satisfies exactly the checks it did"
	else
		no "a tarx that does nothing satisfies exactly the checks it did (newly satisfied: $mx_extra; no longer: $mx_gone)"
	fi

	# The 9 GiB block is skipped on a machine without 10 GiB free, and the
	# count check then subtracts 6 for it.  That arithmetic is exercised
	# only by a run nobody makes: `make test-asan`, or a clone on a small
	# filesystem.  This file already got exactly that wrong once, for
	# section 9's own two checks, and the comment at the bottom says why
	# nobody saw it: every run that reaches it is red for other reasons.
	# So the skipped path is a case, and the thing that makes it a skip
	# rather than a failure is that it has to come out GREEN.  A skip that
	# drops a check without adjusting the count turns this red, and so
	# does one that fires when a fixture was never built.  It costs three
	# seconds: the 9 GiB cases are what make the full run slow.
	TARX_SELFTEST=1 TARX_SKIP_BIG=1 "$HERE/run.sh" >"$TMP/skip.out" 2>&1
	skip_rc=$?
	sk_fail=$(sed -n 's/^[0-9]* passed, \([0-9]*\) failed$/\1/p' "$TMP/skip.out")
	if [ "$skip_rc" -eq 0 ] && [ "${sk_fail:-1}" -eq 0 ] &&
	   grep -q '^skip big-file' "$TMP/skip.out"; then
		ok "with the 9 GiB cases skipped the suite is green and says which it left out"
	else
		no "with the 9 GiB cases skipped the suite is green and says which it left out (rc=$skip_rc, ${sk_fail:-no} failed, $(grep -c '^skip big-file' "$TMP/skip.out") skip lines)"
	fi

	# With no oracle at all the answer is a refusal, not a wall of red.
	noor=$(TARX_SELFTEST=1 GNUTAR="$TMP/stub/absent-tar" "$HERE/run.sh" 2>&1)
	noor_rc=$?
	noor_lines=$(printf '%s\n' "$noor" | wc -l)
	if [ "$noor_rc" -eq 2 ] && [ "$noor_lines" -le 4 ] &&
	   printf '%s' "$noor" | grep -q 'is the oracle for every claim'; then
		ok "with no GNU tar at all the suite refuses instead of reporting on nothing"
	else
		no "with no GNU tar at all the suite refuses instead of reporting on nothing (rc=$noor_rc, $noor_lines lines)"
	fi
fi

# ===================================================================== #
# 10. the messages tarx can print, against the ones this run provokes    #
# ===================================================================== #
# Every check above chooses its own input and then reads what tarx said
# about it.  Nothing asked the question from the other end: tarx.c holds 85
# diagnostic call sites, and a refusal that no input in this suite reaches is
# an unverified claim, not a tested one.  The first run of this section
# answered it: of 60 distinct messages, 21 are provoked by some check above,
# one cannot be told apart in the output, and 38 had never been printed by
# any check here.  Among those were three that any invocation could
# have reached (the three usage errors), one that turned out to be
# unreachable at every input, and one where tarx is stricter than GNU tar in
# a direction nothing was watching.
#
# The catalogue comes out of tarx.c rather than from a list someone keeps up
# to date: the format string of every die() and warn_(), every literal
# reason handed to refuse(), and the reasons path_unsafe() and
# link_escapes() return, which arrive at refuse() as a variable.  A
# conversion specification becomes `.*`, so "mkdir %s: %s" matches the line
# it would print and nothing else.  A call whose format is NOT a literal is
# a hole in that -- the catalogue would be one message short and nothing
# would say so -- so the extractor exits with a message instead of skipping
# the site, which turns all three checks below red.
#
# It constrains the source in both directions, which is the point.  A
# message this run does not provoke has to be written down below as one, so
# adding a refusal nothing reaches turns the suite red; and the reached list
# is matched exactly too, so DELETING a message rather than reaching it
# turns it red as well.  Without the second half the cheapest way to green
# is to delete the uncovered path.
#
# One format cannot be measured from the output at all.  Ten of the 85 sites
# print "%s: %s" -- a path and strerror() -- which matches any line tarx
# writes with a colon in it, including a REFUSING line, so it is listed on
# its own and no claim is made about which of the ten ran.
# The `if` matters.  `comm` against a file that is not there writes to
# stderr and nothing to stdout, so an extractor that died left both sides of
# every comparison below empty and all three checks passed having compared
# nothing.  Found by the guard above firing for the first time: refuse() is
# called with a variable reason, the extractor exited 1 saying so, and the
# run stayed green except for one check in section 9 noticing that a mute
# tarx now satisfied two claims about its own output.
if python3 - "$ROOT/tarx.c" "$DIAGLOG" "$TMP/diag" <<'DIAGPY'
import re, sys

src = open(sys.argv[1]).read()
# Blank the comments, keeping the line count, so a message quoted in a
# comment is not catalogued.
src = re.sub(r'/\*.*?\*/', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), src,
             flags=re.S)

LIT = re.compile(r'"(?:[^"\\]|\\.)*"')
ESC = {'n': '\n', 't': '\t', '\\': '\\', '"': '"', "'": "'", '0': '\0'}


def unlit(text):
    """The bytes of the adjacent C string literals in text."""
    out = []
    for m in LIT.finditer(text):
        body, i = m.group(0)[1:-1], 0
        while i < len(body):
            if body[i] == '\\':
                out.append(ESC[body[i + 1]])
                i += 2
            else:
                out.append(body[i])
                i += 1
    return ''.join(out)


def args_of(s, lparen):
    """The text between a call's parentheses, skipping literals."""
    depth, i = 0, lparen
    while i < len(s):
        if s[i] == '(':
            depth += 1
        elif s[i] == ')':
            depth -= 1
            if depth == 0:
                return s[lparen + 1:i]
        elif s[i] == '"':
            i = LIT.match(s, i).end() - 1
        i += 1
    sys.exit('unbalanced call at offset %d' % lparen)


cat, sites = {}, 0
for m in re.finditer(r'\b(die|warn_|refuse)\s*\(', src):
    args = args_of(src, m.end() - 1)
    if 'const char *' in args:
        # The three definitions, which take a format rather than passing one.
        continue
    if m.group(1) != 'refuse' and '"' not in args.split(',')[0]:
        # A die() or warn_() whose format is not a literal would be invisible
        # here: the catalogue would be one message short and nothing would say
        # so, which is the shape of defect this section exists to catch.  Both
        # of refuse()'s arguments can be variables and the reasons are
        # catalogued from their own `return` statements below, so the guard is
        # not for it.
        sys.exit('%s at line %d prints a format this catalogue cannot read: '
                 '%s' % (m.group(1), src[:m.start()].count('\n') + 1,
                         args.strip()[:60]))
    if m.group(1) == 'refuse':
        # Every literal in the call: two sites pick between two reasons with
        # a ternary and both are messages tarx can print.  The definition
        # itself holds no literal argument and so contributes nothing.
        for lm in LIT.finditer(args):
            cat.setdefault(unlit(lm.group(0)), 'refuse')
            sites += 1
    else:
        # The format is the first argument, possibly several adjacent
        # literals.  The definitions take a `const char *fmt` and match
        # nothing here.
        head = re.match(r'\s*((?:' + LIT.pattern + r'\s*)+)', args)
        if head:
            cat.setdefault(unlit(head.group(1)), m.group(1))
            sites += 1
for m in re.finditer(r'\breturn\s+((?:' + LIT.pattern + r'\s*)+);', src):
    cat.setdefault(unlit(m.group(1)), 'reason')
    sites += 1

log = open(sys.argv[2], errors='replace').read().splitlines()
SPEC = re.compile(r'%[-+ #0-9.*lhzjqL]*[a-zA-Z%]')
out = {'reached': [], 'unreached': [], 'generic': []}
for text, kind in cat.items():
    body = '.*'.join(re.escape(p) for p in SPEC.split(text))
    if kind in ('refuse', 'reason'):
        rx = re.compile(r'^tarx: REFUSING unsafe member .*: ' + body + '$')
    else:
        rx = re.compile(r'^tarx: ' + body + '$')
    if SPEC.sub('', text).strip(' :;') == '':
        # A format that is nothing but conversions and separators matches
        # any line tarx prints, so nothing can be read off the log for it.
        where = 'generic'
    elif any(rx.match(l) for l in log):
        where = 'reached'
    else:
        where = 'unreached'
    out[where].append(text.replace('\n', '\\n'))
for where, lines in out.items():
    with open(sys.argv[3] + '.' + where, 'w') as f:
        f.write(''.join(l + '\n' for l in sorted(lines)))
print('%d sites, %d distinct messages, %d reached by this run'
      % (sites, len(cat), len(out['reached'])))
DIAGPY
then diag_read=1; else diag_read=0; fi
LC_ALL=C sort >"$TMP/diag.want-reached" <<'DIAGREACHED'
%s: invalid sparse archive member
%s: sparse map claims more data than the member stores
%s: typeflag '%c' not extracted
%s: typeflag '%c' read as a regular file
--strip-components wants a number, not '%s'
absolute link target
absolute path
archive ended in a partial block, stopping
archive ended without the two zero blocks
bad size field
bad sparse map entry
blanks in header where a numeric value was expected
contains a ".." component
create: no input paths
data after a zero block, stopping
directory was replaced by a symlink during extraction
empty archive -- not a tar archive
header checksum mismatch -- not a tar archive, or corrupt
link target escapes destination
malformed pax extended header record
malformed pax mtime record: %s
parent component is a symlink
parent component is not a directory
pax %.*s record out of range: %s
pick exactly one of -c, -t, -x
truncated header (%zu bytes)
unexpected end of archive in %s
unexpected end of archive in header payload
unlink %s: %s
DIAGREACHED
# Each line here is a claim that no input in this suite reaches that
# message, and most of them say what would be needed.  The syscall failures
# (mkdir, symlink, link, mkfifo, chmod, ftruncate, dup, chdir, read, write,
# seek, opening the destination) want a hostile or full filesystem rather
# than an archive, and `out of memory` wants a failing malloc; those are not
# dead code, they are code this harness has no instrument for.  The rest are
# archive shapes nothing builds yet, and each is worth a check.
LC_ALL=C sort >"$TMP/diag.want-unreached" <<'DIAGUNREACHED'
%s: file shrank while reading, padding
%s: hard link target %s has fewer than %ld components
%s: link target grew while reading, skipped
%s: seek to %llu: %s
%s: unsupported file type, skipped
GNU.sparse.numbytes without an offset
bad GNU sparse 1.0 map
bad GNU.sparse.map record
bad pax size= record
bad sparse realsize field
cannot open the destination directory: %s
chdir %s: %s
chmod %s: %s
dup: %s
empty link target
empty name
ftruncate %s: %s
header payload of %llu bytes does not fit in memory
link %s -> %s: %s
mkdir %s: %s
mkfifo %s: %s
out of memory
read: %s
sparse extent at %llu overflows
sparse map of more than %u extents
symlink %s: %s
truncated GNU sparse 1.0 map
unexpected end of archive
unexpected end of archive in a sparse map
write: %s
DIAGUNREACHED
LC_ALL=C sort >"$TMP/diag.want-generic" <<'DIAGGENERIC'
%s: %s
DIAGGENERIC
for dw in reached unreached generic; do
	extra=$(LC_ALL=C comm -13 "$TMP/diag.want-$dw" "$TMP/diag.$dw" | tr '\n' ';')
	gone=$(LC_ALL=C comm -23 "$TMP/diag.want-$dw" "$TMP/diag.$dw" | tr '\n' ';')
	[ "$diag_read" = 1 ] || extra="the catalogue could not be read out of tarx.c"
	case $dw in
	reached)   n="the messages this run provokes are exactly the ones listed";;
	unreached) n="the messages nothing here reaches are exactly the ones listed";;
	generic)   n="only '%s: %s' is indistinguishable in the output";;
	esac
	if [ -z "$extra" ] && [ -z "$gone" ]; then
		ok "$n"
	else
		no "$n (now $dw: $extra; no longer: $gone)"
	fi
done

# The count, against a literal written here.  An assertion that stops running
# is not a failure, it is an absence: derx broke its own t/run.sh twenty ways
# and ten of them left it reporting the full green count.  Keep this in step
# with the README in the same commit that moves either.
#
# A run that is already red can fail this as well.  The `oracle` helper and
# the "archive was never built" branch report and skip, which changes the
# total, and that is the right way round: a short run is a red run.
want=313
[ "$BIG_RAN" = 1 ] || want=$((want - 6))
# The syscall-level check needs strace, which is an instrument rather than an
# oracle, so a machine without it loses that one check and says so.
[ "$STRACE_RAN" = 1 ] || want=$((want - 1))
# Section 9 holds four counted checks and the rest of its verdict is a direct
# exit.  This subtracted two for three of them before the third moved.  The
# child run that reaches it is always red for other reasons, so the arithmetic
# was never seen to be wrong; `TARX_SELFTEST=1 t/run.sh` against the real GNU
# tar is the only green path through here and it reported "got 171 want 172".
[ "${TARX_SELFTEST:-0}" = 1 ] && want=$((want - 4))
eq "the suite ran all $want of the checks it has" "$((pass + fail + 1))" "$want"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
