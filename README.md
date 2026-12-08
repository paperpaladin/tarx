# tarx

A tar archive reader and writer in one file of C11, ustar plus the pax and
base-256 extensions needed for long paths and huge files, checked against GNU
tar in both directions, and hardened to refuse any member that would be written
outside the destination.

```
tarx -c|-t|-x [-v] [-f ARCHIVE] [-C DIR] [--strip-components=N] [PATH...]
```

```sh
make
./tarx -cvf src.tar src          # create
./tarx -tvf src.tar              # list, long form
./tarx -xf src.tar -C /tmp/out   # extract
./tarx -cf - src | gzip > src.tgz   # pipes: -f - is stdin/stdout
```

## Why this exists

tar is the only archive format you cannot avoid, and it is far simpler than its
reputation: a 512-byte header of ASCII octal fields, the file's bytes padded to
512, repeat, two zero blocks at the end. The complexity is entirely in three
places that are easy to get *almost* right:

* the checksum, the unsigned sum of all 512 header bytes *with the
  checksum field itself counted as eight ASCII spaces*. It has to be, since you
  cannot include a value in the sum you are computing to produce it;
* the `prefix`/`name` split, which lets a 255-byte path into a format whose
  name field is 100 bytes, but only if there is a `/` in exactly the right
  window, and pax extended headers, which exist because often there is not;
* base-256 numeric fields, which are how a size above 8 GiB fits in twelve
  bytes that were specified as octal ASCII.

The second reason is the extractor. `tar -x` is the textbook path-traversal
sink, and "it extracted my files" is not evidence that it is safe. Writing one
from scratch forces you to confront every way a member can aim outside the
destination, including the ones that have no `..` in them anywhere.

## The oracle

GNU tar 1.35 is the authority: if tarx and tar disagree, tarx is wrong, because
tar *is* the format. The harness drives both directions.

tarx writes, GNU tar reads. `tarx -c` on a tree containing nested
directories, a symlink, a relative symlink, a dangling symlink, a symlink whose
*target* is 121 bytes (so it needs pax `linkpath=`), a hard link, an empty file,
a mode-0700 file, a mode-0400 file, a setuid file, filenames containing a space
and non-ASCII UTF-8, a binary file full of NUL and 0xFF bytes, a 150-byte path
that *can* be ustar-split and a 150-byte path that cannot. Then `tar -tvf` must list every member, `tar -xf` must extract it, and
`diff -r --no-dereference` must report nothing, with `stat` and `readlink`
checked explicitly on top, because `diff` does not compare modes and, without
`--no-dereference`, does not compare symlinks either.

Reporting nothing is also what `diff -r` does over two empty directories, and
that was the hole under all seven of these comparisons. Replacing
`build_tree`'s fixture with a bare `mkdir -p` left every one of them green:
tarx to GNU, GNU to tarx in each of the four formats, tarx to tarx, and the
triple hop. The strongest claim in the project was true of nothing. Both
sides are counted before being diffed now, and the fixture's member count is
asserted against 40, since `build_tree` runs three `python3` steps and a tree
that came out *short* rather than empty would still have diffed clean over
what was left.

The `-tv` listing is diffed whole, not sampled. That is new, and it found
three wrong columns. GNU tar puts user/group and size in one field whose
width is a running maximum over the listing: it starts at 19, widens when a
long owner name or a large size needs more room, and never narrows again, so
a 51-byte owner on line two moves lines three and four and leaves line one
where it was. tarx used a constant 11 and therefore agreed with GNU on no
line at all. An empty `uname` or `gname` field means the writer had no name
for the id and GNU lists the number; tarx printed nothing, losing the only
ownership information the header carried. And a device member lists
`major,minor` where the size would go; tarx listed 0. Fourteen listings are
compared byte for byte now, including two under time zones on either side of
the date line, and a hand-written archive holding the wide, nameless and
device cases that the fixture tree cannot.

A name is quoted before it is listed, and tarx printed the bytes. GNU tar
runs a member name and a link target through its escape quoting first: a byte
that is not a printable character in the current locale comes out as three
octal digits after a backslash, a backslash doubles, and seven control bytes
get their C escape letters. So a member called `nl<newline>x` produced two
listing lines out of tarx and one out of tar, and every high byte differed.
Which bytes need quoting is the locale's answer and not a constant, which is
why tarx now sets `LC_CTYPE` from the environment and asks `mbrtowc` and
`iswprint` rather than `isprint`: a valid UTF-8 character is passed through
whole under a UTF-8 locale and escaped byte by byte under `C`, and tar does
both. The fixture tree's own non-ASCII member is the case: under `LC_ALL=C`
GNU tar lists `tree/\\303\\274...ode.txt` where tarx listed the raw bytes.
The check is a hand-written archive with one member per byte value, all 255
of them, diffed whole in the ambient locale and again under `C`, plus the
plain `-t` listing, which is a second `printf` and was equally raw. Reverting
the quoting turns four of those red.

Twenty-four listings are compared byte for byte now (counted from a run, not
from the call sites: five of them are inside the sparse loop), including two
under time zones on either side of the date line.

`--strip-components=N`. GNU tar is the oracle for the names here and not
only for the trees, which turned out to matter: two plausible readings of the
flag each agreed with tar on some of eight member names at three depths and
not on the rest. The rule is one pass per component, each skipping leading
slashes and then cutting after the next one. So the result can *begin* with a
slash: `x//y/z` at depth 1 is `/y/z` and `d//e` is `/e`, an absolute path out
of a relative member name, and GNU tar 1.35 extracts it. An archive holding
`d/` in front of an absolute path, unpacked with `--strip-components=1` into
an empty directory, writes the file at that absolute path, outside the
destination. The suite proves that from both sides: the oracle escaping its
own destination, and tarx refusing the same member and writing nothing. tarx
counts slashes the way tar counts them, so it agrees about every name, and
then runs the traversal check again on the stripped result. Removing that
second check makes tarx write the file outside the destination, and the check
says which file. Five depths over the fixture tree are diffed against GNU
tar's own extraction, the hard-link inode is compared at depth 1 (a hard
link's target is a member name and is stripped with it, a symlink's target is
a path and is not), and the listing is unaffected by the flag, as it is in
GNU tar.

GNU tar writes, tarx reads. The same tree through `--format=gnu`,
`--format=oldgnu`, `--format=posix` and `--format=ustar`, each extracted by
`tarx -x` and compared the same way. This is what proves tarx reads *both*
long-name conventions: `posix` delivers the 150-byte path in a pax `path=`
record, `gnu` and `oldgnu` deliver it in an `L` member.

Round trips. `tarx -> tarx`, and the three-hop `tarx -> GNU tar -> tarx`.

Byte-level assertions. `diff -r` passing proves the two agree. It does not
prove the encoding is *right*. Emitting a pax header for every long path would
pass every test above. So a reader walks the raw 512-byte blocks of the archive
tarx produced and asserts that the splittable path went into `prefix`+`name`
with no pax header, that the unsplittable one produced a `path=` record, that
the long symlink produced a `linkpath=` record, and that the file ends in
exactly two zero blocks and no more.

8 GiB. A 9 GiB (`truncate -s 9G`) member, piped so neither side needs 9 GiB
of archive on disk: `tarx -cf - | tar -tvf -` must report 9663676416, and
`tar -cf - | tarx -tvf -` must too, and `tarx -cf - | tarx -xf -` must produce a
file `cmp` calls identical. If there is not room for it the harness says so
and skips, instead of passing quietly.

The skip used to be decided by whether `truncate -s 9G` succeeded, and that
is the wrong question: `truncate` makes a sparse file, so it succeeds on a
filesystem nowhere near large enough. The extracted copy is 9 GiB of literal
zeros, because tarx has no hole detection on the write side, so it needs the
space for real. A fresh clone run on a 7.7 GiB `/tmp` reported three
failures where the paragraph above promised a skip. The guard reads the free
space from `stat -f` now, and the same clone runs 307 checks and prints which
six it left out and why.

### What a fresh clone gets

All of it. `git clone` into an empty directory with no sibling repositories,
`make && make test`: 313 passed, 0 failed, in 85 seconds. The corpus is not
on this machine, it is built by the suite: `build_tree` makes the 40-member
fixture, `mkevil.py` writes the fifteen hostile archives, and the sparse,
malformed and numeric-field archives come from `python3` heredocs in
`t/run.sh`. Nothing is read from `../`, nothing is downloaded, and no fixture
is committed.

Nothing reads a fixture out of a directory, either, which is the other half
of the same question: a corpus the builder has stopped writing is one a
sweep over a directory still finds, from the last run or from another
machine. All six places in `t/run.sh` that ask the filesystem for a set or a
count were read for this. `samedir` counts both sides and fails on an empty
one, which is the defect it was written for; the fixture's member count is
pinned to the literal 40 and `find tree | sort` is only ever compared against
GNU tar's listing of the archive built from that same tree; the hostile
archive names come from `mkevil.py`'s stdout rather than from `ls`, are
counted against 15, and a name whose archive is missing is a counted failure
rather than a loop that goes round fewer times; and the two escape detectors
read directories by design and have a positive control that plants a stray
file and the payload and requires both to report them. The scratch directory
carries the pid and is removed on the way out, so there is nothing for a
later run to find.

What the clone needs from outside is GNU tar, which it refuses to run
without; `python3`, which it does not check for and would fail noisily on;
and 10 GiB of free space under `t/`, which it checks and skips loudly. The
same clone placed on the 7.7 GiB `/tmp` instead reports 307 passed, 0 failed
and one `skip big-file (base-256) tests` line naming the shortfall.

The pax `size=` record. `--format=posix` does not use the base-256 field at
all: for a member over 8 GiB it writes a `size=` record and leaves the fixed
field zero. tarx ignored every pax keyword but `path`, `linkpath` and the
`GNU.sparse.*` family, so it listed a 9 GiB posix member as 0 bytes and then
read its data as header blocks. Both 9 GiB legs of the suite used the default
`gnu` format, which is why nothing saw it. `size=` is read now, and so are
`mtime=`, `uid=`, `gid=`, `uname=` and `gname=`, each with its own
divergence recorded below. The case is checked twice, once against GNU's
own posix archive of the 9 GiB member through a pipe, and once against a
hand-written archive whose fixed field says 0 and whose record says 12, with
a third member after it so a reader that ignores the record has somewhere
wrong to go. GNU tar will not emit `size=` for a small member, so that one
has to be built by hand; GNU tar still reads it, and is the oracle for both
the listing and the extracted bytes.

