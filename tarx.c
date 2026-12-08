/* tarx -- a tar archive reader/writer in C11, from scratch.
 *
 * Supports ustar (POSIX.1-1988) fully, plus the two extensions you cannot
 * avoid in practice: pax extended headers (POSIX.1-2001) for paths and link
 * targets that do not fit the fixed fields, and base-256 numeric fields for
 * sizes above 8 GiB.  GNU tar's 'L'/'K' long-name members are read but never
 * written -- pax is the standard, GNU's scheme is the legacy we must tolerate.
 *
 * shortcut: no compression of any kind.  Ceiling: ~every tarball in the wild
 * is .tar.gz and tarx cannot open one directly.  Upgrade path: pipe it
 * (`gzip -dc x.tgz | tarx -tf -`) until a raw-DEFLATE sibling exists.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <grp.h>
#include <limits.h>
#include <locale.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <wchar.h>
#include <wctype.h>

#define BLK 512

/* A pax extended header is attacker-controlled and length-prefixed, so it is
 * the one place a hostile archive can ask us to allocate.  There used to be a
 * 1 MiB cap here and read_data() died on anything above it.  GNU tar has no
 * such cap: it lists a 256 MiB `path=` record without complaint, measured, so
 * the cap was tarx refusing archives the oracle reads, and the suite could
 * not see it because the largest pax payload it builds is a few hundred
 * bytes.  Every value from 768 up to the 1048576 it was set to left the suite
 * green; 640 turns 8 checks red.
 *
 * What is left of it is the guard against a record length overflowing while
 * its digits are being read, which needs no number of its own: see
 * pax_apply(), where a length longer than the payload is malformed anyway. */
#define PAX_LEN_MAX (SIZE_MAX / 10 - 9)

/* All ustar fields are fixed-width char arrays, so this struct has no padding
 * and sizeof == 512 on every ABI we care about. */
struct tarhdr {
	char name[100];
	char mode[8];
	char uid[8];
	char gid[8];
	char size[12];
	char mtime[12];
	char chksum[8];
	char typeflag;
	char linkname[100];
	char magic[6];
	char version[2];
	char uname[32];
	char gname[32];
	char devmajor[8];
	char devminor[8];
	char prefix[155];
	char pad[12];
};
_Static_assert(sizeof(struct tarhdr) == BLK, "ustar header must be 512 bytes");

enum {
	T_REG = '0', T_LNK = '1', T_SYM = '2', T_CHR = '3', T_BLK = '4',
	T_DIR = '5', T_FIFO = '6', T_CONT = '7',
	T_PAX = 'x', T_PAXG = 'g', T_GNU_LONGNAME = 'L', T_GNU_LONGLINK = 'K',
	T_GNU_SPARSE = 'S'
};

static const char *prog = "tarx";
static int opt_v;
static long opt_strip;	/* --strip-components=N, on extract only */
static int afd = -1;		/* archive fd */
static const char *afile;
static int failures;		/* nonzero exit without aborting the whole run */

static void die(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "%s: ", prog);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(2);
}

static void warn_(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	fprintf(stderr, "%s: ", prog);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

/* A refused member is a successful refusal, but the run must still fail loudly
 * so callers (and the test harness) can tell extraction was not complete. */
static void refuse(const char *path, const char *why)
{
	fprintf(stderr, "%s: REFUSING unsafe member %s: %s\n", prog, path, why);
	failures++;
}

static void *xmalloc(size_t n)
{
	void *p = malloc(n ? n : 1);
	if (!p)
		die("out of memory");
	return p;
}

static char *xstrdup(const char *s)
{
	size_t n = strlen(s) + 1;
	char *p = xmalloc(n);
	memcpy(p, s, n);
	return p;
}

/* A name printed raw is not what GNU tar prints.  tar quotes a member name
 * and a link target before listing them, so a byte that is not a printable
 * character in the current locale comes out as a three-digit octal escape, a
 * backslash comes out doubled, and seven control bytes get their C escape
 * letters.  tarx printed the bytes, so any archive holding such a name listed
 * differently from the oracle, and a name containing a newline split one
 * listing line into two.  Read off tar 1.35 byte by byte over all 255
 * values, in the C locale and in en_US.UTF-8.
 *
 * The locale is the whole of why this needs mbrtowc rather than isprint: a
 * valid multibyte character the locale can print is passed through whole, so
 * a u-umlaut in a member name lists raw under a UTF-8 LC_CTYPE and as two
 * octal escapes under the C locale, and tar does both.  Caller frees. */
static char *qname(const char *s)
{
	size_t n = strlen(s);
	char *out = xmalloc(n * 4 + 1);	/* \ooo is the widest form */
	size_t o = 0;
	mbstate_t st;
	memset(&st, 0, sizeof st);
	for (size_t i = 0; i < n;) {
		unsigned char c = (unsigned char)s[i];
		const char *esc = NULL;
		switch (c) {
		case '\\': esc = "\\\\"; break;
		case '\a': esc = "\\a"; break;
		case '\b': esc = "\\b"; break;
		case '\t': esc = "\\t"; break;
		case '\n': esc = "\\n"; break;
		case '\v': esc = "\\v"; break;
		case '\f': esc = "\\f"; break;
		case '\r': esc = "\\r"; break;
		}
		if (esc) {
			memcpy(out + o, esc, 2);
			o += 2;
			i++;
			memset(&st, 0, sizeof st);
			continue;
		}
		wchar_t wc;
		size_t len = mbrtowc(&wc, s + i, n - i, &st);
		if (len != 0 && len != (size_t)-1 && len != (size_t)-2 &&
		    iswprint((wint_t)wc)) {
			memcpy(out + o, s + i, len);
			o += len;
			i += len;
			continue;
		}
		/* Not a printable character: one byte as three octal digits,
		 * and the conversion state starts again. */
		o += (size_t)snprintf(out + o, 5, "\\%03o", c);
		i++;
		memset(&st, 0, sizeof st);
	}
	out[o] = '\0';
	return out;
}

/* GNU tar's --strip-components: drop the first n components of a member
 * name.  A name with fewer components than that is skipped silently, which
 * is what GNU tar does -- the directory member at the top of an archive
 * disappears at n=1 and nothing is said about it.
 *
 * One pass per component, and each pass skips leading slashes and then cuts
 * after the next one.  That is not the same as cutting after the nth slash,
 * and it is not the same as treating a run of slashes as one separator
 * either; it was derived from eight names at three depths each rather than
 * guessed, because the first two readings each agreed with GNU tar on some
 * of the 24 and not the rest.  What falls out of it is that the result can
 * begin with a slash: "x//y/z" at n=1 is "/y/z" and "d//e" is "/e", an
 * ABSOLUTE path out of a relative member name, and GNU tar 1.35 extracts
 * it.  An archive holding "d//tmp/canary" unpacked with
 * --strip-components=1 into an empty directory writes /tmp/canary, measured,
 * canary and all.  So tarx counts the way tar counts, to agree about the
 * name, and the caller checks the result again and refuses it.
 *
 * Returns a pointer into `path`, or NULL for a member to skip. */
static const char *strip_components(const char *path, long n)
{
	const char *p = path;
	for (; n > 0; n--) {
		while (*p == '/')
			p++;
		const char *sl = strchr(p, '/');
		if (!sl)
			return NULL;
		p = sl + 1;
	}
	return *p ? p : NULL;
}

/* ---------------------------------------------------------------- raw I/O */

static void xwrite(int fd, const void *buf, size_t n)
{
	const char *p = buf;
	while (n) {
		ssize_t w = write(fd, p, n);
		if (w < 0) {
			if (errno == EINTR)
				continue;
			die("write: %s", strerror(errno));
		}
		p += w;
		n -= (size_t)w;
	}
}

/* Returns bytes read; short only at EOF. */
static size_t xread(int fd, void *buf, size_t n)
{
	char *p = buf;
	size_t got = 0;
	while (got < n) {
		ssize_t r = read(fd, p + got, n - got);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			die("read: %s", strerror(errno));
		}
		if (r == 0)
			break;
		got += (size_t)r;
	}
	return got;
}

/* ------------------------------------------------------- numeric encoding */

/* ustar stores numbers as right-aligned zero-padded octal ASCII with a NUL (or
 * space) terminator, so an n-byte field holds at most 8^(n-1)-1: the 12-byte
 * size field tops out at 8589934591, i.e. 8 GiB - 1.  For anything larger GNU
 * tar and star use "base-256": set bit 7 of byte 0 as a flag and read the whole
 * field as a big-endian two's-complement integer.  We only ever emit the
 * positive form (byte 0 == 0x80, value in the remaining n-1 bytes). */
static void put_num(char *p, size_t n, uint64_t v)
{
	if (v < ((uint64_t)1 << (3 * (n - 1)))) {
		char tmp[32];
		snprintf(tmp, sizeof tmp, "%0*llo", (int)(n - 1),
			 (unsigned long long)v);
		memcpy(p, tmp, n - 1);
		p[n - 1] = '\0';
	} else {
		memset(p, 0, n);
		p[0] = (char)0x80;
		for (size_t i = n - 1; i >= 1; i--) {
			p[i] = (char)(v & 0xff);
			v >>= 8;
		}
	}
}

static int get_num(const char *p, size_t n, uint64_t *out)
{
	const unsigned char *u = (const unsigned char *)p;

	if (u[0] & 0x80) {
		uint64_t v = 0;
		if (u[0] != 0x80)	/* negative / >2^(8n-8): not a size we handle */
			return -1;
		for (size_t i = 1; i < n; i++) {
			if (v > (UINT64_MAX >> 8))
				return -1;
			v = (v << 8) | u[i];
		}
		*out = v;
		return 0;
	}

	uint64_t v = 0;
	size_t i = 0;
	/* GNU tar skips leading blanks, then reads octal digits.  A field that
	 * is nothing but blanks is an error there, one message per field
	 * ("Blanks in header where numeric off_t value expected"), while a
	 * field that begins with NUL reads as zero.  This used to treat both
	 * as zero, which accepted five headers GNU tar refuses: one for each
	 * of mode, uid, gid, size and mtime.  The oracle decides. */
	while (i < n && (u[i] == ' ' || u[i] == '\t'))
		i++;
	if (i == n)
		return -1;		/* nothing but blanks */
	for (; i < n && u[i] >= '0' && u[i] <= '7'; i++) {
		if (v > (UINT64_MAX >> 3))
			return -1;
		v = v * 8 + (uint64_t)(u[i] - '0');
	}
	/* The digits end at the first NUL or space, and whatever follows that
	 * terminator is not part of the number.  This used to require every
	 * remaining byte to be NUL or space as well, which refuses archives
	 * GNU tar reads without comment: a checksum field of six digits, a
	 * NUL and one junk byte is the exact case, and real archives do carry
	 * junk in the slack.  Garbage where the terminator should be is still
	 * an error, and GNU tar agrees on that one.  Found by feeding the
	 * header-mutation corpus through both readers and comparing the
	 * accept-or-reject verdict instead of only checking for a crash. */
	if (i < n && u[i] != ' ' && u[i] != '\0')
		return -1;
	*out = v;
	return 0;
}

