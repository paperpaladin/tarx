# tarx

## Contract

`tarx` is a tar archive reader and writer: one C11 file, no libraries, no
shelling out.

```
tarx -c|-t|-x [-v] [-f ARCHIVE] [-C DIR] [--strip-components=N] [PATH...]
```

* `-c` writes an archive of `PATH...` (directories recursed, sorted).
* `-t` lists it; `-tv` lists it long-form.
* `-x` extracts it.
* `-f FILE` names the archive; `-` or omitted means stdin/stdout, so `tarx`
  works in a pipe and never needs to seek.
* `-C DIR` chdirs first. `-f` is resolved before the chdir, as GNU tar does.

In scope, on both the write and the read side:

* regular files, directories, symlinks, hard links, FIFOs
* permission bits and mtime.  setuid/setgid/sticky are always *stored*; they
  are only *restored* when extracting as root, matching plain `tar -x`.
* paths longer than 100 bytes, by **ustar `prefix`/`name` split** when the path
  has a `/` in the legal window, and by **pax extended header** (`path=`) when
  it does not
* link targets longer than 100 bytes, by pax `linkpath=`
* files larger than 8 GiB, by **base-256 numeric fields**
* GNU `L`/`K` long-name members and pax headers on read (we never write `L`/`K`)
* GNU sparse members on read, in all four encodings GNU tar can still write:
  the old typeflag `S` header with its continuation-block chain, and pax
  `GNU.sparse.*` versions 0.0, 0.1 and 1.0
* the terminating pair of 512-byte zero blocks

Exit status: 0 success, 1 something was skipped or refused, 2 the archive is
not parseable.

## Hard invariant

1. GNU tar and tarx agree in both directions. Anything `tarx -c` writes,
GNU `tar -tvf` lists correctly and `tar -xf` extracts to byte-identical files
with the same modes, symlink targets and hard-link identity. Anything GNU tar
writes in `ustar`, `gnu`, `oldgnu` or `posix`/`pax` format, `tarx -t` lists
and `tarx -x` extracts to byte-identical files. Not `v7`: this said
"`v7`-through-`pax`" and the harness has never covered v7, because v7 cannot
represent the test fixture at all: GNU tar refuses its long path outright
("file name is too long (max 99); not dumped"), v7 having no prefix field.

This is the acceptance test, not a design goal. If the two disagree,
tarx is wrong, because tar is the format.

2. No member can ever be written outside the destination. Not by an
absolute path, not by `..`, not by a symlink whose target climbs out, not by a
file written *through* a symlink that an earlier member of the same archive
created, not by a malicious path smuggled in via a pax `path=` record or a GNU
`L` header, and not through a symlink that was already sitting in the
destination before the extraction began. The response is refusal with a
nonzero exit, never silent sanitisation: an extractor that quietly rewrites
the paths you asked about is worse than one that stops.

The last of those is a divergence from the oracle and is measured as one:
GNU tar 1.35 refuses to follow a symlink the archive planted and follows one
that was already in the destination, writing the member outside, exit 0 and
no diagnostic. The suite holds GNU tar's answer to all three archives, so
the divergence is a reading of tar rather than a belief about it.

## Oracle

Ranked, strongest first.

1. GNU tar 1.35, bidirectionally. `tarx -c` -> `tar -xf` -> `diff -r
   --no-dereference` plus explicit `stat`/`readlink`/inode comparisons, and the
   reverse for `--format=` each of `gnu`, `oldgnu`, `posix`, `ustar`. Also the
   three-hop `tarx -> GNU -> tarx`. Non-negotiable: tar defines the format.
2. Byte-level assertions on the archive tarx produced. `diff -r` passing
   proves the pair agree, not that the encoding is right. A pax header for
   *every* long path would also pass. A Python reader walks the raw 512-byte
   blocks and asserts the splittable 150-byte path used `prefix`+`name` with no
   pax header, the unsplittable one produced a `path=` record, the 121-byte
   symlink target produced a `linkpath=` record, and the file ends in exactly
   two zero blocks and no more.
3. Traversal refusal, with the escape proven absent. Fifteen hostile
   archives (hand-written headers, plus two built by GNU `tar -P` so the oracle
   itself vouches that the nasty path really is in there). Each asserts a
   nonzero exit, a `REFUSING` message, that nothing appeared beside the
   destination directory, and that the payload string exists nowhere under the
   jail. A `/tmp` canary path checks the absolute case from the other side.