The pax `mtime=` record, which is the same thing one field over. The fixed
mtime field is 11 octal digits, so it stops at 8589934591, about the year
2242, and it cannot carry a sign. Outside that range `--format=posix` writes
an `mtime=` record and zeroes the fixed field, so ignoring the keyword was
not dropping a fraction, it read 4505-02-05 and 1969-12-20 as 1970-01-01, in
the listing and in what extraction set on disk. Both are checked against
GNU's listing of its own archive and against GNU's own extraction of it, and
the fixture is measured first: a filesystem is free to clamp a far-future
mtime to its own maximum (ext4 stops in 2446), and a value that lands back
inside the fixed field's range means GNU tar writes no record at all and the
comparison is two identical listings proving nothing. The archive is also
read block by block to confirm the records are there and the fixed fields are
zero, for the same reason the sparse legs check which encoding they got.

The fraction is still dropped, which is the documented non-goal, and that is
a loss of precision rather than of the value. It is not untested: the
`--format=posix` legs of the fixture and all three pax sparse legs carry
`mtime=` records with nanoseconds in them, and refusing the fraction instead
of truncating it turns six of those checks red.

A malformed record is a refusal, not a reason to die before saying anything.
GNU tar prints `Malformed extended header: invalid mtime=notanumber`, exits 2
and still lists the member from the fixed field; out of range gets its own
message and the same treatment. tarx warns, exits 1 and lists the same bytes,
and a hand-written archive holding one of each pins both halves.

The pax `uid=` and `gid=` records. The fixed fields are 7 octal digits, so
they stop at 2097151; above that `--format=posix` writes records and zeroes
the fields, and since no such user exists it leaves `uname`/`gname` empty as
well. An empty `uname` is the case where GNU tar lists the number, so the
record is then the only ownership information in the archive, and tarx listed
`0/0` where GNU tar listed `3000000/4000000`. These two keywords reach
nothing but the listing: tarx never chowns, which is a stated non-goal.

GNU tar's accepted range is 0..4294967295, its own `uid_t`, and a value
outside it, or not a number, is reported and the fixed field used instead.
tarx does the same, and each bad form is a separate archive. They were one
archive with three members first, and a mutant survived that: two of the
three records still warned, so the exit status was still nonzero, and the
third member listed the same value either way, so the diff agreed too. One
question per archive kills it. `5000000000` is in there because it is the
only form the upper bound catches on its own, twenty nines being refused one
step earlier when `strtoll` overflows.

The pax `uname=` and `gname=` records. The fixed fields are 32 bytes; GNU
tar truncates a longer owner name to 31 bytes and a NUL and writes the whole
name in a record, then lists the record. tarx listed 31 bytes of a 40-byte
owner. The archive is read back to confirm the fixed field holds the
truncated name and the record holds the full one, so the record really is the
only place the name exists.

Two edge cases came out of probing GNU tar rather than out of reading pax. An
EMPTY `uname=` record beside a fixed field that IS set: GNU tar ignores the
field and lists the uid, so an empty record means "no name" and not "the
empty string", and tarx printed nothing at all where the owner goes. And a
record beside an empty field, where the name has to win over the uid the
empty field would otherwise produce. Reverting the record-wins rule turns
three listings red, and removing the empty-name fallback turns seven.

How big a header payload may be, which was a number tarx had invented. A pax
header, and a GNU `L`/`K` name with it, was capped at 1 MiB and anything above
it died with "header payload of N bytes is implausible". GNU tar has no such
cap and lists a 256 MiB `path=` record without a word, measured, so the cap
was a refusal with nothing behind it in exactly the direction that matters.
The slack is the reason nothing saw it: the largest pax payload the rest of
the suite builds is a few hundred bytes, so every setting from 768 up to the
1048576 it was at left all 269 checks green, and 640 turns 8 of them red. A
million values, one behaviour. What refuses an implausible payload now is the
allocation failing or the archive ending early, both of which are clean
deaths with a message, and the overflow guard on a record's own length digits
stays, since a length longer than the payload is malformed regardless. Two
hand-written 1.5 MiB cases, a `path=` record and an `L` name: both must be
listed byte for byte against GNU tar's listing, and both must be refused on
extraction with nothing written, since 1.5 MiB is also longer than any
filesystem's `PATH_MAX` and GNU tar says "File name too long" per member.
Putting the cap back turns the two listing checks red and leaves the two
extraction checks green, which is the right way round: the refusal was never
visible in what tar refuses, only in what it reads.

Sparse members. GNU tar has written four sparse encodings over the years
and the installed 1.35 can still produce all four, so the suite drives all
four: the old typeflag `S` header with its continuation-block chain
(`--format=gnu` and `--format=oldgnu`), and pax `GNU.sparse.*` versions 0.0,
0.1 and 1.0 (`--format=posix --sparse-version=`). None is refused.

`--sparse-version=` is only honoured by `--format=posix`. `gnu` and `oldgnu`
write the old `S` header whatever version you ask for, so the suite first
reads the raw blocks back and asserts which encoding is actually in the
archive; without that, five legs would have been testing one format and
reporting five passes.

That lesson was learned in the sparse section and never applied to the
format legs beside it, which is a required-construct list absent entirely: a
tar that ignored `--format` would have three legs reporting 36 passes about
one archive shape and nothing here could have said so. Each leg now reads
its archive's raw blocks and asserts what makes it that format: the magic
field, whether an `L` member is present, whether an `x` header is, and
whether any member uses the `prefix` split. `gnu` and `oldgnu` share a magic
and both carry `L` members, so neither is identified by its own constructs,
and what separates those two legs is that the archives are not the same
bytes: they differ at byte 1636 of this fixture's archive, where `oldgnu`
fills the atime and ctime fields `gnu` leaves empty. One of the four
expectations was not what I had assumed and was written from the
measurement: `--format=posix` puts a long name in a pax record and does not
use the `prefix` split at all, so `prefix=0` there against `prefix=1` in the
`ustar` leg.

The fixture is built to make the holes matter: a hole at offset 0, six more
in the middle, a hole at the very end (the classic off-by-one, since only the
final `ftruncate` puts that one back), and eight data extents, which is more
than the four an `S` header holds and so forces the continuation chain. A
second fixture is nothing but hole, and a third is dense. Three separate
assertions per member: `cmp` against the original, which catches a hole in
the wrong *place* because the bytes move; the apparent size, which catches a
lost trailing hole; and `stat -c %b` against what GNU TAR'S OWN EXTRACTION of
the same archive allocated, which catches writing the holes out as real zero
blocks. The last is compared to the oracle rather than to a number of our
own, because whether a gap becomes a hole is the filesystem's decision; an
extractor that produced a dense file of the right bytes would still be
correct, and would still pass.

Whether the fixture has any holes at all is a precondition, and it used to be
checked by comparing the allocated blocks against half the apparent size. The
fixture writes 4 MiB into 10 MiB, so that bound had a megabyte of room in it:
filling one of the eight holes gives 4.5 MiB and passes, and so would holes
in entirely the wrong places. `SEEK_DATA` and `SEEK_HOLE` give the map, which
is what the rest of the section is about, and the eight extents are compared
against the eight the builder asked for. With one hole filled in, the bound
reports nothing and the map prints both lists.

That check's name used to carry the block count and the apparent size, and
since section 9 matches check names between runs, a filesystem allocating
differently would have renamed it and silently taken it off both of the name
lists there. It has no numbers in it now; they go in the failure message.

Every one of those fixtures comes out of GNU tar, which is what makes them a
reliable oracle and also what hid the next divergence: a sparse member has
two apparent sizes, and in an archive GNU tar wrote they are the same number.
One is declared in the header, as the `realsize` field of an `S` header or a
`GNU.sparse.size`/`realsize` record. The other is the end of the last extent
in the map, and GNU tar writes a zero-length extent there in every sparse
member it produces, which is the thing that puts a trailing hole back. GNU
tar extracts to the second and ignores the first. tarx `ftruncate`d to the
first, so a hand-written member with one 512-byte extent and a declared size
of 4096 came out 4096 bytes where GNU tar gives 512, in the old-GNU `S`
encoding, in pax 0.1 and in pax 1.0 alike. Six hand-written archives now
cover it, three pairs with and without the marker, because the other half of
the rule is that the marker counts: taking the end from the data extents
alone turns the three marker cases red, and the 21 existing checks over GNU
tar's own archives with it. The declared size is still what both readers
print in a `-tv` listing, and is still what an extent may not run past.

Where the map *ends* was the same question in reverse, and the same fixtures
hid it. A map slot whose `numbytes` field begins with a NUL is the end of the
map for GNU tar, which then reads nothing further, not even the offset in
that same slot. tarx parsed all four header slots and all 21 slots of every
continuation block, so anything in the padding that is not a number made it
refuse the member. Measured by sweeping the 1024 bytes of a real `S` header
and its continuation block one at a time: GNU tar reads 38 of those bytes
mutated and tarx refused all 38. A `numbytes` field of ASCII zeros is a
different thing and must not end anything, since that is the marker above,
and a garbage `numbytes` is a third: GNU tar calls it an invalid sparse
member and refuses, which is the control for the other two. Two more
consequences, both measured against tar rather than reasoned about: a valid
extent sitting past the terminator is ignored, so a reader that collects it
writes a longer file with bytes at offsets GNU tar leaves empty; and a header
whose map ends early while `isextended` says a block follows is refused by
both, because GNU tar does not consume that block, reads it as a header and
exits 2. Five more hand-written archives, each against GNU tar's verdict,
listing and extraction.