/* A numeric field of nothing but blanks is not a value GNU tar will read: it
 * refuses the header with "Blanks in header where numeric off_t value
 * expected", one message per field.  get_num rejects it too, but mode and
 * mtime fall back to a default when get_num fails, and they have to, because
 * a pre-epoch mtime arrives as a negative base-256 field that GNU tar reads
 * and tarx does not.  Falling back for a blank field invents a mode for a
 * header the authority calls corrupt, so the blank case is tested on its own.
 * uid and gid are in here although tarx never reads their values, because
 * GNU tar does, and the hard invariant is that the two agree. */
static int blank_field(const char *p, size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (p[i] != ' ' && p[i] != '\t')
			return 0;
	return 1;
}

/* The checksum is the unsigned sum of all 512 header bytes *with the 8-byte
 * checksum field itself treated as ASCII spaces* -- it has to be, since you
 * cannot include a value in the sum you are computing to produce it.  Historic
 * tars signed-extended the bytes, so verification accepts either sum. */
static void chksums(const struct tarhdr *h, unsigned *uns, int *sgn)
{
	const unsigned char *b = (const unsigned char *)h;
	unsigned u = 0;
	int s = 0;
	for (size_t i = 0; i < BLK; i++) {
		int c = (i >= 148 && i < 156) ? ' ' : (int)b[i];
		u += (unsigned)c;
		s += (i >= 148 && i < 156) ? ' ' : (int)(signed char)b[i];
	}
	*uns = u;
	*sgn = s;
}

/* ---------------------------------------------------------- path handling */

/* Lexical rejection: an absolute path, or any ".." component, can only be an
 * attempt to write outside the destination.  There is no legitimate archive
 * that needs either, so we refuse instead of sanitising -- silently rewriting
 * paths is how extractors end up surprising people. */
static const char *path_unsafe(const char *p)
{
	if (!*p)
		return "empty name";
	if (p[0] == '/')
		return "absolute path";
	for (const char *s = p;;) {
		const char *e = strchr(s, '/');
		size_t n = e ? (size_t)(e - s) : strlen(s);
		if (n == 2 && s[0] == '.' && s[1] == '.')
			return "contains a \"..\" component";
		if (!e)
			break;
		s = e + 1;
	}
	return NULL;
}

/* Number of real directory components above the member itself. */
static int dir_depth(const char *p)
{
	int d = 0;
	for (const char *s = p;;) {
		const char *e = strchr(s, '/');
		if (!e)
			break;
		size_t n = (size_t)(e - s);
		if (n && !(n == 1 && s[0] == '.'))
			d++;
		s = e + 1;
	}
	return d;
}

/* A symlink is a stored path, so it can point anywhere -- including out of the
 * destination -- without any ".." appearing in the *member* name.  Walk the
 * target relative to the link's own directory and refuse if it ever climbs
 * above the extraction root.
 *
 * This is a lexical analysis and it is no longer the thing that stops the
 * escape.  It used to carry one of the marked deliberate shortcuts, and the
 * marker is spelled out nowhere in this paragraph on purpose: the
 * collection counts those comments by grepping for the token, so a sentence
 * mentioning it keeps the count where it was and the repository reads as
 * having a shortcut it no longer has.  That one's ceiling was the TOCTOU
 * window in the per-component lstat this function was backed by, and its
 * upgrade path was an fd-rooted walk with openat; that walk landed, with a
 * reproducer in t/run.sh rather than an argument, so the ceiling went with
 * it.  What is
 * left is a different question from safety: which archives GNU tar refuses.
 * The suite compares the answer against tar's in both directions, so this
 * function being stricter than tar is a failure here and not a hardening. */
static const char *link_escapes(const char *linkpath, const char *target)
{
	if (!*target)
		return "empty link target";
	if (target[0] == '/')
		return "absolute link target";
	int depth = dir_depth(linkpath);
	for (const char *s = target;;) {
		const char *e = strchr(s, '/');
		size_t n = e ? (size_t)(e - s) : strlen(s);
		if (n == 2 && s[0] == '.' && s[1] == '.') {
			if (--depth < 0)
				return "link target escapes destination";
		} else if (n && !(n == 1 && s[0] == '.')) {
			depth++;
		}
		if (!e)
			break;
		s = e + 1;
	}
	return NULL;
}

/* ustar splits a path over prefix[155] + '/' + name[100].  The split must land
 * exactly on a '/', neither half may be empty, and the reader rejoins with a
 * single '/'.  So a 150-byte path whose only slash is at byte 2 fits, and one
 * with no slash in the legal window does not fit at all -- which is precisely
 * the gap pax extended headers were invented to close. */
static int split_name(const char *p, char *name, char *prefix)
{
	size_t len = strlen(p);

	memset(name, 0, 100);
	memset(prefix, 0, 155);
	if (len <= 100) {
		memcpy(name, p, len);
		return 0;
	}
	size_t lo = len > 101 ? len - 101 : 1;
	size_t hi = len - 2 < 155 ? len - 2 : 155;
	for (size_t i = lo; i <= hi; i++) {
		if (p[i] != '/')
			continue;
		memcpy(prefix, p, i);
		memcpy(name, p + i + 1, len - i - 1);
		return 0;
	}
	return -1;		/* caller must emit a pax header */
}

/* ===================================================================== */
/* create								 */
/* ===================================================================== */

struct hl {			/* seen hard-linkable inodes */
	dev_t dev;
	ino_t ino;
	char *name;
};
static struct hl *hls;
static size_t nhl, caphl;
static unsigned pax_seq;

static void pad_to_block(uint64_t written)
{
	static const char zeros[BLK];
	size_t r = (size_t)(written % BLK);
	if (r)
		xwrite(afd, zeros, BLK - r);
}

static void finish_header(struct tarhdr *h)
{
	unsigned u;
	int s;
	memcpy(h->magic, "ustar", 6);
	memcpy(h->version, "00", 2);
	memset(h->chksum, ' ', 8);
	chksums(h, &u, &s);
	/* GNU writes six octal digits, NUL, space.  Everything reads that. */
	char tmp[8];
	snprintf(tmp, sizeof tmp, "%06o", u & 0777777);
	memcpy(h->chksum, tmp, 7);
	h->chksum[7] = ' ';
	xwrite(afd, h, BLK);
}

/* Emit a pax extended header member carrying one or more "key=value" records
 * for the member that follows it. */
static void write_pax(const char *forname, const char *path, const char *link)
{
	char *buf = NULL;
	size_t len = 0, cap = 0;

	const char *keys[2] = { "path", "linkpath" };
	const char *vals[2] = { path, link };

	for (int k = 0; k < 2; k++) {
		if (!vals[k])
			continue;
		/* A pax record is "<len> <key>=<value>\n" where <len> counts
		 * the length field itself, so it is self-referential: grow the
		 * digit count until it stops changing. */
		size_t body = strlen(keys[k]) + 1 + strlen(vals[k]) + 2; /* " k=v\n" minus digits */
		size_t total = body, prev;
		do {
			prev = total;
			char d[24];
			int nd = snprintf(d, sizeof d, "%zu", prev);
			total = body + (size_t)nd;
		} while (total != prev);
		if (len + total + 1 > cap) {
			cap = (len + total + 1) * 2;
			buf = realloc(buf, cap);
			if (!buf)
				die("out of memory");
		}
		len += (size_t)snprintf(buf + len, cap - len, "%zu %s=%s\n",
					total, keys[k], vals[k]);
	}

	struct tarhdr h;
	memset(&h, 0, sizeof h);
	/* Name is cosmetic -- readers key off typeflag 'x' -- but mimic GNU so
	 * a human reading `tar -tvf` output recognises it. */
	const char *base = strrchr(forname, '/');
	base = base ? base + 1 : forname;
	snprintf(h.name, sizeof h.name, "PaxHeaders.%u/%.60s", pax_seq++, base);
	put_num(h.mode, 8, 0644);
	put_num(h.uid, 8, 0);
	put_num(h.gid, 8, 0);
	put_num(h.size, 12, len);
	put_num(h.mtime, 12, 0);
	h.typeflag = T_PAX;
	finish_header(&h);
	xwrite(afd, buf, len);
	pad_to_block(len);
	free(buf);
}

static void write_member(const char *path, const struct stat *st, int type,
			 const char *link, uint64_t size)
{
	struct tarhdr h;
	char name[100], prefix[155];
	const char *paxpath = NULL, *paxlink = NULL;

	if (split_name(path, name, prefix) < 0) {
		paxpath = path;
		/* Still store a truncated best-effort name: readers that ignore
		 * pax get something, and GNU tar's own output does the same. */
		memset(name, 0, 100);
		memcpy(name, path, 99);
	}
	if (link && strlen(link) > 100)
		paxlink = link;
	if (paxpath || paxlink)
		write_pax(path, paxpath, paxlink);

	memset(&h, 0, sizeof h);
	memcpy(h.name, name, 100);
	memcpy(h.prefix, prefix, 155);
	put_num(h.mode, 8, (uint64_t)(st->st_mode & 07777));
	put_num(h.uid, 8, (uint64_t)st->st_uid);
	put_num(h.gid, 8, (uint64_t)st->st_gid);
	put_num(h.size, 12, size);
	/* Pre-epoch mtimes would need the negative base-256 form; clamp. */
	put_num(h.mtime, 12, st->st_mtime < 0 ? 0 : (uint64_t)st->st_mtime);
	h.typeflag = (char)type;
	if (link)
		memcpy(h.linkname, link, strlen(link) > 100 ? 100 : strlen(link));

	struct passwd *pw = getpwuid(st->st_uid);
	struct group *gr = getgrgid(st->st_gid);
	if (pw)
		snprintf(h.uname, sizeof h.uname, "%s", pw->pw_name);
	if (gr)
		snprintf(h.gname, sizeof h.gname, "%s", gr->gr_name);
	if (type == T_CHR || type == T_BLK) {
		put_num(h.devmajor, 8, (uint64_t)major(st->st_rdev));
		put_num(h.devminor, 8, (uint64_t)minor(st->st_rdev));
	}
	finish_header(&h);
}