4. `diff -r --no-dereference`, not `diff -r`. Plain `diff -r` follows
   symlinks, so it compares what a link points at and not the link. It would
   pass an extractor that got every target wrong, and it fails outright on a
   dangling one.
5. ASan + UBSan over the whole harness (`make test-asan`), plus 1000
   mutations of a real archive, 1 to 4 bytes each, fed to the header parser,
   asserting
   no process ever dies on a signal. Valgrind is clean on create, list and
   extract but is not wired into `make test`.
6. `cmp` on a 9 GiB member, and the size field read back through GNU tar
   and through tarx, piped so neither side needs 9 GiB of archive on disk.
7. For sparse members, GNU tar's own extraction of the same archive. Byte
   content and apparent size say the holes are in the right place; `stat -c
   %b` against what GNU allocated says they were written as holes and not as
   zeros, and is compared to the oracle rather than to a constant because
   whether a gap becomes a hole is the filesystem's decision. A dense
   extraction of the right bytes is still correct and must pass.

## Non-goals

* Compression. No gzip, bzip2, xz, zstd. Pipe it: `tarx -cf - d | gzip >d.tgz`.
* Sparse-file encoding on the WRITE side. A 9 GiB hole is archived as 9 GiB
  of literal zeros. Reading a sparse member is in scope and done; writing one
  is the next item in the sequence.
* xattrs, ACLs, SELinux labels, capabilities.
* Restoring ownership. We never `chown`, so an unprivileged extract gives you
  your own uid instead of failing. uid/gid/uname/gname are stored and listed.
* Creating device nodes (`mknod` needs root). They are listed and skipped,
  and the skip exits 1, which it did not until the diagnostic catalogue
  reached that arm.
* Appending, updating, deleting, `--diff`, member selection, wildcards,
  `--exclude`, incremental archives, volume labels, multi-volume archives,
  `--blocking-factor`.  `--strip-components` was in this list and in the
  commit sequence at the same time, which is a contradiction; it is
  implemented now and the sequence item says what is left of it.
* Sub-second mtime precision (no pax `mtime=` with a fraction).
* A `-p`/`--preserve-permissions` flag. tarx always restores the 0777 bits
  exactly (ignoring umask, like `tar -xp`) and always drops setuid/setgid/sticky
  unless root (like plain `tar -x`). One fixed policy, no flag to pick.
* Being fast. The data path is a 64 KiB `read`/`write` loop with no `sendfile`,
  no `copy_file_range`, no hole detection.

## Commit sequence

- [x] ustar header: the 512-byte struct, octal and base-256 numeric fields,
      the checksum-over-spaces rule
      why: every other decision depends on these three being exactly right,
      and all three are the parts people get subtly wrong.
- [x] `-c` for regular files, dirs, symlinks, hard links, FIFOs; sorted
      traversal; two trailing zero blocks
      why: produce something GNU tar can read before trying to read anything,
      so the oracle can be pointed at us from day one.
- [x] long paths: `prefix`/`name` split, pax `path=`/`linkpath=` fallback
      why: the 100-byte limit is the first wall every real tree hits, and the
      split rules are fiddly enough to deserve their own step.
- [x] `-t`/`-x`: pax and GNU `L`/`K` on read, deferred directory
      modes/mtimes, `-C`, stdin/stdout archives
      why: deferring dir metadata is the only way a mode-0500 directory
      extracts with its children intact.
- [x] security: absolute/`..` refusal, symlink-target escape analysis,
      `lstat` on every parent component, `unlink`+`O_EXCL|O_NOFOLLOW` writes
      why: this is the whole reason the project is interesting; it goes in
      before any convenience feature, not after.
- [x] the harness: bidirectional GNU interop, byte-level encoding assertions,
      fifteen hostile archives, malformed input, 1000 mutations, 9 GiB
      why: a claim about tar interop that is not checked against tar is a
      guess.
- [x] drop setuid/setgid/sticky bits on extract unless root
      why: the oracle caught us restoring 04755 where GNU tar restored 0755.
      GNU is right: an untrusted archive must not be able to hand an
      unprivileged user a setuid file, and it is a one-line policy, so it
      belongs in the first release, not a TODO.

### Milestone 1: the gaps that bite real users