That rule also moved two of the three malformed sparse archives, which had
asked only for a clean nonzero exit from tarx and nothing of the oracle.
`sp_trunc` promises a continuation block and ends instead: GNU tar stops at
the terminator in the header, never looks for the block, lists a 1 MiB member
and extracts an empty file, exit 0. tarx followed the chain off the end of
the archive and exited 2, so the suite had been asserting a refusal GNU tar
does not make; it is an agreement now, with the trees compared.
`sp_overclaim` is the opposite and stays a divergence: its map claims 64 KiB
where the member stores 512 bytes, and GNU tar reads the 64 KiB, which is
127 blocks of whatever follows the member, exit 0 and no diagnostic. tarx
refuses, because the declared size is the only thing in an archive that says
where a member's data stops. Both halves of that are asserted, GNU tar's
acceptance included, so if tar ever stops doing it the check goes red instead
of turning into an agreement nobody noticed.

What the interop test caught. Eight real things, all of them invisible to
a tarx-only round trip:

1. tarx was honouring setuid/setgid/sticky bits from an untrusted archive.
   `tarx -c` and GNU tar wrote byte-identical mode fields (`0004755`), but GNU
   tar extracted the file as `0755` and tarx extracted it as `04755`. GNU is
   right. Plain `tar -x` deliberately drops those bits unless you are root or
   pass `-p`, because an archive should not be able to hand an unprivileged user
   a setuid file they did not ask for. tarx now drops them the same way, and the
   harness asserts both halves, that the extracted bit is gone, *and* that
   `tar -xpf` on our archive still recovers `4755`, proving we stored it rather
   than dropped it on the way in.
2. The harness itself was lying about symlinks. `diff -r` follows symbolic
   links, so the original `diff -r tree out` compared what each link *pointed
   at*, not the link. It would have passed an extractor that got every
   target wrong, and it aborted outright on a dangling link. `diff -r
   --no-dereference` plus an explicit `readlink` per link turned three vacuous
   passes into real ones.
3. tarx was widening the apparent size of a sparse member to fit its map.
   A hand-written `S` header that declares a 0-byte file and then a 512-byte
   extent at offset 0 was extracted by tarx as a 512-byte file. GNU tar calls
   that archive an `invalid sparse archive member` and exits 2, which is
   right: letting the extent list override the declared size is letting a
   hostile archive decide how large a file we create. tarx refuses it now,
   and the harness asserts both halves, that tarx exits nonzero *and* that
   GNU tar rejects the same archive, so the refusal is not one we invented.
   The bug was found by mutation testing: deleting the widening changed
   nothing in the suite, which is what sent me to ask the oracle what the
   widening was for.
4. tarx refused archives GNU tar reads, over the slack bytes in a
   numeric field. A ustar numeric field is octal digits ended by a NUL or a
   space, and what follows that terminator is unspecified. `get_num` required
   every remaining byte to be NUL or space too; GNU tar stops at the
   terminator and never looks further. So a checksum field of six digits, a
   NUL and one junk byte was a dead archive to tarx and an ordinary one to
   GNU tar. Found by the mutation sweep once it started comparing verdicts
   instead of only checking for a crash: mutant 778 of the 1000 changes one
   byte, offset 155, which is the last byte of the checksum field and sits
   past the NUL that ends it.

   The same probe found the opposite divergence in the same function. A field
   of nothing but spaces was read as zero, with a comment saying an entirely
   blank field means zero. GNU tar refuses it, one message per field
   ("Blanks in header where numeric off_t value expected"), for all five of
   mode, uid, gid, size and mtime. tarx accepted all five. It refuses them
   now, by a separate `blank_field` test rather than inside `get_num`,
   because mode and mtime deliberately fall back to a default when `get_num`
   fails and have to keep doing so: a pre-epoch mtime arrives as a negative
   base-256 field that GNU tar reads and tarx does not, so turning that into
   a refusal would be a new divergence in the direction that matters more.

   Both are pinned by a table of field forms whose expected answer is
   whatever GNU tar does with it. The table has to hold both outcomes, and
   the way it used to assert that was `accepted >= 8 and refused >= 6`: a
   count over a bound, with 23 against 8 and 13 against 6 of slack in it.
   Which form GNU tar refuses is written down per form now, and the two are
   not interchangeable. Editing one form's size field so that it stops being
   the junk-terminator case and becomes an ordinary readable header is the
   defect the bound was there to catch, and it is invisible to it: with that
   edit planted the bound reports 216 passed, 0 failed, and the written-down
   list names both halves of the form it lost.

   It also inherited the mutation sweep's defect along with its idea. The
   verdict was the whole comparison, so the forms GNU tar READS went past
   with their listings discarded, and nothing in this table was ever
   extracted. The fix for that in the sweep did not travel the forty lines to
   here. Both are compared now, on every form GNU tar reads, and the count
   compared is asserted equal to the count read.

   The table is 36 forms rather than eighteen for the same reason. Every one
   declared a size of zero, so each form could only ask "did the field
   parse", never "did it parse to the right number": a reader that got the
   value wrong had no data behind the header to lose its place in. The
   eighteen are repeated with a declared size of 12 and a block of data after
   them, which is the shape the pax `size=` record was found by, and it moves
   one verdict, an all-NUL size field reading as 0 being right in the first
   table and a desynchronised stream in the second. 23 of the 36 are read by
   GNU tar, and all 23 listings and all 23 extracted trees are identical.
   Nothing was found in that direction, which is a measured negative; the
   legs are not decorations, since an extraction that drops the last byte of
   a member makes the new one name the three forms it saw it on.

5. The suite could not tell an agreeing oracle from a silent one.
   Pointed at a `tar` stub that printed nothing and exited 0, it reported 98
   passed, and 36 of those passes were claims about what GNU tar had done.
   Three read only tar's exit status, so "GNU tar -tvf accepts a tarx
   archive" was satisfied by a tar that listed nothing. The other 33 compared
   two `stat`, `readlink` or `-tv` outputs with `eq`, and a `stat` on a file
   that is not there prints nothing, so both sides were `""` and `eq` called
   that agreement. The worst of them was the sparse allocation check, the one
   thing in the suite deliberately compared against the oracle rather than
   against a constant: five formats times three fixtures, all fifteen passing
   on two empty strings. The status of the reference extraction that produced
   the right-hand side was never read. `same` now fails on an empty side,
   `oracle` reads the status of every GNU tar call run for its effect, and
   none of the 36 survives the stub. The stub is a case in the suite now: see
   below.

6. Strict ustar genuinely cannot hold the test tree. `tar --format=ustar`
   refuses to dump both the unsplittable 150-byte name (`file name is too long
   (cannot be split); not dumped`) and the 121-byte symlink target (`link name
   is too long`). That is the oracle stating, in its own words, that the
   `prefix`/`name` split is not a general solution and pax is not optional, so
   the ustar leg of the suite runs against a fixture with those two members
   removed, and says why.

7. Two verdicts on truncated archives, found by asking what the four
   malformed cases were actually checking. They required a clean exit under
   128 and nothing else, which every verdict satisfies, so neither direction
   of a wrong answer could show up in them. With GNU tar's accept-or-reject
   added, tarx read a zero-byte file as an empty archive and exited 0 where
   GNU tar says `This does not look like a tar archive` and exits 2; and tarx
   died with `truncated header` on a short final block where GNU tar treats
   it as the end of the archive, lists the complete members and exits 0.
   GNU tar's rule turns out to be the `saw_any` distinction tarx already
   had: a partial block at offset 0 is not a tar archive, a partial block
   after a member it has already listed is the end of one. A truncated
   member's *data* is still fatal in both. Both are pinned by comparing the
   member lists as well as the verdicts, because comparing verdicts alone
   was itself vacuous for one case and the mute-oracle run said so: a stub
   that exits 0 accepts a truncated archive exactly as GNU tar does.
8. The sticky bit was missing from the `-tv` mode column. `mode_str` had a
   line for setuid and a line for setgid and none for the third of the three
   bits, so a mode-1700 directory listed as `drwx------` where GNU tar lists
   `drwx-----T`. It was invisible because the only member in the fixture tree
   carrying any of those bits is a setuid regular file, and every listing
   comparison in the suite is over that tree or over an archive derived from
   it. The three bits are each in the hand-written listing table now, in both
   of their forms, since the lower-case letter needs the matching execute bit
   present: the six members cost no new check and deleting the sticky line
   turns three red.

### FIFOs, and the bits a directory can carry

FIFOs are in the contract on both sides, tarx has had the code for both for
as long as it has had any, and until this week nothing in the suite ever
created one. No `mkfifo` anywhere, no typeflag `6` in any fixture, so the `p`
in a mode column had never been printed and `-c` had never been asked to
store a FIFO. They are not in the main fixture tree, because `diff -r
--no-dereference` will not compare two FIFOs (`is a fifo while file ... is a
fifo`, exit 1) and that would turn every `samedir` claim in here red, so
there is a second small tree holding a FIFO, a setgid directory and a sticky
one.

Nothing in tarx was wrong about the first two of those, which is a measured
result rather than an assumption: the bit-dropping rule goes through one
`safe_mode` that every typeflag's branch calls, so it reaches directories and
FIFOs as well as files. The one check on it had used a single mode-4755
regular file, which is zipc's defect, where a mode rule reached files and not
directories and the assertion listed only `find -type f`. The `-tv` listing
of that tree is what found the sticky bit above.

The modes are 2700 and 1700 rather than 2775 and 1777 on purpose. tarx does
not apply the umask and plain `tar -x` does, a divergence recorded further
down, so a mode with any group or other bit in it measures that divergence
instead of the thing meant: 1777 extracts as 0777 from tarx and 0755 from GNU
tar under the ordinary umask 022.

### The suite runs against a mute oracle, on purpose

`t/run.sh` re-runs the whole suite in a child process with `GNUTAR` pointed at
a four-line shell script that exits 0 and prints nothing, and requires every
check that reads the oracle to go red.