/* A data buffer sized to the bytes that will actually pass through it, up to
 * 64 KiB, rather than a fixed 64 KiB array.  The size is not a performance
 * question, it is whether a read one byte past the data can be seen: a
 * 6-byte member copied through `static char buf[1 << 16]` leaves that read
 * 65530 bytes inside a live allocation, where no sanitiser has anything to
 * report.  Twenty-four buffers of this shape have been found across this
 * collection and `make overread` is what keeps this one honest. */
static char *databuf(uint64_t size, size_t *cap)
{
	*cap = size < (1u << 16) ? (size_t)size : (size_t)(1u << 16);
	return xmalloc(*cap);
}

static void copy_file_data(const char *path, uint64_t size)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) {
		warn_("%s: %s", path, strerror(errno));
		/* Header already promised `size` bytes; keep the stream valid. */
		failures++;
	}
	/* shortcut: a plain 64 KiB read/write loop -- no copy_file_range, no
	 * SEEK_HOLE probing, so a sparse 9 GiB file becomes 9 GiB of literal
	 * zeros in the archive.  Ceiling: archiving VM images or DB files is
	 * absurdly wasteful.  Upgrade path: GNU/pax sparse members, which needs
	 * a format change, not just an I/O change -- see PLAN.md Milestone 1. */
	size_t cap;
	char *buf = databuf(size, &cap);
	uint64_t left = size;
	while (left) {
		size_t want = left > cap ? cap : (size_t)left;
		size_t got = fd < 0 ? 0 : xread(fd, buf, want);
		if (got < want) {
			memset(buf + got, 0, want - got);
			if (fd >= 0) {
				warn_("%s: file shrank while reading, padding", path);
				failures++;
				close(fd);
				fd = -1;
			}
		}
		xwrite(afd, buf, want);
		left -= want;
	}
	free(buf);
	if (fd >= 0)
		close(fd);
	pad_to_block(size);
}

static void add_path(const char *path);

static void add_dir(const char *path)
{
	DIR *d = opendir(path);
	if (!d) {
		warn_("%s: %s", path, strerror(errno));
		failures++;
		return;
	}
	/* Collect and sort so archives are reproducible; readdir order is not. */
	char **names = NULL;
	size_t n = 0, cap = 0;
	struct dirent *de;
	while ((de = readdir(d))) {
		if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
			continue;
		if (n == cap) {
			cap = cap ? cap * 2 : 16;
			names = realloc(names, cap * sizeof *names);
			if (!names)
				die("out of memory");
		}
		names[n++] = xstrdup(de->d_name);
	}
	closedir(d);
	/* shortcut: insertion sort, O(n^2).  Ceiling: a directory with ~100k
	 * entries starts to drag.  Upgrade path: qsort(3) with a strcmp
	 * comparator -- one line, done the day someone notices. */
	for (size_t i = 0; i < n; i++)
		for (size_t j = i; j && strcmp(names[j - 1], names[j]) > 0; j--) {
			char *t = names[j - 1];
			names[j - 1] = names[j];
			names[j] = t;
		}
	size_t pl = strlen(path);
	int slash = pl && path[pl - 1] == '/';
	for (size_t i = 0; i < n; i++) {
		char *sub = xmalloc(pl + strlen(names[i]) + 2);
		sprintf(sub, "%s%s%s", path, slash ? "" : "/", names[i]);
		add_path(sub);
		free(sub);
		free(names[i]);
	}
	free(names);
}

static void add_path(const char *path)
{
	struct stat st;
	if (lstat(path, &st) < 0) {
		warn_("%s: %s", path, strerror(errno));
		failures++;
		return;
	}

	/* Hard links: the second and later names for an inode become type '1'
	 * members whose linkname is the first name we stored. */
	if (!S_ISDIR(st.st_mode) && st.st_nlink > 1) {
		for (size_t i = 0; i < nhl; i++)
			if (hls[i].dev == st.st_dev && hls[i].ino == st.st_ino) {
				if (opt_v) {
					char *qp = qname(path);
					char *ql = qname(hls[i].name);
					printf("%s link to %s\n", qp, ql);
					free(qp);
					free(ql);
				}
				write_member(path, &st, T_LNK, hls[i].name, 0);
				return;
			}
		if (nhl == caphl) {
			caphl = caphl ? caphl * 2 : 32;
			hls = realloc(hls, caphl * sizeof *hls);
			if (!hls)
				die("out of memory");
		}
		hls[nhl].dev = st.st_dev;
		hls[nhl].ino = st.st_ino;
		hls[nhl].name = xstrdup(path);
		nhl++;
	}

	if (opt_v) {
		char *qp = qname(path);
		printf("%s%s\n", qp, S_ISDIR(st.st_mode) ? "/" : "");
		free(qp);
	}

	if (S_ISDIR(st.st_mode)) {
		/* Directory members carry a trailing '/' by convention; some
		 * readers rely on it to tell a dir from a zero-length file. */
		size_t l = strlen(path);
		char *p = xmalloc(l + 2);
		memcpy(p, path, l);
		if (l && path[l - 1] != '/')
			p[l++] = '/';
		p[l] = '\0';
		write_member(p, &st, T_DIR, NULL, 0);
		free(p);
		add_dir(path);
	} else if (S_ISLNK(st.st_mode)) {
		/* The link's own length, not PATH_MAX: a 10-byte target read
		 * into a 4096-byte array puts a read past the end of the data
		 * safely inside a live object, which is the one case the
		 * sanitiser cannot see.  No slack either: the target plus its
		 * NUL fills the allocation exactly, and a target that grew
		 * between the lstat and the readlink fills the buffer to the
		 * last byte, which is how it is caught rather than silently
		 * truncated. */
		size_t cap = (size_t)st.st_size + 1;
		char *tgt = xmalloc(cap);
		ssize_t r = readlink(path, tgt, cap);
		if (r < 0) {
			warn_("%s: %s", path, strerror(errno));
			failures++;
			free(tgt);
			return;
		}
		if ((size_t)r == cap) {
			warn_("%s: link target grew while reading, skipped",
			      path);
			failures++;
			free(tgt);
			return;
		}
		tgt[r] = '\0';
		write_member(path, &st, T_SYM, tgt, 0);
		free(tgt);
	} else if (S_ISREG(st.st_mode)) {
		write_member(path, &st, T_REG, NULL, (uint64_t)st.st_size);
		copy_file_data(path, (uint64_t)st.st_size);
	} else if (S_ISFIFO(st.st_mode)) {
		write_member(path, &st, T_FIFO, NULL, 0);
	} else if (S_ISCHR(st.st_mode)) {
		write_member(path, &st, T_CHR, NULL, 0);
	} else if (S_ISBLK(st.st_mode)) {
		write_member(path, &st, T_BLK, NULL, 0);
	} else {
		warn_("%s: unsupported file type, skipped", path);
		failures++;
	}
}

static void do_create(int argc, char **argv)
{
	static const char zeros[BLK];
	if (argc == 0)
		die("create: no input paths");
	for (int i = 0; i < argc; i++) {
		/* Strip trailing slashes so member names stay canonical. */
		char *p = xstrdup(argv[i]);
		size_t l = strlen(p);
		while (l > 1 && p[l - 1] == '/')
			p[--l] = '\0';
		add_path(p);
		free(p);
	}
	/* An archive ends with two 512-byte zero blocks.  One is ambiguous with
	 * a corrupt header; two is the agreed end-of-archive marker, and real
	 * tars often pad further to the blocking factor (we do not). */
	xwrite(afd, zeros, BLK);
	xwrite(afd, zeros, BLK);
}

/* ===================================================================== */
/* read: list and extract						 */
/* ===================================================================== */

/* Extraction is rooted at a directory fd, and every file operation in it is
 * an *at call relative to the parent directory this function opens.
 *
 * It replaces a walk that lstat'd each component and then let open(2) resolve
 * the whole path again, which is correct about the state it saw and says
 * nothing about the state at the moment of the open.  That window is not
 * theoretical and did not need a scheduler trick to show: an archive of the
 * directory "a" and then the member "a/f", fed through a pipe so the data
 * arrives late, lets a writer in the destination replace "a" with a symlink
 * to somewhere outside while tarx is blocked on the member's data.  The
 * deferred chmod at the end of extraction then followed it and set the mode
 * of a directory outside the destination, exit 0 and no diagnostic.
 *
 * An fd names an inode, so nothing swapped at a path afterwards can
 * redirect an operation already relative to it, and O_NOFOLLOW on every
 * component means a component that IS a symlink is refused rather than
 * traversed.  `walked` counts the components opened this way: the harness
 * reads it back through strace, because a second implementation that is not
 * actually wired in agrees with the first about everything. */
static int rootfd = -1;
static unsigned long walked;

/* Linux answers O_DIRECTORY|O_NOFOLLOW on a symlink that points at a
 * directory with ENOTDIR rather than ELOOP, so which of the two things is in
 * the way is read back rather than inferred from the errno. */