- [x] read GNU sparse members (`typeflag` `S`, and pax
      `GNU.sparse.*` / sparse 1.0 map members)
      why: `tar --sparse` is common on VM images and database files, and we
      currently fail them with a confusing size mismatch, not a clear
      "unsupported".
      done: all four encodings the installed GNU tar 1.35 can write are read,
      none refused. `--sparse-version=` is only honoured by `--format=posix`;
      `--format=gnu` and `--format=oldgnu` write the old `S` header whatever
      version is asked for, so the suite asserts which encoding is in each
      archive before testing it, or five legs would have tested one format.
      The fixture has a hole at offset 0, six more in the middle, a hole at
      the very end, and eight data extents, which is more than the four an
      `S` header holds and so exercises the continuation-block chain; a second
      fixture is nothing but hole. Each is checked for byte content, apparent
      size and `stat -c %b` against GNU tar's own extraction of the same
      archive. 12 mutations, 11 killed; the survivor is recorded in the README.
      The oracle changed the design once: tarx first widened the apparent size
      to cover an extent that ran past it, and GNU tar rejects that archive as
      an "invalid sparse archive member", so tarx refuses it too.
- [ ] write sparse members by probing holes with `SEEK_HOLE`/`SEEK_DATA`
      why: archiving a 9 GiB hole as 9 GiB of literal zeros is the single
      worst behaviour in the tool today.
- [ ] `-z` via a `../inflate` sibling (raw DEFLATE, no zlib): decompress on
      read first, then fixed-Huffman compression on create
      why: ~every tarball in the wild is `.tar.gz`, piping through `gzip` is
      only a workaround when `gzip` is installed, and shipping only the read
      half would be a half-feature.
- [ ] a real fuzzing harness over the header parser: a
      `tarx_parse_one(buf, len)` entry point plus an `-fsanitize=fuzzer`
      target, with a seed corpus of the archives the test suite already builds
      why: 1000 scripted byte flips is a smoke test; coverage-guided fuzzing
      is what actually finds the parser bug we have not thought of.