Which checks those are used to be decided by `grep -E 'GNU|oracle
sanity|sparse\['` over the names the real run had just passed. That is a
required list read off the subject's own output, and it exempted by
construction any check that rests on GNU tar without saying so in its name,
with nothing in the suite able to say how many of those there were. The other
81 names are written down in `t/run.sh` now and the stub run has to pass
exactly those and no others, which answers the question: none. Every one of
the 81 is an absence, an exit status, a fact about the fixture tree, or a
tarx-to-tarx round trip, and each sits beside a sibling that does read the
oracle and does go red. Adding a name to that list is a claim that the check
does not read the oracle, so it is worth reading the check first.

The set equality is also what makes the stub run prove it was a run. A stub
run that died on line one passes none of the 86 and is named for it, rather
than clearing a floor on how many failures it reported.

The rest of the child's verdict is a gate, not a check. It exits 3 on the
spot rather than counting a failure, because the child is this file run again
and the thing under test is the reporting path, which cannot report on
itself. Four one-line edits to `t/run.sh` each left the suite claiming a
full pass before the gate existed: `no()` not incrementing `fail`, the final
`[ "$fail" -eq 0 ]` replaced by `true`, `eq()` always taking the true branch,
and `same()` degraded back to `eq()`. All four leave the child green as well.
The first two make the child exit 0, which the gate reads directly. The other
two put names into the child's pass list that are not on that list, 22 of
them for `eq()` and 21 for `same()` when it held 75, and the gate prints them. The floor this
replaced was "the child reported at least 50 failures" against a measured
162, which is a count where the question is which checks went red. A fifth
edit, `ok()` not incrementing `pass`, needs no gate: the count check at the
end already reports 0 against 313.

The vacuity half of the gate has its own message, because it has a second
cause that has nothing to do with the reporting path: a `tarx` binary
replaced by `exit 0` trips it rather than the exit status, naming 20 checks
that pass in both the real run and the mute one because neither side of them
does anything. All 20 are `assert`s on an exit status, which is what they
are for and what their names say.

It named 31 when the sparse-map section was added, and the eleven extra were
a defect of mine in that section rather than a property of the subject. The
comparison was written as `"$(stat ...) $(md5sum ...)"` on each side, and for
a file that is not there both sides come out as a single space, which is not
empty, so `same`'s empty-side guard had nothing to fire on. One helper that
prints nothing at all when the file is missing fixes it, and the eleven names
leave the list. That is the thirty-three-checks-comparing-two-absences
defect this suite already carries a warning about, reintroduced in a new
section by someone who had read the warning, which is worth recording: the
gate found it in the same session, and nothing else would have.

### And with the 9 GiB cases skipped

The suite runs itself a third time with `TARX_SKIP_BIG=1`, and this one has
to come out GREEN. That is what separates a skip from a failure, and the
skipped path had never been checked by anything that runs here: the count
assertion subtracts 6 when the 9 GiB block is left out, and the only runs
that exercise that subtraction are `make test-asan` and a clone on a
filesystem with under 10 GiB free. This file had the same arithmetic wrong
once already, for section 9's own checks, and nobody saw it because every run
that reaches the bottom of a self-test is red for other reasons.

A check added inside the big block without bumping the 6 turns it red, and so
does deleting the subtraction. It costs three seconds: writing out 9 GiB is
what makes the full run take a third of its eighty-five.

### And against a mute subject

The paragraph above used to stop there, having predicted what a mute `tarx`
does to this suite without running it. Running it: 70 of the 198 checks passed
against a `tarx` replaced by `exit 0`, and 97 of the 313 do now. That is what the subject standing in
for its own oracle would look like if any of it were in here, so each was
read. None is a comparison of tarx with tarx. Every one is an absence, an
exit status, or a claim about GNU tar and the fixtures that does not involve
tarx at all: the 30 refusal checks for "nothing written beside the
destination" and "payload never written" are two absences by construction,
which is why they have a positive control that plants a stray file and the
payload and requires both detectors to report them; the four "exits cleanly,
no signal" cases are satisfied by every status under 128, which is why GNU
tar's verdict now sits beside them; the rest are `assert`s on an exit status
with a real comparison on the line below.

So the shape is absent, and the 93 names are written down in `t/run.sh`, with
the stub run having to satisfy exactly those. It was a ceiling, 76 at the
time it was replaced, with a floor of 100 failures beneath it, and a ceiling
cannot see a swap: planting a new check a do-nothing tarx satisfies (`assert
test -s` on an archive GNU tar wrote, which a mute tarx never touches) while
deleting one of the others leaves the count where it was and the ceiling
green, and the list names both sides of it.

Forty-five of the 93 are not on the mute-oracle list above, and the
difference is the useful part: they are the `(oracle sanity)` checks, which
ask what GNU tar put in a fixture and involve tarx nowhere, the `assert`s that
read only an exit status, and the two absence checks for the archives
`tar -P` built. Three are the malformed cases reading `rc=0` where the real
tarx reads `rc=2`, which is why the status is in the check's name.

Two more cheap guards against the harness going quiet. The total number of
checks is asserted against a literal in `t/run.sh`, because an assertion that
stops running is not a failure, it is an absence, and a shorter all-green run
reads the same as a complete one. And the number of hostile archives is
asserted against 15, so a case dropping out of the table in `mkevil.py` turns
red instead of making the loop go round fewer times. Both were watched:
deleting one `eq` reported 287 against 288, and removing `symdeep` from the
table reported 14 archives and 285 checks against 288, since that case
carries three of them, and both of the name lists in section 9 name it as
well. Those figures are from the run that made them, when the suite held 292
and the `TARX_SELFTEST=1` run that prints the line held 288, four fewer
because it skips section 9's own checks. The count has moved several times
since, so they are in the past tense: a record of a measurement rather than a
claim about today's number.

That count had an arithmetic bug for as long as it existed. It subtracts the
checks the recursion guard skips, and it subtracted two where three were
skipped. The only green path through that line is `TARX_SELFTEST=1 t/run.sh`
against the real GNU tar, which nothing runs, so it reported "got 171 want
172" to nobody.

With no GNU tar at all, `t/run.sh` exits 2 after three lines. It used to run
anyway and print 45 failures beside 68 passes, and not one of the 45 said
anything about tarx. GNU tar is the only oracle for nearly every fact here,
so a run without it is not a reduced run, and a missing oracle is a refusal
rather than a quiet skip or a wall of red. The check is on the version
string, not the exit status, because bsdtar answers to the name `tar` and has
neither `--format=oldgnu` nor `--sparse-version`, so it would produce the
same wall. That refusal is itself a case: the suite runs itself once more
with `GNUTAR` pointing at nothing and requires exit 2 and a handful of lines.

Both were watched red. Degrading `same` back to `eq` turns up 19 vacuous
passes by name, including all fifteen sparse allocation checks; making the
`-tvf` check read only tar's exit status again turns up that one.

### A right answer from a program that exited 1

Measured, and nothing to fix. `tarx` replaced by a wrapper that runs the real
binary, lets all of its output through, and then exits 1 turns 24 checks red,
so no comparison in here accepts an answer while ignoring the status of the
program that produced it. The checks that stay green under that wrapper are
the ones for which exit 1 is the right answer: the fifteen refusals and the
malformed-input cases, which require a nonzero status under 128.

The pipelines were read rather than assumed. Three set `pipefail`, because
the status of a pipeline is the status of its last command and `tarx -cf - |
tar -xf -` reports tar's 0 while tarx dies. The two 9 GiB pipelines do not,
and do not need to: they compare their stdout against the literal
`9663676416`, so a pipeline that produced nothing cannot pass. The remaining
pipelines end in `grep -q`, where the producer failing means the pattern is
not found.

### Which of tarx's refusals this suite provokes

Every check above picks an input and then reads what tarx said about it. The
question from the other end went unasked: of the messages tarx can print,
which does this suite ever reach? `tarx.c` holds 85 diagnostic call sites and
60 distinct messages. The first run of the new section answered it with 21
provoked by some check here, one that cannot be told apart in the output, and
38 that no check had ever printed.

Three of the 38 were usage errors, reachable by any invocation and reached by
none: `tarx -c` with no paths, `-c -t` together, and a
`--strip-components=abc`. All three now have a check, with GNU tar's refusal
beside tarx's so that tarx is not the only authority on what a usage error
is, and deleting the first of them makes tarx write an empty archive where
GNU tar refuses. 24 of the 60 are reached as this is written.

A second one is worth more than the three usage errors. `existing path is a
symlink` is the refusal for a DIRECTORY member whose own name is already a
symlink in the destination, and nothing here had provoked it: the three
pre-existing-symlink checks all put the symlink at a parent or an
intermediate component, where `open_parent` refuses it one message earlier.
Pointing an input at it and then asking GNU tar the same question gave the
opposite of the other three. GNU tar 1.35 does not follow this one. It
unlinks the symlink, makes a real directory with the archive's mode, and
writes the member's children inside the destination, exit 0, nothing outside,
the link's target untouched, measured for a symlink to a directory, to a file
and to nothing at all. So tarx refuses an archive its oracle extracts safely,
which is a false reject and not strictness in the safe direction. tarx
unlinks and replaces it now, as GNU tar does, which deleted that refusal from
the source: 84 call sites and 59 distinct messages.

The second refusal in `open_parent` was unreached for a duller reason: a
member whose parent component is a plain file, rather than a symlink, gets a
different message, and no archive here had one. The walk opens every parent
with `O_DIRECTORY|O_NOFOLLOW`, so both fail with `ENOTDIR` and the two
messages are the only thing separating an attack from an archive that cannot
be unpacked over this tree. An archive holding `a` as a regular file and then
`a/f` reaches it with no help from the destination, and GNU tar refuses that
member too (`a/f: Cannot open: Not a directory`, exit 2), leaving the same
tree. 25 of the 59 were reached at that point.

The third finding was losing data rather than refusing too much. The default
arm of the extraction switch covered two unrelated things, a device node that
tarx deliberately does not create and a typeflag nothing has a case for, and
warned and skipped for both with an exit status of 0. GNU tar reads an
unrecognised typeflag as a regular file, so a `Z` member that GNU tar
extracts went missing here under a status that said the extraction was
complete. Both halves now have a check against GNU tar's answer, the trees
diffed for the unknown flag and the statuses read for the device node.