static int is_symlink_at(int dfd, const char *comp)
{
	struct stat st;
	return fstatat(dfd, comp, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
	    S_ISLNK(st.st_mode);
}

/* Open the parent directory of `rel` relative to the root, creating missing
 * components when `create` is set.  Returns a fd the caller closes, with
 * *base set to a copy of the last component, or -1 having refused.  `member`
 * is the name to put in that refusal, which is the name as the archive gave
 * it rather than the stripped one. */
/* `make nofollow` compiles the descent below without O_NOFOLLOW and requires
 * the escape to happen, which is the only way to tell an openat walk that
 * cannot be redirected from one that merely has not been.  It reproduces GNU
 * tar's own defect inside tarx: follow a symlink that was already in the
 * destination and the member lands outside it. */
#ifdef TARX_PLANT_FOLLOW
#define DESCEND_NOFOLLOW 0
#else
#define DESCEND_NOFOLLOW O_NOFOLLOW
#endif

static int open_parent(const char *rel, const char *member, char **base,
		       int create)
{
	char *tmp = xstrdup(rel);
	size_t l = strlen(tmp);
	while (l > 1 && tmp[l - 1] == '/')	/* a directory member's own '/' */
		tmp[--l] = '\0';
	int dfd = dup(rootfd);
	if (dfd < 0)
		die("dup: %s", strerror(errno));
	char *p = tmp;
	for (;;) {
		char *slash = strchr(p, '/');
		if (!slash)
			break;
		*slash = '\0';
		/* "" from a doubled slash and "." from "./a" or "b/./c" are
		 * components GNU tar walks straight past, and the archive of
		 * lookalike names in the harness holds both. */
		if (*p && !(p[0] == '.' && p[1] == '\0')) {
			int nfd = openat(dfd, p, O_RDONLY | O_DIRECTORY |
					 DESCEND_NOFOLLOW | O_CLOEXEC);
			walked++;
			if (nfd < 0 && errno == ENOENT && create) {
				if (mkdirat(dfd, p, 0755) < 0 &&
				    errno != EEXIST) {
					warn_("mkdir %s: %s", rel,
					      strerror(errno));
					failures++;
					close(dfd);
					free(tmp);
					return -1;
				}
				nfd = openat(dfd, p, O_RDONLY | O_DIRECTORY |
					     DESCEND_NOFOLLOW | O_CLOEXEC);
				walked++;
			}
			if (nfd < 0) {
				int err = errno;
				if (err == ELOOP || err == ENOTDIR)
					refuse(member, is_symlink_at(dfd, p)
					       ? "parent component is a symlink"
					       : "parent component is not a directory");
				else {
					warn_("%s: %s", rel, strerror(err));
					failures++;
				}
				close(dfd);
				free(tmp);
				return -1;
			}
			close(dfd);
			dfd = nfd;
		}
		p = slash + 1;
	}
	*base = xstrdup(*p ? p : ".");
	free(tmp);
	return dfd;
}

struct defer {			/* dir modes/times applied after the contents */
	char *path;
	mode_t mode;
	time_t mtime;
};
static struct defer *defs;
static size_t ndef, capdef;

static void defer_dir(const char *path, mode_t mode, time_t mtime)
{
	if (ndef == capdef) {
		capdef = capdef ? capdef * 2 : 32;
		defs = realloc(defs, capdef * sizeof *defs);
		if (!defs)
			die("out of memory");
	}
	defs[ndef].path = xstrdup(path);
	defs[ndef].mode = mode;
	defs[ndef].mtime = mtime;
	ndef++;
}

/* An archive is untrusted input, so honouring its setuid/setgid/sticky bits
 * would let it hand an unprivileged extractor a setuid file it did not ask for.
 * GNU tar drops those bits unless you pass -p or are root; we match that -- the
 * oracle caught us restoring 04755 where GNU restored 0755, and GNU is right.
 *
 * shortcut: we do NOT additionally apply umask, so the ordinary 0777 bits come
 * back exactly (what `tar -p` does) rather than being masked (what plain `tar`
 * does).  Ceiling: a 0666 file extracted by tarx is 0666, by GNU tar 0644.
 * Upgrade path: a -p flag that selects between the two, which is the only
 * reason to have the flag at all. */
static mode_t safe_mode(uint64_t m)
{
	static int root = -1;
	if (root < 0)
		root = geteuid() == 0;
	return (mode_t)(m & (root ? 07777 : 00777));
}

/* mtime on a name relative to its parent's fd, never following a symlink. */
static void set_times_at(int pfd, const char *base, time_t mtime)
{
	struct timespec ts[2];
	ts[0].tv_sec = mtime;
	ts[0].tv_nsec = 0;
	ts[1] = ts[0];
	utimensat(pfd, base, ts, AT_SYMLINK_NOFOLLOW);
}

/* ... and on an open fd, which cannot be redirected at all. */
static void set_times_fd(int fd, time_t mtime)
{
	struct timespec ts[2];
	ts[0].tv_sec = mtime;
	ts[0].tv_nsec = 0;
	ts[1] = ts[0];
	futimens(fd, ts);
}

static void flush_defers(void)
{
	/* Reverse order: a parent may be mode 0500, so children must be done.
	 *
	 * The directory is re-opened by walking its name from the root with
	 * O_NOFOLLOW on every component, and the mode and mtime are set on
	 * that fd.  This is where the TOCTOU escape was: `chmod(path)` at the
	 * end of extraction follows a symlink, and a writer in the
	 * destination has the whole of the extraction to put one where a
	 * directory used to be.  Measured, with a pipe for a clock: a
	 * directory outside the destination went from 0777 to the archive's
	 * 0700, exit 0, nothing said.  A swapped component now ends the walk
	 * with ELOOP and the member is refused. */
	for (size_t i = ndef; i-- > 0;) {
		char *base = NULL;
		int pfd = open_parent(defs[i].path, defs[i].path, &base, 0);
		if (pfd >= 0) {
			int dfd = openat(pfd, base, O_RDONLY | O_DIRECTORY |
					 O_NOFOLLOW | O_CLOEXEC);
			walked++;
			if (dfd < 0) {
				int err = errno;
				if ((err == ELOOP || err == ENOTDIR) &&
				    is_symlink_at(pfd, base))
					refuse(defs[i].path,
					       "directory was replaced by a symlink during extraction");
				else {
					warn_("%s: %s", defs[i].path,
					      strerror(err));
					failures++;
				}
			} else {
				if (fchmod(dfd, defs[i].mode) < 0) {
					warn_("chmod %s: %s", defs[i].path,
					      strerror(errno));
					failures++;
				}
				set_times_fd(dfd, defs[i].mtime);
				close(dfd);
			}
			close(pfd);
			free(base);
		}
		free(defs[i].path);
	}
	ndef = 0;
}

static void mode_str(mode_t m, int type, char out[11])
{
	static const char *rwx[8] = { "---", "--x", "-w-", "-wx",
		"r--", "r-x", "rw-", "rwx"
	};
	out[0] = type == T_DIR ? 'd' : type == T_SYM ? 'l' :
	    type == T_LNK ? 'h' : type == T_FIFO ? 'p' :
	    type == T_CHR ? 'c' : type == T_BLK ? 'b' : '-';
	memcpy(out + 1, rwx[(m >> 6) & 7], 3);
	memcpy(out + 4, rwx[(m >> 3) & 7], 3);
	memcpy(out + 7, rwx[m & 7], 3);
	if (m & 04000)
		out[3] = (m & 0100) ? 's' : 'S';
	if (m & 02000)
		out[6] = (m & 010) ? 's' : 'S';
	/* The third of the three, which was missing: GNU tar lists a sticky
	 * mode-1700 directory as drwx-----T and tarx listed drwx------.  Two
	 * of the three bits had a line here and the sticky bit never did,
	 * because the only member in the fixture tree carrying any of them is
	 * a setuid regular file. */
	if (m & 01000)
		out[9] = (m & 01) ? 't' : 'T';
	out[10] = '\0';
}

/* ------------------------------------------------------- sparse members */

/* GNU tar has written four different sparse encodings and the installed tar
 * can still produce all four, so all four are read here:
 *
 *   old GNU (typeflag 'S', --format=gnu|oldgnu).  The map lives in the bytes
 *     the ustar `prefix` field would occupy: four (offset, numbytes) pairs at
 *     386, an `isextended` flag at 482, the apparent size at 483, and further
 *     blocks of 21 pairs each when the flag is set.
 *   pax 0.0 (--format=posix --sparse-version=0.0).  GNU.sparse.size plus
 *     repeated GNU.sparse.offset / GNU.sparse.numbytes record pairs.
 *   pax 0.1.  GNU.sparse.map=off,len,off,len,... in one record, and the real
 *     member name in GNU.sparse.name (the header name is a decoy under
 *     ./GNUSparseFile.<pid>/).
 *   pax 1.0.  Only GNU.sparse.major/minor/name/realsize in the header; the
 *     map itself is decimal ASCII at the START OF THE MEMBER DATA, padded to
 *     a block boundary.
 *
 * In every case the header `size` field is the number of bytes actually
 * stored, and the apparent size is carried separately.  Holes are never
 * stored, so the member data is just the data extents end to end.
 *
 * shortcut: reading only.  `tarx -c` still writes every hole out as literal
 * zeros, so a sparse member read here and written back is dense.  Upgrade
 * path: probe the source file with SEEK_HOLE/SEEK_DATA and emit 1.0.
 *
 * shortcut: a format-0.1 map arrives in a single pax record and the record is
 * buffered whole, so the map of a member fragmented into more extents than
 * there is memory for is refused rather than misread; SP_MAX below caps the
 * extent count at a million in any case.  Upgrade path: stream the pax
 * payload instead of buffering it whole. */

/* A hostile archive picks this count.  16 bytes each, so a million entries is
 * 16 MB: large enough for any real image, small enough not to be a weapon. */
#define SP_MAX (1u << 20)

struct sp_ent {
	uint64_t off, len;
};

struct smap {
	struct sp_ent *e;
	size_t n, cap;
	uint64_t real;		/* apparent size, as the header declares it */
	uint64_t end;		/* apparent size, as the MAP has it: see sp_add */
	int have;		/* this member is sparse */
	int v1;			/* GNU.sparse.major=1: map is in the data */
};

static void sp_add(struct smap *m, uint64_t off, uint64_t len)
{
	if (off > UINT64_MAX - len)
		die("sparse extent at %llu overflows", (unsigned long long)off);
	/* Where the file ENDS is the map's business and not the header's.  GNU
	 * tar writes a zero-length extent at the apparent end of every sparse
	 * member it produces, and that marker is what puts a trailing hole
	 * back; it extracts to the end of the last extent it collected and
	 * ignores the declared apparent size entirely.  tarx used to
	 * ftruncate to the declared size, which agrees on every archive GNU
	 * tar writes, the marker sitting exactly there, and disagrees on every
	 * one where it does not: 4096 bytes against GNU tar's 512, measured
	 * for an old-GNU 'S' map, a pax 0.1 map and a pax 1.0 map alike.
	 *
	 * A zero-length extent holds no data, so there is nothing else to
	 * record about it. */
	if (off + len > m->end)
		m->end = off + len;
	if (len == 0)
		return;
	if (m->n == SP_MAX)
		die("sparse map of more than %u extents", SP_MAX);
	if (m->n == m->cap) {
		m->cap = m->cap ? m->cap * 2 : 8;
		m->e = realloc(m->e, m->cap * sizeof *m->e);
		if (!m->e)
			die("out of memory");
	}
	m->e[m->n].off = off;
	m->e[m->n].len = len;
	m->n++;
}

/* An extent that runs past the apparent size is what GNU tar calls an
 * "invalid sparse archive member", and it exits 2 rather than extracting it.
 * tarx has to agree: the alternative, widening the apparent size to fit, is
 * letting a hostile archive decide how large a file we create. */
static void sp_check(const struct smap *m, const char *path)
{
	for (size_t k = 0; k < m->n; k++)
		if (m->e[k].off > m->real ||
		    m->e[k].len > m->real - m->e[k].off)
			die("%s: invalid sparse archive member", path);
}

static void sp_reset(struct smap *m)
{
	free(m->e);
	memset(m, 0, sizeof *m);
}

/* Pull the (offset, numbytes) pairs out of a raw block at `base`, up to `cnt`
 * of them, each 12 + 12 bytes of the usual octal-or-base-256 encoding.
 * Returns 0 if the map ENDED inside this block, 1 if it ran to the end of it.
 *
 * A slot whose numbytes field starts with a NUL ends the map, and nothing
 * past it is looked at, not even the offset sitting beside it in the same
 * slot.  That is GNU tar's rule, measured against tar 1.35 rather than read
 * off a format description; tarx parsed all 4 header slots and all 21 slots
 * of every continuation block and refused the member if any of them held
 * something that is not a number.  38 of the 1024 bytes of a real 'S' header
 * and its continuation block are bytes GNU tar reads an archive with and
 * tarx did not.
 *
 * A numbytes field of ASCII zeros is a different thing: a real zero-length
 * extent, which is what GNU tar writes at the end of a map, and it does not
 * end anything. */
static int sp_pairs(struct smap *m, const char *base, size_t cnt)
{
	for (size_t i = 0; i < cnt; i++) {
		const char *p = base + i * 24;
		uint64_t off, len;
		if (p[12] == '\0')
			return 0;
		if (get_num(p, 12, &off) < 0 || get_num(p + 12, 12, &len) < 0)
			die("bad sparse map entry");
		sp_add(m, off, len);
	}
	return 1;
}

/* An old-GNU 'S' header, plus however many continuation blocks it chains to.
 * The continuation blocks sit in the stream between the header and the data,
 * so this must run while listing as well as while extracting or everything
 * after this member is read at the wrong offset. */
static void sp_from_hdr(struct smap *m, const struct tarhdr *h)
{
	const char *p = (const char *)h;
	uint64_t real;

	if (get_num(p + 483, 12, &real) < 0)
		die("bad sparse realsize field");
	m->have = 1;
	m->real = real;
	/* The chain is followed only while the map is still running.  GNU tar
	 * stops at the terminator and then does not consume the continuation
	 * block either, so a header whose map ends early while `isextended` is
	 * set desynchronises the stream for both readers and both refuse what
	 * they find next.  Consuming the block anyway made tarx read an
	 * archive GNU tar exits 2 on. */
	if (!sp_pairs(m, p + 386, 4))
		return;

	int ext = (unsigned char)p[482];
	while (ext) {
		char blk[BLK];
		if (xread(afd, blk, BLK) != BLK)
			die("unexpected end of archive in a sparse map");
		if (!sp_pairs(m, blk, 21))
			return;
		ext = (unsigned char)blk[504];
	}
}

/* "off,len,off,len,..." -- the GNU.sparse.map record of format 0.1. */
static void sp_from_list(struct smap *m, const char *v)
{
	while (*v) {
		uint64_t num[2];
		for (int k = 0; k < 2; k++) {
			if (*v < '0' || *v > '9')
				die("bad GNU.sparse.map record");
			uint64_t x = 0;
			while (*v >= '0' && *v <= '9') {
				if (x > UINT64_MAX / 10 - 9)
					die("bad GNU.sparse.map record");
				x = x * 10 + (uint64_t)(*v++ - '0');
			}
			num[k] = x;
			if (k == 0) {
				if (*v != ',')
					die("bad GNU.sparse.map record");
				v++;
			}
		}
		sp_add(m, num[0], num[1]);
		if (*v == ',')
			v++;
		else if (*v)
			die("bad GNU.sparse.map record");
	}
}

/* What the pax records of one member override.  A keyword that did not arrive
 * leaves its field NULL, -1 or its have_ flag clear, and the fixed header
 * field is used instead.  mtime needs a flag rather than a sentinel because a
 * negative mtime is a real value GNU tar writes for a pre-epoch file. */
struct pax {
	char *path;		/* path= */
	char *link;		/* linkpath= */
	int64_t size;		/* size=, -1 when absent */
	int64_t mtime;		/* mtime= */
	int have_mtime;
	int64_t uid, gid;	/* uid=, gid=, -1 when absent */
	char *uname, *gname;	/* uname=, gname= */
};

/* A pax numeric value is a decimal string, optionally with a fraction for the
 * time keywords.  GNU tar reports a malformed or out-of-range one and then
 * uses the fixed field (measured: it exits 2 and still lists the member), so
 * this returns -1 and the caller does the same rather than dying. */
static int pax_int(const char *v, int64_t *out, int frac_ok)
{
	errno = 0;
	char *e;
	long long n = strtoll(v, &e, 10);
	if (errno || e == v || (*e && !(frac_ok && *e == '.')))
		return -1;
	*out = (int64_t)n;
	return 0;
}

/* Parse "<len> <key>=<value>\n" records.  `len` includes itself, so a record
 * can claim a length that runs off the end of the buffer -- check every step.
 *
 * A framing error is a refusal, not a silent stop.  Each of the checks below
 * used to `return`, keeping whatever had been parsed and exiting 0, and GNU
 * tar reports "Malformed extended header" and exits 2 for every one of them:
 * nine shapes measured against tar 1.35, all nine readable to tarx.  It also
 * had no check that a record ENDS in a newline, and that one lost data rather
 * than a verdict: a record saying 15 where its bytes are 16 long made
 * "path=renamed" into "rename", a path one byte short with nothing said.
 *
 * What GNU tar does with the records BEFORE the bad one is apply them, so the
 * listing still shows a name an earlier path= record set, and only the exit
 * status says the header was broken.  Measured, because discarding the whole
 * header is the other plausible reading and it is the wrong one.
 *
 * The padding rule is measured too: a run of spaces and NULs after the last
 * record is padding and skipped without complaint, anything else there is a
 * missing length.  Found by pointing the mutation sweep at the one block it
 * had only ever hit by chance, 14 times in 1000 flips over 28 KiB. */
static void parse_pax(const char *buf, size_t n, struct pax *px,
		      struct smap *sp)
{
	size_t i = 0;
	uint64_t pend_off = 0;
	int pend = 0;
	while (i < n) {
		/* Spaces and NULs between the records are padding. */
		while (i < n && (buf[i] == ' ' || buf[i] == '\0'))
			i++;
		if (i == n)
			break;
		size_t start = i, len = 0;
		while (i < n && buf[i] >= '0' && buf[i] <= '9') {
			if (len > PAX_LEN_MAX)
				goto malformed;
			len = len * 10 + (size_t)(buf[i++] - '0');
		}
		if (i == start)
			goto malformed;	/* no length */
		if (len < i - start + 1 || start + len > n)
			goto malformed;	/* a length out of range */
		if (buf[i] != ' ')
			goto malformed;	/* no blank after the length */
		i++;
		size_t end = start + len;	/* points just past the '\n' */
		const char *eq = memchr(buf + i, '=', end - i);
		if (!eq)
			goto malformed;	/* no equal sign */
		if (buf[end - 1] != '\n')
			goto malformed;	/* the record does not end in one */
		size_t klen = (size_t)(eq - (buf + i));
		const char *v = eq + 1;
		size_t vlen = end - 1 - (size_t)(v - buf);	/* drop trailing \n */
		char *val = xmalloc(vlen + 1);
		memcpy(val, v, vlen);
		val[vlen] = '\0';
		const char *k = buf + i;
#define KEY(lit) (klen == sizeof(lit) - 1 && !memcmp(k, lit, sizeof(lit) - 1))
		if (KEY("path")) {
			free(px->path);
			px->path = val;
		} else if (KEY("linkpath")) {
			free(px->link);
			px->link = val;
		} else if (KEY("size")) {
			/* Not optional, and not only for the absurdly large.
			 * `tar --format=posix` writes size= for any member
			 * over 8 GiB and leaves the fixed field ZERO, so
			 * ignoring this keyword does not round the size, it
			 * reads a 9 GiB file as an empty one and then parses
			 * its data as headers.  The fixed-field path is
			 * base-256, which is what `--format=gnu` uses and
			 * what the 9 GiB leg of the suite was testing. */
			errno = 0;
			char *endp;
			unsigned long long u = strtoull(val, &endp, 10);
			if (errno || endp == val || *endp)
				die("bad pax size= record");
			px->size = (int64_t)u;
			free(val);
		} else if (KEY("mtime")) {
			/* Same shape as size=, and the same reason it is not
			 * optional: `--format=posix` writes mtime= and leaves
			 * the fixed field ZERO for a time the field cannot
			 * hold, so ignoring the record does not lose the
			 * fraction, it reads 4505-02-05 and 1969-12-20 as
			 * 1970-01-01.  The fraction itself is dropped, which
			 * is a documented non-goal, and that is a real loss
			 * of precision rather than of the value. */
			int64_t t;
			if (pax_int(val, &t, 1) < 0) {
				warn_("malformed pax mtime record: %s", val);
				failures++;
			} else {
				px->mtime = t;
				px->have_mtime = 1;
			}
			free(val);
		} else if (KEY("uname") || KEY("gname")) {
			/* The fixed field is 32 bytes and GNU tar truncates
			 * an owner name to fit it, then writes the whole name
			 * in a record.  It lists the record's name, so a
			 * 40-byte owner was listed as 31 bytes.  The record
			 * wins even over an empty fixed field, where the uid
			 * would otherwise be listed. */
			char **slot = KEY("uname") ? &px->uname : &px->gname;
			free(*slot);
			*slot = val;
		} else if (KEY("uid") || KEY("gid")) {
			/* `--format=posix` writes these and zeroes the fixed
			 * field for an id over 2097151, the most 7 octal
			 * digits hold.  They reach the listing only through
			 * an empty uname/gname, which is also how GNU tar
			 * uses them, and nowhere else: tarx never chowns.
			 * GNU tar's accepted range is 0..4294967295, its own
			 * uid_t, and it reports anything outside that and
			 * falls back to the fixed field (measured, including
			 * the negative case). */
			int64_t id;
			if (pax_int(val, &id, 0) < 0 || id < 0 ||
			    id > 4294967295LL) {
				warn_("pax %.*s record out of range: %s",
				      (int)klen, k, val);
				failures++;
			} else if (KEY("uid")) {
				px->uid = id;
			} else {
				px->gid = id;
			}
			free(val);
		} else if (KEY("GNU.sparse.name")) {
			/* 0.1 and 1.0 hide the member under
			 * ./GNUSparseFile.<pid>/ and put the real name here. */
			free(px->path);
			px->path = val;
		} else if (KEY("GNU.sparse.size") || KEY("GNU.sparse.realsize")) {
			sp->have = 1;
			sp->real = strtoull(val, NULL, 10);
			free(val);
		} else if (KEY("GNU.sparse.major")) {
			sp->have = 1;
			if (strtoul(val, NULL, 10) == 1)
				sp->v1 = 1;
			free(val);
		} else if (KEY("GNU.sparse.offset")) {
			sp->have = 1;
			pend_off = strtoull(val, NULL, 10);
			pend = 1;
			free(val);
		} else if (KEY("GNU.sparse.numbytes")) {
			sp->have = 1;
			if (!pend)
				die("GNU.sparse.numbytes without an offset");
			sp_add(sp, pend_off, strtoull(val, NULL, 10));
			pend = 0;
			free(val);
		} else if (KEY("GNU.sparse.map")) {
			sp->have = 1;
			sp_from_list(sp, val);
			free(val);
		} else {
			/* shortcut: atime, ctime, charset, comment, SCHILY.*
			 * and LIBARCHIVE.* are ignored, as is any unknown
			 * keyword, which is what pax says to do with one.
			 * Ceiling: no xattrs or ACLs, which arrive as
			 * SCHILY.xattr.* and are an item in PLAN.md; atime
			 * and ctime are not restored, which GNU tar does not
			 * do either without --atime-preserve. */
			free(val);
		}
#undef KEY
		i = end;
	}
	return;
malformed:
	/* The records already applied stay applied, which is what GNU tar
	 * does; the nonzero exit is the whole of the difference. */
	warn_("malformed pax extended header record");
	failures++;
}

/* Read `size` bytes of member data plus its block padding into a buffer. */
static char *read_data(uint64_t size, size_t *outn)
{
	/* What the member declares, with no ceiling of tarx's own: the
	 * allocation failing, or the archive ending early, is what refuses an
	 * implausible one, and both of those are clean deaths with a message.
	 * A 1.5 MiB `path=` record and a 1.5 MiB 'L' name are both read and
	 * listed by GNU tar and were both refused here. */
	if (size > SIZE_MAX - 1)
		die("header payload of %llu bytes does not fit in memory",
		    (unsigned long long)size);
	size_t n = (size_t)size;
	char *buf = xmalloc(n + 1);
	if (xread(afd, buf, n) != n)
		die("unexpected end of archive in header payload");
	buf[n] = '\0';
	size_t pad = (BLK - (n % BLK)) % BLK;
	char junk[BLK];
	if (pad)
		xread(afd, junk, pad);
	*outn = n;
	return buf;
}

static void skip_bytes(uint64_t total)
{
	/* The one 64 KiB buffer left, and deliberately: nothing ever reads
	 * what lands in it, so there is no "past the data" to be blind to.
	 * lseek would be faster but must work on pipes, so just read. */
	static char buf[1 << 16];
	while (total) {
		size_t want = total > sizeof buf ? sizeof buf : (size_t)total;
		if (xread(afd, buf, want) != want)
			die("unexpected end of archive");
		total -= want;
	}
}

static void skip_data(uint64_t size)
{
	skip_bytes(size + ((BLK - (size % BLK)) % BLK));
}

static void extract_data(int pfd, const char *base, const char *path,
			 uint64_t size, mode_t mode, time_t mtime)
{
	/* unlinkat() does not follow symlinks, so this both gives overwrite
	 * semantics and guarantees the O_EXCL open below cannot be aimed
	 * through a pre-existing link.  O_NOFOLLOW is belt and braces, and
	 * `base` is one component relative to pfd, so nothing in the path
	 * above it is resolved here at all. */
	if (unlinkat(pfd, base, 0) < 0 && errno != ENOENT && errno != EISDIR) {
		warn_("unlink %s: %s", path, strerror(errno));
		failures++;
	}
	int fd = openat(pfd, base,
			O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			0600);
	if (fd < 0) {
		warn_("%s: %s", path, strerror(errno));
		failures++;
		skip_data(size);
		return;
	}
	size_t cap;
	char *buf = databuf(size, &cap);
	uint64_t left = size;
	while (left) {
		size_t want = left > cap ? cap : (size_t)left;
		if (xread(afd, buf, want) != want)
			die("unexpected end of archive in %s", path);
#ifdef TARX_PLANT_OVERREAD
		/* Deliberate, and only in this build: `make overread`
		 * requires the sanitiser to report it.  A 64 KiB buffer
		 * holding a 6-byte member says nothing about it. */
		{ volatile char c = buf[want]; (void)c; }
#endif
		xwrite(fd, buf, want);
		left -= want;
	}
	free(buf);
	/* shortcut: no chown/fchown.  Ceiling: tarx cannot restore a system
	 * image -- everything lands owned by the extracting user.  Upgrade
	 * path: attempt fchown when geteuid()==0 (or --numeric-owner is given)
	 * and warn, not fail, on EPERM. */
	/* Mode and mtime on the fd rather than on the name: the file is
	 * already open, so there is no second resolution to race. */
	if (fchmod(fd, mode) < 0) {
		warn_("chmod %s: %s", path, strerror(errno));
		failures++;
	}
	set_times_fd(fd, mtime);
	close(fd);
	size_t pad = (size_t)((BLK - (size % BLK)) % BLK);
	if (pad) {
		char junk[BLK];
		xread(afd, junk, pad);
	}
}

/* The sparse-1.0 map is decimal ASCII at the front of the member data:
 * "<count>\n<off>\n<len>\n..." NUL-padded to a block boundary.  It is read a
 * block at a time because the archive may be a pipe. */
static uint64_t sp_read_v1(struct smap *m, uint64_t stored)
{
	char blk[BLK];
	size_t pos = BLK;
	uint64_t used = 0, cnt, v;
	int digits;

#define SP_NEXT(dst)							\
	do {								\
		v = 0;							\
		digits = 0;						\
		for (;;) {						\
			if (pos == BLK) {				\
				if (used + BLK > stored)		\
					die("truncated GNU sparse 1.0 map"); \
				if (xread(afd, blk, BLK) != BLK)	\
					die("unexpected end of archive in a sparse map"); \
				used += BLK;				\
				pos = 0;				\
			}						\
			char c = blk[pos++];				\
			if (c == '\n')					\
				break;					\
			if (c < '0' || c > '9' || v > UINT64_MAX / 10 - 9) \
				die("bad GNU sparse 1.0 map");		\
			v = v * 10 + (uint64_t)(c - '0');		\
			digits++;					\
		}							\
		if (!digits)						\
			die("bad GNU sparse 1.0 map");			\
		(dst) = v;						\
	} while (0)

	SP_NEXT(cnt);
	if (cnt > SP_MAX)
		die("sparse map of more than %u extents", SP_MAX);
	for (uint64_t i = 0; i < cnt; i++) {
		uint64_t off, len;
		SP_NEXT(off);
		SP_NEXT(len);
		sp_add(m, off, len);
	}
#undef SP_NEXT
	return used;
}

/* Write a sparse member: seek to each extent's offset, write its bytes, and
 * set the final length with ftruncate so a file that ENDS in a hole gets the
 * hole.  Whether the filesystem stores the gaps as holes is its business; the
 * bytes are identical either way. */
static void extract_sparse(int pfd, const char *base, const char *path,
			   uint64_t stored, uint64_t used,
			   struct smap *m, mode_t mode, time_t mtime)
{
	sp_check(m, path);
	if (unlinkat(pfd, base, 0) < 0 && errno != ENOENT && errno != EISDIR) {
		warn_("unlink %s: %s", path, strerror(errno));
		failures++;
	}
	int fd = openat(pfd, base,
			O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			0600);
	if (fd < 0) {
		warn_("%s: %s", path, strerror(errno));
		failures++;
		skip_bytes(stored - used +
			   ((BLK - (stored % BLK)) % BLK));
		return;
	}
	size_t cap;
	char *buf = databuf(stored, &cap);
	for (size_t k = 0; k < m->n; k++) {
		if (lseek(fd, (off_t)m->e[k].off, SEEK_SET) < 0)
			die("%s: seek to %llu: %s", path,
			    (unsigned long long)m->e[k].off, strerror(errno));
		uint64_t left = m->e[k].len;
		while (left) {
			size_t want = left > cap ? cap : (size_t)left;
			if (used + want > stored)
				die("%s: sparse map claims more data than the "
				    "member stores", path);
			if (xread(afd, buf, want) != want)
				die("unexpected end of archive in %s", path);
			xwrite(fd, buf, want);
			left -= want;
			used += want;
		}
	}
	free(buf);
	if (ftruncate(fd, (off_t)m->end) < 0) {
		warn_("ftruncate %s: %s", path, strerror(errno));
		failures++;
	}
	if (fchmod(fd, mode) < 0) {
		warn_("chmod %s: %s", path, strerror(errno));
		failures++;
	}
	set_times_fd(fd, mtime);
	close(fd);
	skip_bytes(stored - used + ((BLK - (stored % BLK)) % BLK));
}

static void do_read(int extract)
{
	struct pax px = { NULL, NULL, -1, 0, 0, -1, -1, NULL, NULL };
	struct smap sp = { NULL, 0, 0, 0, 0, 0, 0 };
	int saw_any = 0;

	/* The destination, after any -C chdir, as a fd.  Every extraction
	 * below is relative to it: see open_parent(). */
	if (extract) {
		rootfd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
		if (rootfd < 0)
			die("cannot open the destination directory: %s",
			    strerror(errno));
	}

	for (;;) {
		struct tarhdr h;
		size_t got = xread(afd, &h, BLK);
		if (got == 0) {
			/* No bytes at all: an empty file is not an archive,
			 * it has not even the two zero blocks.  tarx used to
			 * exit 0 on one, where GNU tar says "this does not
			 * look like a tar archive" and exits 2.  The malformed
			 * cases in the harness only required that nothing died
			 * on a signal, so nothing compared the verdict. */
			if (!saw_any)
				die("empty archive -- not a tar archive");
			warn_("archive ended without the two zero blocks");
			break;
		}
		if (got != BLK) {
			/* A partial block where a header belongs.  GNU tar
			 * reads one at offset 0 as "this does not look like a
			 * tar archive" and exits 2, and one after a member it
			 * has already listed as the end of the archive, exit
			 * 0, with no message.  tarx died either way, so it
			 * refused four truncated archives GNU tar lists
			 * without complaint.  A truncated member's DATA is
			 * still fatal in both, which is the case below. */
			if (!saw_any)
				die("truncated header (%zu bytes)", got);
			warn_("archive ended in a partial block, stopping");
			break;
		}

		int allzero = 1;
		for (size_t i = 0; i < BLK; i++)
			if (((char *)&h)[i]) {
				allzero = 0;
				break;
			}
		if (allzero) {
			/* First zero block: the second one confirms EOA. */
			struct tarhdr h2;
			size_t g2 = xread(afd, &h2, BLK);
			if (g2 == BLK) {
				for (size_t i = 0; i < BLK; i++)
					if (((char *)&h2)[i]) {
						warn_("data after a zero block, stopping");
						break;
					}
			}
			break;
		}
		saw_any = 1;

		unsigned u;
		int s;
		uint64_t cs;
		chksums(&h, &u, &s);
		if (get_num(h.chksum, 8, &cs) < 0 ||
		    ((uint64_t)u != cs && (uint64_t)s != cs))
			die("header checksum mismatch -- not a tar archive, or corrupt");

		if (blank_field(h.mode, 8) || blank_field(h.uid, 8) ||
		    blank_field(h.gid, 8) || blank_field(h.size, 12) ||
		    blank_field(h.mtime, 12))
			die("blanks in header where a numeric value was expected");

		uint64_t size, mode, mtime;
		if (get_num(h.size, 12, &size) < 0)
			die("bad size field");
		if (get_num(h.mode, 8, &mode) < 0)
			mode = 0644;
		if (get_num(h.mtime, 12, &mtime) < 0)
			mtime = 0;

		int type = (unsigned char)h.typeflag;
		if (type == '\0')
			type = T_REG;	/* ancient tars left it NUL */

		/* The pax records win over the fixed fields, as they do for
		 * path and linkpath.  Applied here, before the sparse header
		 * and the name are read, so everything downstream sees one
		 * size.  Not on the header carrying the records, which has a
		 * size of its own. */
		if (type != T_PAX && type != T_PAXG &&
		    type != T_GNU_LONGNAME && type != T_GNU_LONGLINK) {
			if (px.size >= 0)
				size = (uint64_t)px.size;
			if (px.have_mtime)
				mtime = (uint64_t)px.mtime;
		}

		/* The old GNU sparse member is a regular file whose map hides
		 * in the prefix area; its continuation blocks must be consumed
		 * here, before anything else touches the stream. */
		if (type == T_GNU_SPARSE) {
			sp_from_hdr(&sp, &h);
			type = T_REG;
		}

		if (type == T_PAX || type == T_PAXG) {
			size_t n;
			char *d = read_data(size, &n);
			if (type == T_PAX)
				parse_pax(d, n, &px, &sp);
			free(d);
			continue;
		}
		if (type == T_GNU_LONGNAME || type == T_GNU_LONGLINK) {
			size_t n;
			char *d = read_data(size, &n);
			d[n] = '\0';
			char **slot = type == T_GNU_LONGNAME ? &px.path : &px.link;
			free(*slot);
			*slot = xstrdup(d);	/* stored NUL-terminated */
			free(d);
			continue;
		}

		/* Assemble the real name: pax/GNU override beats the fixed
		 * fields; otherwise join prefix and name with a '/'. */
		char namebuf[256 + 2];
		const char *name;
		if (px.path) {
			name = px.path;
		} else {
			char nm[101], pf[156];
			memcpy(nm, h.name, 100);
			nm[100] = '\0';
			memcpy(pf, h.prefix, 155);
			pf[155] = '\0';
			/* The prefix field only means anything in ustar/pax. */
			if (pf[0] && !memcmp(h.magic, "ustar", 5))
				snprintf(namebuf, sizeof namebuf, "%s/%s", pf, nm);
			else
				snprintf(namebuf, sizeof namebuf, "%s", nm);
			name = namebuf;
		}
		char lnkbuf[101];
		const char *lname = px.link;
		if (!lname) {
			memcpy(lnkbuf, h.linkname, 100);
			lnkbuf[100] = '\0';
			lname = lnkbuf;
		}

		/* Trailing slash with a regular typeflag means a directory in
		 * pre-ustar archives. */
		size_t nl = strlen(name);
		if (type == T_REG && nl && name[nl - 1] == '/')
			type = T_DIR;

		char *clean = xstrdup(name);
		size_t cl = strlen(clean);
		while (cl > 1 && clean[cl - 1] == '/')
			clean[--cl] = '\0';

		if (!extract) {
			if (opt_v) {
				char ms[11];
				mode_str((mode_t)mode, type, ms);
				char ts[32];
				time_t t = (time_t)mtime;
				struct tm tm;
				localtime_r(&t, &tm);
				strftime(ts, sizeof ts, "%Y-%m-%d %H:%M", &tm);
				char un[33], gn[33];
				memcpy(un, h.uname, 32);
				un[32] = '\0';
				memcpy(gn, h.gname, 32);
				gn[32] = '\0';
				/* A pax owner name has no 32-byte limit, so
				 * these are pointers rather than copies, and
				 * the record wins over the field. */
				const char *unp = px.uname ? px.uname : un;
				const char *gnp = px.gname ? px.gname : gn;
				/* An empty name, in the field OR in the
				 * record, means the writer had no name for the
				 * id and GNU tar lists the NUMBER: for a
				 * member whose fixed field says "bob" and
				 * whose record says "uname=" it lists 500,
				 * measured.  tarx printed "/" and lost the
				 * only ownership information in the header. */
				uint64_t idn;
				if (!unp[0]) {
					if (px.uid >= 0)
						snprintf(un, sizeof un, "%lld",
							 (long long)px.uid);
					else if (get_num(h.uid, 8, &idn) == 0)
						snprintf(un, sizeof un, "%llu",
							 (unsigned long long)idn);
					unp = un;
				}
				if (!gnp[0]) {
					if (px.gid >= 0)
						snprintf(gn, sizeof gn, "%lld",
							 (long long)px.gid);
					else if (get_num(h.gid, 8, &idn) == 0)
						snprintf(gn, sizeof gn, "%llu",
							 (unsigned long long)idn);
					gnp = gn;
				}
				char szb[32];
				uint64_t maj, min;
				/* For a device member GNU tar lists
				 * "major,minor" where the size would be, and
				 * the size field of such a header is 0, so
				 * tarx listed every device node as 0 bytes
				 * and threw the only two numbers in the
				 * header away.  tarx cannot CREATE device
				 * nodes, which needs root, but listing one is
				 * ordinary reading. */
				if ((type == T_CHR || type == T_BLK) &&
				    get_num(h.devmajor, 8, &maj) == 0 &&
				    get_num(h.devminor, 8, &min) == 0)
					snprintf(szb, sizeof szb, "%llu,%llu",
						 (unsigned long long)maj,
						 (unsigned long long)min);
				else
					snprintf(szb, sizeof szb, "%llu",
						 (unsigned long long)(sp.have
								      ? sp.real
								      : size));
				/* user/group and size share one field, and its
				 * width is a running maximum over the listing
				 * starting at 19, not a constant: GNU tar
				 * widens it when a long name or a big size
				 * needs more and never narrows it again, so a
				 * 51-byte owner on line 2 moves lines 3 and 4
				 * and leaves line 1 where it was.  This was
				 * %11llu, which agreed with GNU on no line at
				 * all.  Read off tar 1.35, not from its
				 * source, and the harness diffs whole
				 * listings. */
				static int ugw = 19;
				int ugl = (int)(strlen(unp) + 1 + strlen(gnp));
				int need = ugl + 1 + (int)strlen(szb);
				if (need > ugw)
					ugw = need;
				char *qn = qname(name);
				char *ql = qname(lname);
				printf("%s %s/%s%*s %s %s%s%s\n", ms, unp, gnp,
				       ugw - ugl, szb, ts, qn,
				       type == T_SYM ? " -> " : type == T_LNK ?
				       " link to " : "",
				       (type == T_SYM || type == T_LNK) ? ql : "");
				free(qn);
				free(ql);
			} else {
				char *qn = qname(name);
				printf("%s\n", qn);
				free(qn);
			}
			skip_data(size);
			goto next;
		}

		/* ---- extraction: every path check happens here ---- */
		/* The traversal checks run on the name as it ARRIVED, before
		 * any stripping, which is also the order GNU tar uses: it
		 * refuses a member whose name contains ".." whatever
		 * --strip-components would have removed, measured at n=0, 1 and
		 * 2.  Stripping cannot make a safe name unsafe, since it only
		 * removes leading components. */
		const char *bad = path_unsafe(clean);
		if (bad) {
			refuse(name, bad);
			skip_data(size);
			goto next;
		}
		if ((type == T_SYM || type == T_LNK) &&
		    (bad = type == T_SYM ? link_escapes(clean, lname)
		     : path_unsafe(lname))) {
			refuse(name, bad);
			skip_data(size);
			goto next;
		}
		if (opt_strip) {
			const char *st = strip_components(clean, opt_strip);
			if (!st) {
				/* Fewer components than asked for: GNU tar
				 * drops the member and says nothing. */
				skip_data(size);
				goto next;
			}
			char *nc = xstrdup(st);
			free(clean);
			clean = nc;
			/* And the result is checked again, because stripping
			 * can MAKE a name unsafe: see strip_components. */
			if ((bad = path_unsafe(clean))) {
				refuse(clean, bad);
				skip_data(size);
				goto next;
			}
			if (type == T_LNK) {
				/* A hard link names another MEMBER of this
				 * archive, so its target is stripped too, or the
				 * link points at a path that is not there.  GNU
				 * tar strips it: at n=1 the extracted link and
				 * its target still share an inode, measured.  A
				 * symlink target is a path on the filesystem and
				 * is NOT stripped, measured the same way. */
				const char *sl = strip_components(lname,
								 opt_strip);
				if (!sl) {
					warn_("%s: hard link target %s has "
					      "fewer than %ld components",
					      clean, lname, opt_strip);
					failures++;
					skip_data(size);
					goto next;
				}
				lname = sl;
			}
		}
		char *base = NULL;
		int pfd = open_parent(clean, name, &base, 1);
		if (pfd < 0) {
			skip_data(size);
			goto next;
		}
		if (opt_v) {
			char *qn = qname(name);
			printf("%s\n", qn);
			free(qn);
		}

		switch (type) {
		case T_DIR: {
			struct stat st;
			int mrc = mkdirat(pfd, base, 0700);
			/* A symlink already sitting at the member's OWN name
			 * is unlinked and replaced by the directory, which is
			 * what GNU tar 1.35 does, measured on a link to a
			 * directory, to a file and to nothing: the member's
			 * children then land inside the destination and the
			 * link's target is left alone.  This was a refusal,
			 * and it was a false reject: an archive the oracle
			 * extracts safely.  Unlinking is not following -- the
			 * link goes and its target is untouched -- and both
			 * calls are relative to the parent fd, so nothing is
			 * resolved by path.  A symlink that reappears in the
			 * window between them loses the race rather than
			 * winning it: the second mkdirat fails with EEXIST and
			 * the deferred metadata pass opens the component with
			 * O_NOFOLLOW and refuses it.
			 *
			 * A symlink at an intermediate component is a
			 * different question and still refused: there the
			 * archive does not name the link, so replacing it
			 * would be tarx deciding to, and GNU tar follows it
			 * and writes outside the destination. */
			if (mrc < 0 && errno == EEXIST &&
			    fstatat(pfd, base, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
			    S_ISLNK(st.st_mode) && unlinkat(pfd, base, 0) == 0)
				mrc = mkdirat(pfd, base, 0700);
			if (mrc < 0 && errno != EEXIST) {
				warn_("mkdir %s: %s", clean, strerror(errno));
				failures++;
				break;
			}
			defer_dir(clean, safe_mode(mode), (time_t)mtime);
			break;
		}
		case T_REG:
		case T_CONT:
			if (sp.have) {
				uint64_t used = sp.v1 ? sp_read_v1(&sp, size) : 0;
				extract_sparse(pfd, base, clean, size, used,
					       &sp, safe_mode(mode),
					       (time_t)mtime);
			} else {
				extract_data(pfd, base, clean, size,
					     safe_mode(mode), (time_t)mtime);
			}
			break;
		case T_SYM:
			/* overwrite; symlinkat() reports real errors */
			(void)unlinkat(pfd, base, 0);
			if (symlinkat(lname, pfd, base) < 0) {
				warn_("symlink %s: %s", clean, strerror(errno));
				failures++;
			} else {
				set_times_at(pfd, base, (time_t)mtime);
			}
			break;
		case T_LNK: {
			/* A hard link's target is another member name, so it
			 * is resolved from the root the same way, with
			 * create off: a target that is not there is an error
			 * and not a reason to make directories for it.  On
			 * Linux linkat() without AT_SYMLINK_FOLLOW does not
			 * resolve a symlinked target, so a hostile "link to
			 * a-symlink-to-/etc/passwd" gets a link to the
			 * symlink and not to the file. */
			char *tbase = NULL;
			int tfd = open_parent(lname, name, &tbase, 0);
			if (tfd < 0)
				break;
			(void)unlinkat(pfd, base, 0);
			if (linkat(tfd, tbase, pfd, base, 0) < 0) {
				warn_("link %s -> %s: %s", clean, lname,
				      strerror(errno));
				failures++;
			}
			close(tfd);
			free(tbase);
			break;
		}
		case T_FIFO:
			if (mkfifoat(pfd, base, safe_mode(mode)) < 0) {
				warn_("mkfifo %s: %s", clean, strerror(errno));
				failures++;
			} else {
				set_times_at(pfd, base, (time_t)mtime);
			}
			break;
		case T_CHR:
		case T_BLK:
			/* shortcut: device nodes are listed but not created --
			 * mknod needs root and an unprivileged extractor that
			 * skips is friendlier than one that fails.  Ceiling:
			 * no /dev restores.  Upgrade: attempt mknod and only
			 * warn on EPERM.  The skip counts as a failure, which
			 * it did not: the contract says a skipped member is
			 * exit 1, and this arm left a member out of the tree
			 * and exited 0. */
			warn_("%s: typeflag '%c' not extracted", name, type);
			failures++;
			skip_data(size);
			break;
		default:
			/* An unrecognised typeflag is a regular file.  That is
			 * what GNU tar does ("Unknown file type 'Z', extracted
			 * as normal file", exit 0) and what POSIX says an
			 * implementation should do with a typeflag it does not
			 * know.  tarx skipped the member and exited 0, so the
			 * data went missing with nothing to say so. */
			warn_("%s: typeflag '%c' read as a regular file",
			      name, type);
			extract_data(pfd, base, clean, size, safe_mode(mode),
				     (time_t)mtime);
			break;
		}
		close(pfd);
		free(base);

 next:
		free(clean);
		free(px.path);
		free(px.link);
		free(px.uname);
		free(px.gname);
		px.path = px.link = px.uname = px.gname = NULL;
		px.size = -1;
		px.have_mtime = 0;
		px.uid = px.gid = -1;
		sp_reset(&sp);
	}
	free(px.path);
	free(px.link);
	free(px.uname);
	free(px.gname);
	sp_reset(&sp);
	if (extract)
		flush_defers();
}

/* ===================================================================== */

static void usage(void)
{
	fprintf(stderr,
		"usage: %s -c|-t|-x [-v] [-f ARCHIVE] [-C DIR]\n"
		"           [--strip-components=N] [PATH...]\n"
		"  -c create   -t list   -x extract\n"
		"  -f FILE     archive file ('-' or omitted = stdin/stdout)\n"
		"  -C DIR      chdir here first\n"
		"  -v          verbose\n"
		"  --strip-components=N  drop N leading path components on\n"
		"                        extract; listing is unaffected, as in\n"
		"                        GNU tar\n", prog);
	exit(2);
}

int main(int argc, char **argv)
{
	int mode = 0;
	const char *dir = NULL;
	int c;

	/* LC_CTYPE only, and only because the listing has to quote a name the
	 * way GNU tar does: which bytes form a printable character is the
	 * locale's answer, and tar asks it.  Nothing else in here is
	 * locale-dependent; the timestamp format is fixed. */
	setlocale(LC_CTYPE, "");

	/* One long option, so getopt_long rather than a hand-rolled scan over
	 * argv.  GNU tar takes both --strip-components=N and the separate-argument
	 * form, and errors on a value that is not a number. */
	static const struct option longopts[] = {
		{ "strip-components", required_argument, NULL, 1 },
		{ NULL, 0, NULL, 0 }
	};
	while ((c = getopt_long(argc, argv, "ctxvf:C:", longopts, NULL)) != -1) {
		switch (c) {
		case 'c':
		case 't':
		case 'x':
			if (mode && mode != c)
				die("pick exactly one of -c, -t, -x");
			mode = c;
			break;
		case 'v':
			opt_v = 1;
			break;
		case 'f':
			afile = optarg;
			break;
		case 'C':
			dir = optarg;
			break;
		case 1: {
			char *endp;
			errno = 0;
			opt_strip = strtol(optarg, &endp, 10);
			if (errno || endp == optarg || *endp || opt_strip < 0)
				die("--strip-components wants a number, not '%s'",
				    optarg);
			break;
		}
		default:
			usage();
		}
	}
	if (!mode)
		usage();

	/* Open the archive before chdir: -f is relative to the invocation. */
	if (!afile || !strcmp(afile, "-")) {
		afd = mode == 'c' ? STDOUT_FILENO : STDIN_FILENO;
	} else if (mode == 'c') {
		afd = open(afile, O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (afd < 0)
			die("%s: %s", afile, strerror(errno));
	} else {
		afd = open(afile, O_RDONLY);
		if (afd < 0)
			die("%s: %s", afile, strerror(errno));
	}

	if (dir && chdir(dir) < 0)
		die("chdir %s: %s", dir, strerror(errno));

	if (mode == 'c')
		do_create(argc - optind, argv + optind);
	else
		do_read(mode == 'x');

	if (afd > 2)
		close(afd);
	return failures ? 1 : 0;
}