- [x] pax `size=`, `mtime=` (with fraction), `uid=`, `gid=`, `uname=`,
      `gname=` keywords on read, via a keyword table
      why: GNU `--format=posix` emits these for values the fixed fields cannot
      hold, and we currently ignore them and use the (wrong) fallback field.
      landed: `size=` alone, because it is not a rounding error. GNU
      `--format=posix` writes `size=` for any member over 8 GiB and leaves
      the fixed field ZERO, so ignoring the keyword read a 9 GiB file as an
      empty one and then parsed its data as header blocks. Nothing caught it
      because both 9 GiB legs of the suite use the default `gnu` format,
      which puts the size in the base-256 field. Four checks now: GNU's own
      posix archive of the 9 GiB member read through a pipe, and a
      hand-written small archive whose fixed field says 0 and whose record
      says 12, listed and extracted against GNU tar, since GNU will not emit
      `size=` for a small member and the case has to be built by hand. The
      stream desynchronisation is what the second one pins: a third member
      follows the mis-sized one, so a reader that ignores the record has
      somewhere wrong to go.
      landed: `mtime=` too, and it loses data exactly the way `size=` did.
      The fixed field is 11 octal digits with no sign, so `--format=posix`
      writes `mtime=` and zeroes the field for anything after 2242 or before
      1970, and tarx read 4505-02-05 and 1969-12-20 as 1970-01-01, in the
      listing and in what extraction set on disk. Seven checks: the fixture
      is measured to be outside the field's range first (a filesystem may
      clamp a far-future mtime, and a value back inside the range means GNU
      tar emits no record and the comparison proves nothing), the archive is
      read block by block to confirm the records are there with the fields
      zeroed, then the whole listing against GNU's and both extracted mtimes
      against GNU's own extraction. A malformed record is a refusal: GNU tar
      exits 2 and still lists the member from the fixed field, so tarx warns,
      exits 1 and lists the same bytes rather than dying. The fraction is
      still dropped (a non-goal) but not untested: rejecting it instead of
      truncating turns six of the pax legs red.
      landed: `uid=` and `gid=` as well. The fixed fields are 7 octal
      digits, so they stop at 2097151, and above that `--format=posix`
      zeroes them and leaves `uname`/`gname` empty too, which is the case
      where GNU tar lists the NUMBER: the record is then the only ownership
      information in the archive and tarx listed 0/0 against GNU tar's
      3000000/4000000. They reach only the listing, since tarx never chowns.
      GNU tar's range is 0..4294967295 and anything outside it is reported
      with the fixed field used instead, measured including the negative
      case. Six bad-record checks, one archive each: three bad records in
      one archive let a mutant survive, because two of them still warned so
      the status was still nonzero and the third member listed the same
      value either way.
      landed: `uname=` and `gname=` finish it. The fixed fields are 32
      bytes, GNU tar truncates a longer name to 31 and a NUL, writes the
      whole of it in a record and lists the record, so tarx listed 31 bytes
      of a 40-byte owner. Two edge cases came out of probing GNU tar rather
      than out of reading pax: an EMPTY `uname=` record means "no name" and
      not "the empty string", so GNU tar ignores the fixed field and lists
      the uid; and a record beside an empty field has to win over the uid
      that field would otherwise produce. Reverting the record-wins rule
      turns three listings red and removing the empty-name fallback turns
      seven.
      found later: the framing of a record was never checked against the
      oracle, only the values inside one. GNU tar refuses nine shapes of
      malformed framing that tarx read without a word: no length, a length
      out of range, no blank after the length, no equal sign, and no newline
      at the end of the record. The last lost data rather than a verdict,
      because tarx took the declared length on trust and dropped the byte it
      assumed was a newline, so a record saying 15 where its bytes run to 16
      listed "path=renamed" as "rename". The records before the bad one stay
      applied, measured, since discarding the whole header is the other
      plausible reading and GNU tar does not do it. 12 checks: the nine
      against GNU tar's refusal and its listing, and three well-framed
      controls, because GNU tar skips a run of spaces and NULs after the last
      record and a fix that refused padding would have broken every posix
      archive. Found by pointing the mutation sweep at the pax record block,
      which 1000 random flips over 28 KiB had reached 14 times.
      the table: there is a dispatch chain and not a {name, type, slot}
      table, deliberately. The nine keywords land in four different kinds
      of destination (two strings taken by ownership, two more, a size, a
      signed time, two range-checked ids) and three of them need their own
      validation, so a table plus a loop over it is more code than the
      branches it would replace, and the house rule is no abstraction
      before the second use case. 23 checks across the six keywords is
      what the item was for, 22 of them on a machine with no room for the
      9 GiB member.
- [ ] xattrs and ACLs: `SCHILY.xattr.*` records on read and write
      why: restoring a tree with capabilities or SELinux labels silently
      loses them today, the dangerous kind of data loss.
- [ ] `--numeric-owner` and a root-mode `chown`/`mknod` path
      why: tarx cannot currently be used to restore a system image.
- [ ] `--strip-components=N` and member-name selection on extract
      why: the two options everybody reaches for within ten minutes of using
      a tar clone.
      landed: `--strip-components=N` on extract, with GNU tar as the oracle
      for the names and not only the trees. The rule was measured over eight
      member names at three depths each, because two plausible readings of
      the flag both agreed with tar on some of the 24 and not the rest: each
      component takes a pass that skips leading slashes and then cuts after
      the next one. What falls out of that is the part worth having found.
      The result can begin with a slash, so "x//y/z" at depth 1 is "/y/z"
      and "d//e" is "/e", an absolute path out of a relative member name,
      and GNU tar 1.35 extracts it: an archive holding "d/" in front of an
      absolute path, unpacked with `--strip-components=1` into an empty
      directory, writes the file at that absolute path, outside the
      destination. Measured from both sides, with the oracle doing the
      escaping. tarx counts slashes the way tar counts them, so it agrees
      about every name, and then runs the traversal check again on the
      stripped result and refuses it. Removing that second check makes tarx
      write the file outside the destination and the suite says so. 10
      checks: five depths over the fixture tree diffed against GNU tar's own
      extraction, the hard-link inode at depth 1 (a hard link's target is a
      member name and is stripped too, where a symlink's target is a path
      and is not), the 24-case table, and the escape proven in both
      directions. The listing is unaffected by the flag, which is also what
      GNU tar does.
      remains: member-name selection on extract, which is the other half of
      this item and has no code yet.