Two of the four `unexpected end of archive` messages came next, both about an
archive that stops in the middle of something. The malformed table truncates
at a header and between members, which is why `truncated header` and `archive
ended in a partial block` were already reached, and it has nothing that stops
inside a member's data or inside a pax header's payload block. GNU tar
refuses both, `Unexpected EOF in archive` and exit 2, and so does tarx. What
differs is the residue: GNU tar writes the 512 bytes that did arrive and tarx
writes nothing, because it reads a whole chunk before writing any of it. Both
exit 2 on an archive that is corrupt, so that is recorded in the check rather
than fixed. 29 of the 60 are reached now, and the remaining 30 are in
`t/run.sh` with a line each: the syscall failures, which want a hostile
filesystem rather than an archive, and a dozen sparse-map shapes nothing
builds yet.

The catalogue is read out of `tarx.c` on every run rather than kept in a list
beside it: the format string of every `die()` and `warn_()`, every literal
reason handed to `refuse()`, and the reasons `path_unsafe()` and
`link_escapes()` return, which arrive at `refuse()` as a variable. A
conversion specification becomes `.*`, so `mkdir %s: %s` matches the line it
would print and nothing else. What a run provoked comes from a wrapper on
`$TARX` that appends every invocation's stderr to one log as well as passing
it through, because the checks read stderr where they care about it and
discard it everywhere else. That wrapper is what the measurement costs:
the suite runs tarx about 6700 times and a fork each to copy a message is
real money, so it uses shell builtins and no temporary-file cleanup, and the
two sweeps that account for 5000 of those invocations append to the log
themselves. 66 seconds before any of it, 120 with a `cat`-and-`rm` wrapper,
85 now.

It constrains the source in both directions. A message no input here reaches
has to be written down as one, so adding a refusal nothing provokes turns the
suite red; the reached list is matched exactly too, so deleting a message
instead of reaching it turns it red as well. Without the second half the
cheapest way to green is to delete the uncovered path. Watched red three
ways: deleting `warn_("data after a zero block, stopping")` left the other
290 checks of that run green and this one red, a reason returned behind a
condition no input can satisfy is named as newly unreached, and rewriting
`mkdir %s: %s` as `%s; %s` is reported as a second format that cannot be told
apart.

That last class is where the instrument stops. Ten of the 85 sites print
`%s: %s`, a path and `strerror()`, which matches any line tarx writes with a
colon in it, so it is listed on its own and nothing is claimed about which of
the ten ran.

Two holes in the instrument itself, one closed and one not. A `die()` or
`warn_()` whose format is not a literal cannot be read out of the source at
all, and the catalogue would simply be one message short with nothing to say
so, so the extractor exits with the call's line number instead of skipping
it. That guard fired the first time it ran, on `refuse(name, bad)`, whose
reason is a variable by design and is catalogued from the `return` statements
that produce it: the fix was to apply the guard to the two functions whose
format really is always a literal. What the misfire exposed is the hole worth
recording, because the run stayed green through it. `comm` against a file
that does not exist writes to stderr and prints no lines, so an extractor
that died left both sides of all three comparisons empty and all three
passed, having compared nothing. The only check that noticed was section 9's,
which saw a mute tarx satisfying two claims about its own output. The
extractor's status is read now and the three checks go red without it.

## Security

**An extractor must never write outside its destination, and `tarx` refuses,
not sanitises.** Silently rewriting `../../etc/passwd` into
`etc/passwd` means the file you were warned about lands somewhere you did not
expect, so every unsafe member gets a loud `REFUSING` line on stderr, is
skipped, and makes the process exit nonzero. Safe members in the same archive
still extract.

Five distinct checks, because there are five distinct attacks:

| attack | check |
| --- | --- |
| `/etc/cron.d/x`, absolute member path | reject any name starting with `/` |
| `../../escape`, `..` component | reject any path component equal to `..` |
| symlink `link` -> `/etc`, then a member under `link/` | reject absolute symlink targets |
| symlink `d/link` -> `../../escape` | walk the target from the link's own directory; reject if the depth ever goes below the extraction root |
| member `sub/up` is a legal symlink to `..`, then member `sub/up/escape`, **nothing suspicious in either name** | walk the member's parents with `openat(O_DIRECTORY\|O_NOFOLLOW)` from a fd on the destination, so a component that is a symlink cannot be traversed, and do every operation with an `*at` call relative to that fd |
| the same, but the symlink appears *while tarx is running*, between the check and the use | the fd names the inode, so there is nothing left to re-resolve; the deferred metadata pass re-walks the same way and refuses a directory that has become a symlink |

Those five forbid. Nothing required tarx to ACCEPT anything, and a refusal
needs an outside authority as much as an answer does: changing
`path_unsafe`'s test from a component equal to `..` to a component
containing one left the suite as it then was green, 212 passed with the
9 GiB cases skipped, and tarx
refusing `a..b`, `..x`, `x..` and `...`, all of which GNU tar extracts.
There is an archive of lookalike names now, hand-written because GNU tar
puts no `./` or doubled slash in an archive it writes: dots inside, before
and after a component, three dots, a leading `./`, a `.` component in the
middle, a doubled slash, a link target that climbs out of its own directory
and comes back, and a link target with a `..` that cancels out. GNU tar
extracts all of it, tarx has to produce the same tree and the same listing,
and the member count is checked as well as the status, since exiting 0
having written nothing also counts as not refusing.

tarx is still deliberately stricter than GNU tar about symlinks that leave
the destination: `tar -x` creates `link -> ../../escape` quite happily and
only declines to write *through* it, where tarx refuses the member. That is
the hard invariant and not an accident, but it is a divergence and it
belongs on the list.

It is wider than that, and the measurement is in the suite rather than in
this paragraph. GNU tar 1.35 declines to write through a symlink **the
archive itself planted**: given `sub/up -> ..` followed by `sub/up/escape` it
says `sub/up/escape: Cannot open: Not a directory` and exits 2. It does not
decline to write through a symlink that was **already in the destination**.
With `dest/link -> ../outside` on disk and an archive holding the single
member `link/escape`, `tar -xf` writes the payload to `outside/escape`,
outside the destination, exit 0 and no diagnostic; with `dest/a -> ../outside`
and the member `a/b/escape` it creates `outside/b/` on the way and writes
there, exit 0 again. Info-ZIP's `unzip` has the first half of that behaviour
and not the second, and the two were measured the same afternoon in different
repositories, which is why the archive-planted case is now checked here as
well: the distinction is the whole of it, and it is the kind of thing a
reader would assume either way round.

There is a fourth case and it goes the other way, which is why it had to be
measured rather than inferred from these three. When a symlink in the
destination is the name of a DIRECTORY member, GNU tar does not follow it: it
unlinks the link, makes a real directory with the archive's mode, and writes
the member's children inside the destination, exit 0, nothing outside, the
link's target untouched, measured for a link to a directory, to a file and to
nothing at all. tarx refused that member until the diagnostic catalogue
pointed an input at the refusal, so it was a false reject on an ordinary
archive, and tarx unlinks and replaces it now. Unlinking is not following:
the link goes, its target is untouched, and both calls are relative to the
parent fd. A symlink that reappears between them loses, because the second
`mkdirat` fails with `EEXIST` and the deferred metadata pass opens the
component with `O_NOFOLLOW` and refuses it. What distinguishes the four cases
is whether the archive names the link: at a parent or an intermediate
component it does not, so replacing it would be tarx deciding to, and that
stays refused.

tarx refuses the other three. Three checks hold GNU tar's answer, so if it
gains the protection they go red and this paragraph is what needs correcting;
two more hold tarx's refusal at an intermediate component, which is a
different code path from the parent (what walks through the link is the
`mkdir` of `a/b`, not the `open` of the file). Both of those were watched red
by changing one `lstat` to `stat` in `ensure_dirs`, which also turns the
archive-planted `via_symlink` case red: six failures in all, and nothing else
in the suite notices.

The checks run on the *final* name, after pax and GNU overrides are applied:
the easiest way to get this wrong is to validate `header.name` and then let a
pax `path=../escape` record replace it.

### The defect reproduced inside tarx

Every check above can tell a destination nobody is touching from one that is
being attacked. None of them can tell an `openat` walk that CANNOT be
redirected from one that merely has not been, because both answer the same way
on every archive this suite holds. So `make nofollow` compiles the descent in
`open_parent` without `O_NOFOLLOW`, which is GNU tar's own defect put inside
tarx, and requires the escape to happen: with `dest/a -> ../outside` on disk
and an archive holding `a/b/escape`, the planted build creates `outside/b/`
and writes the payload there, exit 0 and no diagnostic. The unplanted binary
has to refuse the same archive with nothing outside, which is the other half
and not decoration: "the file is not outside" is also what a tarx that does
nothing produces.

It is a prerequisite of `make test` for the reason `make overread` is one,
and it costs about a second. Defining the flag to `O_NOFOLLOW` so the plant
does nothing makes the gate print both halves and fail, which is the only
thing that distinguishes it from a decoration. With the planted build
installed as the suite's `tarx`, 8 checks go red: the four pre-existing
symlink ones, two of the `via_symlink` refusal's three, and the diagnostic
catalogue twice over, since `parent component is a symlink` is then reached
by nothing.

### Extraction is rooted at a directory fd

Every check above is about the destination as it was before tarx started. A
writer who can create files in the destination while tarx runs does not have
to beat it to the first check: an `lstat` of each component followed by an
`open` of the whole path is a statement about what the `lstat` saw, and the
path is resolved a second time at the open.

That window was not theoretical and needed no scheduler trick to show, which
is what made it worth converting the extraction path rather than reasoning
about it. The archive holds the directory `a` and then the member `a/f`, and
it arrives through a pipe, so the harness decides when the member's data turns
up: tarx has created `a`, checked it, opened `a/f` and is blocked waiting for
bytes. Replace `a` with a symlink to a directory outside the destination at
that moment, and the deferred `chmod` at the end of extraction follows it.
Measured, against the commit before the conversion: a directory outside the
destination went from mode 0777 to the archive's 0700, exit 0, nothing said.

So `-x` now opens the destination once, walks each member's parents with
`openat(..., O_DIRECTORY|O_NOFOLLOW)`, and does every operation as an `*at`
call relative to the fd it ends up with: `mkdirat`, `unlinkat`,
`openat(O_CREAT|O_EXCL|O_NOFOLLOW)`, `symlinkat`, `linkat`, `mkfifoat`,
`fchmod` and `futimens` on the open fd, `utimensat` with
`AT_SYMLINK_NOFOLLOW` where there is no fd to use. An fd names an inode, so
nothing swapped at a path afterwards can redirect an operation that is
already relative to it. The deferred directory pass re-walks the same way and
sets the mode and mtime on a fd it opened itself, and a directory that has
become a symlink since ends that walk with a refusal rather than a `chmod`
somewhere else. A hard link's target is resolved the same way with directory
creation turned off, since a target that is not there is an error and not a
reason to make directories for it.

Linux answers `O_DIRECTORY|O_NOFOLLOW` on a symlink to a directory with
`ENOTDIR` rather than `ELOOP`, so which of the two things is in the way is
read back with `fstatat` rather than inferred from the errno. Without that
the refusals for the symlink cases said "is not a directory", which is true
of a symlink only in the sense that matters to `openat`.

Two checks, and the second is the one that makes the first mean anything.
The pipe reproducer above must end in a refusal with the outside directory's
mode, mtime and contents all unchanged. And the syscalls of an ordinary
extraction are read back from outside with `strace`: not one path-based
mutating call (`chmod`, `mkdir`, `unlink`, `symlink`, `link`, `mkfifo`,
`utimes`) may appear, and every `*at` call that creates or changes something
must name a single component relative to a numeric directory fd rather than
`AT_FDCWD`. 61 such calls in the fixture tree's extraction, every one of them
relative to a fd. Adding a resolver and leaving the old calls beside it would
pass every behavioural check in the suite, because both answer the same way
on a destination nobody is touching, which is why the property is observed
rather than reported by tarx about itself. Against the previous commit's
binary the first check names the mode change and the second names
`chmod("tree/PPP...")` and an `openat` relative to `AT_FDCWD`.

`strace` is an instrument rather than an oracle, so a machine without it
loses that one check, prints two `skip` lines saying which, and subtracts it
from the expected count.

### The test that proves it

`t/run.sh` builds fifteen hostile archives and extracts each into a fresh
`jail/<case>/dest`. Headers are hand-written in Python (the checksum computed
over spaces, exactly as the format requires) because GNU tar will not emit most
of these, but two cases *are* built by GNU `tar -P`, and the harness first
asserts via `tar -tf` that the nasty path really is in there, so the oracle
vouches that the attack is genuine before we claim to have stopped it.

For every case three things are asserted: tarx exited nonzero with a `REFUSING`
message; `find jail/<case> -maxdepth 1 ! -name dest` is empty, i.e. nothing
appeared beside the destination, and `grep -rl` for the payload under
`jail/<case>` finds nothing, i.e. it was never written anywhere. A `/tmp`
canary path covers the absolute case from the far side. The cases are:

```
dotdot  dotdot_deep  absolute  abs_prefix   (prefix field holding "/tmp")
symabs  symesc  symdeep  hardesc
pax_dotdot  pax_abs      (malicious path smuggled in via a pax record)
gnu_dotdot                (...via a GNU 'L' long-name member)
via_symlink               (the two-member symlink-parent attack)
mixed                     (good, bad, good -- the good two must still land)
```

The last two of those three are a comparison of two absences, and until
recently nothing had shown either detector finding anything. Both are one
function now, called once against a jail with a stray file beside `dest` and
the payload planted inside it, which they must report. Pointing the payload
grep one directory lower, or the stray `find` at `-mindepth 9`, fails that
control and nothing else in the suite: the fifteen refusal cases stay green
under both. The payload string also had two copies, one in `mkevil.py` and
one in the shell that greps for it, which is one more than the number of
places that can decide whether an escape was detected; `mkevil.py` writes it
to a file now and the shell reads it from there.

Plus: a destination that *already* contains `link -> ../outside` must not be
written through, nor one that contains `a -> ../outside` when the member is
`a/b/escape` (GNU tar writes both of those outside the destination, measured,
and the section above says so); malformed input (truncated header, truncated mid-member,
4 KiB of `/dev/urandom`, empty file) must exit cleanly, never on a signal,
and reach GNU tar's accept-or-reject verdict, listing what GNU tar lists
when both accept;
three hand-written sparse archives whose maps lie (a continuation chain that
stops at EOF, a map claiming more data than the member stores, and one extent
running past the declared size) must reach GNU tar's verdict on each, with
nothing written past the stored bytes, and the one place that verdict is
deliberately not GNU tar's is asserted as the divergence it is; and 1000
mutations of a real archive (1 to 4 bytes each, not
one) are fed to the header parser, asserting no crash AND that GNU tar
reaches the same accept-or-reject verdict on each one, and where both read
it, lists the same bytes. Measured, so the figures are not guesses: 927 of
the 1000 are refused by both readers and 73 are read by both. Of the
refusals 919 change a byte of one of the archive's 42 member header blocks,
which breaks a checksum, and 8 change a byte of a trailing zero block, which
loses the end of the archive; of the 73 accepts, 64 land only in file data
and 7 in a trailing zero block, which GNU tar tolerates. (This said 940 and
60, measured against a fixture tree that has since grown two members.)

Which mutant goes which way is a property rather than a count, and that is
what the sweep asserts now. The two assertions used to be "more than 20
accepted" and "more than 500 rejected", 73 and 927 measured, which says
nothing about WHICH flips went where: a corpus whose flips had all landed in
file data satisfies both. Each mutant is classified by the block its changed
bytes fall in, and every mutant that really changes a byte of one of the 42
member header blocks has to be refused by both readers, every mutant whose
changes are all in member payload has to be read by both. The one exception
is written down: byte 155 of a header is the one past the NUL that ends the
checksum field, neither reader looks at it and it is not in the sum, so
changing it is readable, and changing its neighbour at 154 instead is refused
by both. That byte is mutant 778, the one that found `get_num`. Writing 154
in place of 155 makes the assertion name 778 and two others; the counts it
replaced report 216 passed, 0 failed with the same edit. A trailer block goes
both ways, 8 refused and 7 read, since GNU tar reads an archive whose second
zero block is dirty and refuses one whose first is, so that class is reported
and not asserted.

Those 73 were accepts nobody read. The verdict comparison asked only whether
both programs exited 0, so a mutant both of them list differently counted as
agreement, and two of the 73 did: a flipped byte inside a member name and
another inside a link target, where GNU tar prints an octal escape and tarx
printed the byte. That is the quoting divergence above, and it was found
here. All 73 listings are compared byte for byte now, an accept where either
side printed nothing is a failure rather than two empty strings compared, and
the number compared is asserted equal to the number accepted, since a
comparison that quietly stopped running for half the corpus would leave the
accept and reject counts satisfied.

Only the accepts had their listings read, and there are 927 refusals. Those
are where the two programs part company at a different LEVEL: GNU tar skips
to the next header, lists the members behind the bad one and exits 2 at the
end, where tarx stops at the bad header and exits 2 there. 910 of the 927
list fewer members out of tarx than out of GNU tar, and nothing in the suite
could see it, because a listing was only ever compared when both programs
accepted the archive. What is claimed about that direction now is the part
that can be: tarx's listing is a PREFIX of GNU tar's, never a different set
of members and never a longer one, over all 927 and over the exhaustive sweep
below as well. 17 are identical and 910 a strict prefix, measured. An empty
listing is a prefix of anything, so the control for both is a hand-written
archive of three good members, a header with one digit of its checksum
changed, and two more good members: GNU tar lists five and exits 2, and tarx
has to list exactly GNU tar's first three. Reversing either prefix test makes
it name the archives it saw.

A thousand flips covers 3.5 per cent of a 28 KiB archive, and with a fixed
seed it is the same 3.5 per cent however often it runs: the rest is not
sampled rarely, it is never sampled. Nine malformed pax framings sat in that
96.5 per cent while a thousand mutants went past them every run. The six
bytes of the record block that expose them were hit 0 times; the block as a
whole was hit 14. So there is a second corpus that is small enough to be
exhaustive: an archive of a pax extended header, its records, one ordinary
member and the two zero blocks, 3072 bytes, every one of them flipped once,
with the verdict and the whole listing compared on each. It is the sweep that
found the framing bug, and against the binary from the commit before the fix
it names block 1 bytes 0, 1, 2, 7 and 15. It stops after five divergences, so
the four child runs in section 9, where every mutant diverges by
construction, cost nothing instead of five seconds each.

The sweep also had no `-x` leg at all. Everything it drove was `-tvf`, so a
thousand corrupted headers reached the half of the program that prints and
none reached the half that writes files. Each of the 73 is extracted by both
programs now and the two trees compared with `diff -r --no-dereference`, with
both sides counted first, because a diff over two empty directories is clean
and that defect has already been found seven times in this repository. It
found nothing: 73 extractions, no divergence, which is a result and not a
reassurance. Nor is the leg a decoration, since dropping the last byte of
every extracted member makes it name the mutants it saw it on; but six other
legs catch that same plant, so what this one adds is the corpus rather than a
failure mode nothing else could reach. Asserting no crash alone was thin for a
corpus this size, and it is the verdict comparison that found the `get_num`
bug recorded above. The sparse three are
hand-written because the byte-flip fuzzer will essentially never produce an
`S` typeflag by chance, and the map is as attacker-controlled as a path is.