- [x] replace the per-component `lstat` with `openat`-relative extraction
      rooted at a destination fd
      why: lexical analysis plus per-component `lstat` is correct but
      TOCTOU-racy against a concurrent writer in the destination; an
      `O_PATH` root fd and `openat` everywhere makes escape structurally
      impossible, not checked.
      done: the whole extraction path at once, which is what it wanted. `-x`
      opens the destination, walks each member's parents with
      `openat(O_DIRECTORY|O_NOFOLLOW)` and does every operation as an `*at`
      call relative to the fd it ends with, with `fchmod`/`futimens` on the
      open fd where there is one. The lexical name checks stay: they are
      about what GNU tar refuses, which is a different question.
      It had been left unsliced on the reasoning that a lexical check plus
      `lstat` and an `openat` rewrite refuse and accept exactly the same
      archives, so there was no observable behaviour to check. That was
      wrong, and the thing that settled it was a reproducer rather than an
      argument: feed the archive through a PIPE and the harness decides when
      a member's data arrives, so a writer in the destination can swap a
      directory for a symlink after tarx has checked and created it. The
      deferred `chmod` at the end of extraction then followed it and set the
      mode of a directory outside the destination, exit 0 and no diagnostic.
      No strace, no gdb, no timing.
      Two checks. That reproducer, which must end in a refusal with the
      outside directory's mode, mtime and contents unchanged; and the
      syscalls of an ordinary extraction read back with `strace`, where no
      path-based mutating call may appear at all and every `*at` call must
      name one component relative to a numeric directory fd. The second is
      there because a resolver added beside the old calls would pass every
      behavioural check in the suite: both answer the same way on a
      destination nobody is touching. 61 such calls in the fixture tree's
      extraction. Both watched red against the previous commit's binary.
      `strace` is an instrument rather than an oracle, so a machine without
      it loses that one check loudly and subtracts it from the count.
- [x] `--list-verbose` time zone and locale handling to match GNU byte for
      byte, then diff the two listings in the harness
      why: right now the harness compares member *sets*, not the full `-tv`
      output, so a formatting divergence would go unnoticed.
      done: it would have, and three columns were wrong. `tarx -tvf` and
      `tar -tvf` are now diffed whole over tarx's own archive, over each of
      `gnu`, `oldgnu`, `posix` and `ustar`, over all five sparse encodings,
      and over a hand-written archive holding the cases the fixture tree
      cannot: 14 listings in all. The divergences: user/group and size share
      one field whose width is a running maximum starting at 19 that widens
      for a long owner or a big size and never narrows again, where tarx used
      a constant 11 and so agreed with GNU on no line at all; an empty
      `uname`/`gname` means "list the uid", which tarx printed as nothing,
      losing the only ownership information in the header; and a device
      member lists `major,minor` where the size goes, which tarx listed as 0.
      Reverting any of the three turns the suite red, the width by all eight
      new checks. Time zone needed no change but is now checked, in two zones
      either side of the date line so the day differs and not only the hour.
      corrected: the locale half of this said "needed none either", on the
      evidence that `de_DE.UTF-8`, `ja_JP.UTF-8` and `tr_TR.UTF-8` produce
      the same bytes as `C`. None of those three locales is installed on
      this machine, so all three WERE the C locale, and what was compared
      was the timestamp, which is the one part of the line GNU tar does not
      vary by locale. The name is: tar quotes a member name and a link
      target, so a byte that is not a printable character comes out as
      \ooo, and tarx printed the bytes. Under `LC_ALL=C` the fixture tree's
      own UTF-8 member listed eight octal escapes out of GNU tar and raw
      bytes out of tarx; a member whose name holds a newline produced two
      listing lines out of tarx and one out of tar. tarx sets `LC_CTYPE`
      from the environment and asks `mbrtowc`/`iswprint` now, because
      whether a multibyte character is printable is what the locale decides
      and `isprint` on each byte gets the UTF-8 case wrong in the other
      direction. Five checks: a hand-written archive with one member per
      byte value, all 255 of them, diffed whole in the ambient locale and
      again under `C`, the fixture tree under `C`, the plain `-t` listing
      (a second printf, equally raw), and GNU tar's own side of it asserted
      to really hold escapes, since two listings agreeing that nothing
      needed quoting would satisfy the other four. Reverting the quoting
      turns four of the five red.