Both of those sweeps read one archive each, and asking which bytes is not the
same as asking which archive. The thousand flips go over tarx's own `gnu`
archive of the fixture tree, which holds no sparse member, no base-256 field
and no `L` header; the exhaustive one is six blocks of pax. So the old-GNU
`S` reader, the longest parser in the program, was reached by neither, and
that is where the two sparse divergences above were sitting. There is a third
corpus now: the two header blocks of a GNU-written `oldgnu` sparse archive of
a five-extent file, which needs a continuation block, 1024 bytes flipped one
at a time, with the verdict, the whole listing and, where both read it, the
extracted file's size, allocated blocks and bytes compared. 464 of the 1024
are read by both and 560 refused by both, and against the binary from before
the terminator fix it names block 1 bytes 48, 72, 84, 96 and 108, the first
bytes of the slots past the end of the map. The fixture is asserted to BE an
`S` header with `isextended` set, since a filesystem that gave the builder no
holes leaves GNU tar writing an ordinary dense member and the sweep then
covers what the other two already do.

What that sweep cannot see is the other half of the pair, and it is worth
saying so: every archive it mutates came out of GNU tar, so the end-of-map
marker always sits exactly at the declared apparent size, and the
`ftruncate`-to-the-declared-size bug stays invisible through all 1024 of
them. Reverting it leaves this check green and turns four hand-written cases
red. A sweep over the oracle's own output can only find the divergences the
oracle's own output distinguishes.

The same sweep was run over a GNU-written `L` long-name archive as well, 3072
bytes exhaustively, and found nothing. That is a result and it is also why it
is not in the suite: a negative sweep costs seven seconds every run for ever.

`make test-asan` sets
`TARX_SKIP_BIG=1`, so it runs 307 of the 313 under
`-fsanitize=address,undefined`, measured green at that count. The six it drops are the 9 GiB cases.
That is still the build that matters most, since every byte the parser
touches is attacker-controlled. (This said "the whole suite", contradicted
ninety lines below by the same README's own figure, which was also stale.) Valgrind is clean on
create, list and extract too.

For most of that time the UBSan half of it could not be heard. UBSan's
default is to print the finding and carry on, so the process exits 0, and
this suite reads what tarx prints on stdout and what it exits with. Measured
rather than argued: with a negative shift exponent planted in `get_num`, on
the header parse path, `make test-asan` reported 283 passed, 0 failed while
every run of tarx wrote `runtime error: shift exponent -8 is negative` to
stderr. The build asks for `-fno-sanitize-recover=all` now, and the same
plant turns that run loudly red, 40-odd checks of it. The clean tree passes
either way, which is exactly why the flag's absence was invisible.

Two checks hold it rather than this paragraph. One compiles a three-line
probe with a negative shift both ways and requires the recovering build to
exit 0 and the halting one not to, so the mechanism is a measurement in the
suite and not a claim here; the other requires the flag to be in the
Makefile. A grep on its own would be a weak check, and it is not on its own.

### A buffer larger than its data turns the sanitiser off

And ASan was deaf in a different way, which is the shape this collection has
now found two dozen times and had never looked for here. Both data paths
copied through `static char buf[1 << 16]`, and the create side read a symlink
target into `char tgt[PATH_MAX]`. A 6-byte member goes through 64 KiB of
buffer and a 10-byte link target into 4096 bytes, so a read one past the data
lands tens of thousands of bytes inside a live allocation and no sanitiser has
anything to say. Measured, not assumed: with a deliberate `buf[want]` read
planted in `extract_data`, the ASan build extracts the member, prints nothing
and exits 0.

Every data path is sized to its data now: `databuf()` allocates the lesser of
the member's size and 64 KiB, and the readlink buffer is the link's own length
plus its NUL, with no slack, so a target that grew between the `lstat` and
the `readlink` fills the buffer to its last byte and is caught instead of
being quietly truncated. `make overread` builds tarx with the planted read and
requires ASan to report a `heap-buffer-overflow` and exit 86, and it is a
prerequisite of `make test` because a target nobody runs rots. With the fixed
buffer put back, the same plant gives exit 0 and an empty stderr and the gate
says so. `detect_leaks` stays on in that run and tarx is measured not to leak,
so a leak cannot be mistaken for the planted read, which is how `rx`'s gate
passed having seen nothing.

The one 64 KiB buffer left is `skip_bytes`, which discards what it reads.
Nothing ever looks at those bytes, so there is no "past the data" there to be
blind to.

Sizing the buffer to the member also moved a figure in the suite that had
been right for the wrong reason. The `sp_overclaim` case, whose map claims
64 KiB where the member stores 512 bytes, had been asserted to extract to 0
bytes: with a 64 KiB buffer the first `want` was the whole claim, so the
guard fired before anything was written. The first pass is now the 512 bytes
the member really holds and the guard fires on the second, so the file is
512 bytes. The rule was always "nothing past the stored size", and the check
says that now rather than naming a constant that fell out of the buffer
size. GNU tar's own answer to that archive is 65536 bytes.

## make test

```
$ make test
cc -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter -D_FILE_OFFSET_BITS=64 -o tarx tarx.c
ok   overread: ASan reports the planted read past a 6-byte member
ok   tarx -c exits 0
ok   tarx -c is silent on stderr
ok   GNU tar -tvf accepts a tarx archive and names its members
ok   GNU tar sees every member tarx wrote
ok   GNU tar -xf extracts a tarx archive and the files are there
ok   tarx->GNU: diff -r byte-identical
ok   tarx->GNU: mode 0700 preserved
ok   tarx->GNU: mode 0400 preserved
ok   tarx->GNU: symlink target preserved
ok   tarx->GNU: relative symlink preserved
ok   tarx->GNU: dangling symlink preserved
ok   tarx->GNU: hard link shares an inode
ok   tarx->GNU: empty file is empty
ok   tarx->GNU: NUL-containing binary identical
ok   tarx->GNU: mtime preserved
ok   GNU(gnu)->tarx: list succeeds
ok   GNU(gnu)->tarx: list has 40 members
ok   GNU(gnu)->tarx: extract succeeds
ok   GNU(gnu)->tarx: diff -r byte-identical
ok   GNU(gnu)->tarx: mode 0700 preserved
ok   GNU(gnu)->tarx: symlink target preserved
ok   GNU(gnu)->tarx: hard link shares an inode
ok   GNU(gnu)->tarx: mtime preserved
ok   GNU(oldgnu)->tarx: list succeeds
...
ok   GNU tar writes a non-empty --format=ustar archive of the splittable tree
ok   GNU(ustar)->tarx: extract succeeds
ok   GNU(ustar)->tarx: diff -r byte-identical
ok   tarx->tarx round trip extracts
ok   tarx->tarx: diff -r byte-identical
ok   tarx->tarx: mode 0700 preserved
ok   tarx->tarx: symlink target preserved
ok   tarx->tarx: hard link shares an inode
ok   tarx->GNU->tarx triple hop extracts
ok   tarx->GNU->tarx: diff -r byte-identical
ok   setuid bit dropped on tarx extract (matches GNU default)
ok   setuid bit is not restored from an archive
ok   tarx stored the setuid bit verbatim (GNU -xp restores 4755)
ok   tarx->GNU: >100 byte symlink target preserved (pax linkpath)
ok   tarx->tarx: >100 byte symlink target preserved
ok   long paths use the right encodings
ok   archive ends with two 512-byte zero blocks
ok   tarx->GNU: GNU tar reads our base-256 9G size
ok   GNU->tarx: tarx reads GNU's base-256 9G size
ok   tarx round-trips a 9G member
ok   9G member extracts at full size
ok   9G member is byte-identical
ok   the sparse fixture's holes are where the builder put them
ok   GNU tar really wrote oldgnu (oracle sanity)
ok   sparse[oldgnu]: tarx -x succeeds
ok   sparse[oldgnu]: holes size and allocation match GNU's extract
ok   sparse[oldgnu]: holes is byte-identical to the original
ok   sparse[oldgnu]: allhole size and allocation match GNU's extract
...
ok   GNU tar really wrote pax1.0 (oracle sanity)
ok   sparse[pax1.0]: tarx -tv reports the apparent sizes
ok   sparse: GNU -> tarx -> GNU is byte-identical
ok   GNU tar -P really stored '../escape' (oracle sanity)
ok   GNU tar -P really stored an absolute path (oracle sanity)
ok   fifteen hostile archives, no more and no fewer
ok   refuse[abs_prefix]: nonzero exit and a REFUSING message
ok   refuse[abs_prefix]: nothing written beside the destination
ok   refuse[abs_prefix]: payload never written
ok   refuse[absolute]: nonzero exit and a REFUSING message
ok   refuse[absolute]: nothing written beside the destination
ok   refuse[absolute]: payload never written
ok   refuse[dotdot]: nonzero exit and a REFUSING message
ok   refuse[dotdot]: nothing written beside the destination
ok   refuse[dotdot]: payload never written
...
ok   refuse[via_symlink]: nonzero exit and a REFUSING message
ok   refuse[via_symlink]: nothing written beside the destination
ok   refuse[via_symlink]: payload never written
ok   refuse[gnu_dotdot_real]: nonzero exit and a REFUSING message
ok   refuse[gnu_dotdot_real]: nothing written beside the destination
ok   refuse[gnu_dotdot_real]: payload never written
ok   refuse[gnu_absolute_real]: nonzero exit and a REFUSING message
ok   refuse[gnu_absolute_real]: nothing written beside the destination
ok   refuse[gnu_absolute_real]: payload never written
ok   the absolute-path canary /tmp/tarx-should-never-write-this was never created
ok   mixed archive: safe member before the bad one extracted
ok   mixed archive: safe member after the bad one extracted
ok   pre-existing symlink in dest is not written through
ok   pre-existing symlink case still refuses loudly
ok   malformed[trunc_hdr]: exits cleanly (rc=2), no signal
ok   malformed[trunc_hdr]: reaches GNU tar's verdict and lists what it lists
ok   malformed[trunc_mid]: exits cleanly (rc=0), no signal
ok   malformed[trunc_mid]: reaches GNU tar's verdict and lists what it lists
ok   malformed[random]: exits cleanly (rc=2), no signal
ok   malformed[random]: reaches GNU tar's verdict and lists what it lists
ok   malformed[zero]: exits cleanly (rc=2), no signal
ok   malformed[zero]: reaches GNU tar's verdict and lists what it lists
ok   malformed[sp_trunc]: tarx reaches GNU tar's verdict (rc=0), no signal
ok   malformed[sp_trunc]: extracted tree matches GNU's
ok   malformed[sp_overclaim]: tarx refuses the map GNU tar reads past the member with (rc=2)
ok   malformed[sp_short]: tarx reaches GNU tar's verdict (rc=2), no signal
ok   malformed[sp_overclaim]: no data written past the stored size
ok   GNU tar also rejects sp_short (oracle sanity)
ok   1000 mutated archives: no crash, and GNU tar's verdict on every one
ok   numeric field forms: tarx reaches GNU tar's verdict, listing and extraction on every one
ok   the silent-oracle run passed exactly the checks that do not read the oracle
ok   with no GNU tar at all the suite refuses instead of reporting on nothing
ok   the suite ran all 313 of the checks it has

313 passed, 0 failed
```

(Elided with `...` for length. The full run prints 313 `ok` lines and takes
about 85 seconds, a third of it the 9 GiB member and most of the rest the
three mutation sweeps. `TARX_SKIP_BIG=1 t/run.sh` drops to 307 tests, and `make
test-asan` runs those 307
under `-fsanitize=address,undefined`.)

## Status

What works: ustar read and write; directories, regular files, symlinks
(including relative and dangling ones), hard links, FIFOs; mode bits and mtime;
paths over 100 bytes via both the `prefix`/`name` split and pax `path=`; link
targets over 100 bytes via pax `linkpath=`; sizes over 8 GiB via base-256;
reading pax `x`/`g` headers and GNU `L`/`K` members; reading the pax
`path=`, `linkpath=`, `size=`, `mtime=`, `uid=`, `gid=`, `uname=` and
`gname=` keywords; reading GNU sparse
members in all four encodings (old `S` plus pax 0.0, 0.1 and 1.0); the
two-zero-block terminator; `-f -` for pipes; `--strip-components=N` on
extract; the full traversal-refusal set above. Clean under
`-Wall -Wextra`, ASan, UBSan and Valgrind, with `make overread` proving the
sanitiser can still see a read one byte past a member's data and `make
nofollow` proving the descent's `O_NOFOLLOW` is what stops the escape.

What does not work, honestly:

* No compression. No `-z`/`-j`/`-J`. Pipe through `gzip`.
* No sparse-file support on the WRITE side. Sparse members are read, in all
  four encodings GNU tar 1.35 can write, and none is refused. But `tarx -c`
  has no hole detection at all, so a 9 GiB hole is still archived as 9 GiB of
  literal zeros, and a sparse member read out of a GNU archive and written
  back by tarx comes out dense. That is the next item in PLAN.md.
* A format-0.1 sparse map arrives in one pax record, and a pax header payload
  is buffered whole rather than streamed, so a map too large to allocate is
  refused rather than read. There is no longer a number in that sentence:
  the 1 MiB cap that used to be here is gone, because GNU tar has none and
  tarx was refusing archives GNU tar reads. `SP_MAX` still caps the extent
  count at a million, which is 16 MB of map.
* `SP_MAX` is a cap with slack in it and no check at its boundary. The
  sparse fixtures have 8 extents and 2; the cap is 1048576. Testing it
  honestly needs a well-formed map of a million extents, which is about
  15 MB of decimal text built on every run, and GNU tar's answer to a map
  that size has not been measured either. Said here rather than left as a
  number nobody has looked at.
* One sparse mutation survives and is left alone deliberately: keeping the
  zero-length entries in the map instead of dropping them. A zero-length
  extent makes the extractor seek and then write nothing, so the two versions
  produce identical bytes, identical sizes and identical allocation. Still
  measured after the end-of-map marker started deciding where the file ends,
  because that reads the marker's offset before the entry is dropped and not
  out of the extent list: 268 passed, 0 failed with the entries kept. It is
  equivalent, not untested.
* No xattrs, ACLs, SELinux labels or capabilities. Silently dropped.
* No ownership restore. We never `chown`, so everything lands owned by the
  extracting user. uid/gid/uname/gname *are* stored and shown by `-tv`.
* No device nodes created on extract. They are listed, with the
  `major,minor` pair GNU tar shows in place of a size, and then skipped:
  `mknod` needs root. The skip now counts: exit 1, as the contract says a
  skipped member does, where the arm that does it exited 0 and said the
  extraction was complete. GNU tar tries the `mknod` and exits 2.
* A typeflag nothing has a case for is read as a regular file, which is what
  GNU tar does and what POSIX says to do with a typeflag an implementation
  does not know. It was skipped with a warning and an exit status of 0, so
  the member went missing and nothing said so.
* A pax extended header whose RECORD FRAMING is malformed is reported and
  the archive exits nonzero, where tarx used to read nine such shapes
  silently: no length, a length out of range, no blank after the length, no
  equal sign, and no newline ending the record. The last was not only a
  verdict: tarx took the declared length on trust and dropped the byte it
  assumed was the newline, so a record saying 15 where its bytes run to 16
  listed `path=renamed` as `rename`. Records before the bad one stay applied,
  which is what GNU tar does with them, so the listing matches and only the
  status differs (tarx exits 1, GNU tar 2, and both are refusals).
* Pax keywords: `path`, `linkpath`, `size`, `mtime`, `uid`, `gid`,
  `uname`, `gname` and the `GNU.sparse.*` family are read. `atime`, `ctime`,
  `charset`, `comment`, `SCHILY.*` and `LIBARCHIVE.*` are ignored, as is any
  keyword this list does not name, which is what pax says to do with an
  unknown one. GNU tar does not restore `atime` either without
  `--atime-preserve`, so the loss there is `SCHILY.xattr.*`, which is the
  xattr item in PLAN.md. The six that are read all used to be in the ignored
  list, and three of them lost the value rather than some detail of it,
  because `--format=posix` zeroes the fixed field when it writes the
  record.
* Permission-bit policy diverges from GNU tar in one direction. Like plain
  `tar -x`, tarx drops setuid/setgid/sticky bits unless it is running as root
  (the archive still *stores* them, so `tar -xp` recovers them). Unlike plain
  `tar -x`, tarx does not apply the umask to the remaining 0777 bits, so a
  mode-0666 member extracts as 0666 where GNU tar would give 0644, tarx behaves
  like `tar -xp` there. There is no `-p` flag to choose.
* No sub-second mtime: a pax `mtime=` record with a fraction is read and
  the fraction dropped. On the write side a pre-epoch mtime is clamped to 0
  rather than encoded in negative base-256, and a pre-epoch mtime in a fixed
  field is read as 0 for the same reason; one arriving in a pax record is
  read correctly.
* No resynchronisation after a bad header. GNU tar says `Skipping to next
  header`, carries on, lists the members behind the corrupt one and exits 2
  at the end; tarx stops at the bad header and exits 2 there. Both refuse the
  archive, so no interop claim rests on it, and the suite pins what can be
  claimed: tarx's listing is always a prefix of GNU tar's, measured over the
  927 mutants of the 1000 that both refuse and over an exhaustive sweep of a
  small archive. It is deliberate rather than pending: resynchronising inside
  a corrupt archive is how a reader ends up extracting whatever happens to
  follow, and the format does not define recovery.
* No `-r`/`-u`/`--delete`/`--diff`, no member selection, no wildcards, no
  `--exclude`, no incremental or multi-volume
  archives, no `--blocking-factor` (output is never padded past the two zero
  blocks, which is legal but unlike GNU's default 20-block padding).
* A symlink whose target leaves the destination is refused, where GNU tar
  creates it and only declines to write *through* it. Deliberate, it is the
  hard invariant, and it does mean an archive holding `current -> ..` extracts
  under `tar -x` and not under tarx. The other direction is tested: an archive
  of names that only look hostile has to extract to the same tree GNU tar
  produces.
* The symlink-escape analysis is lexical, backed by a per-component
  `lstat` and `O_NOFOLLOW` opens. That is correct against a hostile *archive*,
  which is the threat model, but it is TOCTOU-racy against a hostile *process*
  writing into the destination concurrently. An `openat`-rooted rewrite is in
  PLAN.md.
* Not fast. 64 KiB `read`/`write` loops, no `copy_file_range`, no
  `sendfile`, no hole detection. `qsort` is an insertion sort.

## Design

One file, 1940 lines, three parts.

*Header codec.* A `struct tarhdr` of nothing but `char` arrays, so it has no
padding and a `_Static_assert` pins `sizeof` at 512. `put_num`/`get_num` handle
the octal form and the base-256 form; `chksums` computes the unsigned and
signed sums at once, so verification can accept the historic signed variant
while we only ever write the unsigned one.

*Create.* A recursive walk that sorts each directory so archives are
reproducible, a small `(dev, ino) -> first name` table that turns the second and
later names for an inode into `typeflag '1'` members, and `split_name`, which
decides between the `prefix` split and a pax header. The pax record length field
counts itself, so computing it is a two-iteration fixed point.

*Sparse.* All four GNU encodings collapse onto one `struct smap`: a list of
(offset, length) extents plus the apparent size. Where the map comes from is
the only thing that differs, and it differs a lot. An old `S` header hides it
in the bytes the ustar `prefix` would use, chained through continuation
blocks that sit between the header and the data, so they have to be consumed
while *listing* as well as while extracting or every member after this one is
read at the wrong offset. Formats 0.0 and 0.1 put it in pax records. Format
1.0 puts it in decimal ASCII at the front of the member data itself, which is
read a block at a time because the archive may be a pipe. Extraction seeks to
each extent, writes it, and ends with one `ftruncate` to the apparent size,
which is the only thing that restores a hole at the end of the file.

*Read.* One loop over 512-byte blocks. Pax `x` and GNU `L`/`K` members set
`ov_path`/`ov_link` overrides consumed by the *next* real member, also
why the security checks live after the name is assembled, not where the
header is parsed. Directory modes and mtimes are deferred to a list and applied
in reverse at the end, because a mode-0500 directory has to be writable while
its children are being created. Extraction never seeks, so stdin works.

Deliberate shortcuts are marked with `shortcut:` comments naming the ceiling
and the upgrade path; `PLAN.md` tracks them as forward work.

## License

GPL-3.0-or-later. See `LICENSE`.