- [x] read every diagnostic out of `tarx.c` and compare the catalogue
      against the messages a run actually provokes
      why: 298 checks each pick an input and read the answer, and nothing
      asks the question from the other end. A refusal no input reaches is an
      unverified claim sitting in the source looking like a tested one.
      done: 85 call sites, 60 distinct messages, 21 provoked by a check
      here, one indistinguishable in the output (ten sites print "%s: %s",
      which matches any line with a colon in it), and 38 unreached. The
      catalogue is extracted on every run, so it constrains the source both
      ways: a message nothing reaches has to be written down as such, and
      the reached list is matched exactly too, which is what stops deleting
      an uncovered refusal being the cheapest way to green. Watched red
      three times, one per direction. What the 38 split into is the useful
      part: the syscall failures want a hostile filesystem rather than an
      archive and this harness has no instrument for them, but three are
      usage errors any invocation could have reached, and the rest are
      archive shapes nothing builds.

- [x] replace the refusal for a directory member whose own name is a
      pre-existing symlink with what GNU tar does, which is to unlink the
      symlink and make the directory
      why: found by the diagnostic catalogue above, which is what pointed an
      input at the one refusal nothing reached. GNU tar 1.35 does not follow
      that symlink: it unlinks it, makes a real directory with the archive's
      mode and writes the children inside the destination, exit 0 and nothing
      outside, measured for a link to a directory, to a file and to nothing.
      So this is a false reject, not strictness: an ordinary archive
      extracted over a tree that holds a symlink of that name is refused
      here and extracted safely by the oracle. The parent and intermediate
      cases stay refused, where GNU tar really does follow the link and
      write outside.
      done: `mkdirat` is retried once after an `unlinkat` of the link,
      both relative to the parent fd, and the refusal is deleted because
      nothing can reach it any more. The check is now a comparison with
      GNU tar over all three link targets rather than an assertion about
      tarx alone, with the oracle's own answer held against a literal
      beside it, since two programs agreeing about a destination where
      nothing happened would satisfy the comparison on its own. Putting
      the refusal back turns both red. A symlink that reappears in the
      window between the unlink and the mkdir loses rather than wins: the
      second `mkdirat` fails with EEXIST and the deferred metadata pass
      opens the component with O_NOFOLLOW and refuses it, which is the
      mid-extraction swap check above.

- [x] read an unrecognised typeflag as a regular file, and count the device
      node skip as a skip
      why: the diagnostic catalogue reached the default arm of the
      extraction switch and found it covering two unrelated things with one
      message and an exit status of 0. A `Z` member that GNU tar extracts as
      a normal file was dropped here, which is data loss reported as
      success, and POSIX says an unknown typeflag is a regular file.
      done: the device node keeps its skip, a non-goal rather than a
      defect, but counts as one so the status is 1. Three checks: the
      unknown flag's tree diffed against GNU tar's extraction of the same
      archive, tarx's status and message for the device node, and GNU tar
      failing the mknod, which assumes the suite is not run as root the way
      the setuid check already does. Each member is followed by an ordinary
      one so a reader that loses its place in the stream shows it.

- [x] a build with O_NOFOLLOW dropped from the descent, and a gate that
      requires the escape to happen
      why: the resolver landed with two checks, and neither can tell an
      openat walk that cannot be redirected from one that merely has not
      been: every archive in the suite gets the same answer either way. The
      refusals are held by a destination nobody is touching.
      done: `make nofollow`, a prerequisite of `make test` like
      `make overread`, compiles the descent without O_NOFOLLOW and requires
      the planted build to write the member outside the destination with
      exit 0 and no diagnostic, and the real one to refuse the same archive
      with nothing outside. Both halves, since "nothing outside" is also
      what a tarx that does nothing produces. Defining the flag back to
      O_NOFOLLOW so the plant does nothing makes the gate fail, which is the
      measurement that it is not a decoration. 8 of the suite's checks go
      red with the planted build installed as its tarx.

- [ ] `-p`/`--preserve-permissions` and umask-aware extraction, so the two
      permission policies are selectable and both match GNU exactly
      why: tarx currently sits between GNU's two modes (no umask like `-xp`,
      no setuid like plain `-x`), which is defensible but is a divergence the
      harness documents, not tests away.
- [ ] `-r`/`-u` (append and update) by seeking back over the zero blocks
      why: requires the archive fd to be seekable, the first place
      the pipe-friendly design has to grow a special case.
