/* Streams and file descriptors over the host hooks: stdin, stdout and stderr on fds 0 to 2,
 * and fopen on zembed_rt_open. The formatting and buffering above them are musl's. */
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "stdio_impl.h"
#include "zembed_rt.h"

int __lockfile(FILE *f)
{
	(void)f;
	return 0;
}

void __unlockfile(FILE *f)
{
	(void)f;
}

void __unlist_locked_file(FILE *f)
{
	(void)f;
}

static long result(long value)
{
	if (value >= 0) return value;
	errno = (int)-value;
	return -1;
}

static size_t send(FILE *f, const unsigned char *data, size_t length)
{
	size_t done = 0;
	while (done < length) {
		long count = zembed_rt_write(f->fd, data + done, length - done);
		if (count <= 0) {
			if (count < 0) errno = (int)-count;
			break;
		}
		done += (size_t)count;
	}
	return done;
}

static size_t write_file(FILE *f, const unsigned char *data, size_t length)
{
	size_t buffered = (size_t)(f->wpos - f->wbase);
	if (buffered && send(f, f->wbase, buffered) < buffered) {
		f->wpos = f->wbase = f->wend = 0;
		f->flags |= F_ERR;
		return 0;
	}
	size_t done = send(f, data, length);
	if (done < length) {
		f->wpos = f->wbase = f->wend = 0;
		f->flags |= F_ERR;
		return done;
	}
	f->wend = f->buf + f->buf_size;
	f->wpos = f->wbase = f->buf;
	return length;
}

static size_t read_file(FILE *f, unsigned char *data, size_t length)
{
	size_t direct = length - !!f->buf_size;
	long count;
	if (direct || !f->buf_size) {
		count = zembed_rt_read(f->fd, data, direct);
		if (count <= 0) {
			if (count < 0) errno = (int)-count;
			f->flags |= count ? F_ERR : F_EOF;
			return 0;
		}
		return (size_t)count;
	}
	count = zembed_rt_read(f->fd, f->buf, f->buf_size);
	if (count <= 0) {
		if (count < 0) errno = (int)-count;
		f->flags |= count ? F_ERR : F_EOF;
		return 0;
	}
	f->rpos = f->buf;
	f->rend = f->buf + count;
	data[length - 1] = *f->rpos++;
	return length;
}

static off_t seek_file(FILE *f, off_t offset, int whence)
{
	return lseek(f->fd, offset, whence);
}

static int close_file(FILE *f)
{
	if (f->fd < 0) return 0;
	int status = zembed_rt_close(f->fd);
	f->fd = -1;
	return (int)result(status);
}

#undef stdin
#undef stdout
#undef stderr

static unsigned char stdin_buffer[BUFSIZ + UNGET];
static unsigned char stdout_buffer[UNGET];
static unsigned char stderr_buffer[UNGET];

hidden FILE __stdin_FILE = {
	.buf = stdin_buffer + UNGET,
	.buf_size = sizeof stdin_buffer - UNGET,
	.fd = 0,
	.flags = F_PERM | F_NOWR,
	.read = read_file,
	.seek = seek_file,
	.close = close_file,
	.lock = -1,
};

hidden FILE __stdout_FILE = {
	.buf = stdout_buffer + UNGET,
	.buf_size = 0,
	.fd = 1,
	.flags = F_PERM | F_NORD,
	.lbf = EOF,
	.write = write_file,
	.seek = seek_file,
	.close = close_file,
	.lock = -1,
};

hidden FILE __stderr_FILE = {
	.buf = stderr_buffer + UNGET,
	.buf_size = 0,
	.fd = 2,
	.flags = F_PERM | F_NORD,
	.lbf = EOF,
	.write = write_file,
	.seek = seek_file,
	.close = close_file,
	.lock = -1,
};

FILE *const stdin = &__stdin_FILE;
FILE *const stdout = &__stdout_FILE;
FILE *const stderr = &__stderr_FILE;
FILE *volatile __stdin_used = &__stdin_FILE;
FILE *volatile __stdout_used = &__stdout_FILE;
FILE *volatile __stderr_used = &__stderr_FILE;

/* Returns the O_ flags of an fopen mode, or -1 for a mode that names no access. */
static int open_flags(const char *mode)
{
	int flags = strchr(mode, '+') ? O_RDWR : *mode == 'r' ? O_RDONLY : O_WRONLY;
	switch (*mode) {
	case 'r':
		return flags;
	case 'w':
		return flags | O_CREAT | O_TRUNC | (strchr(mode, 'x') ? O_EXCL : 0);
	case 'a':
		return flags | O_CREAT | O_APPEND;
	default:
		return -1;
	}
}

static void attach(FILE *f, int fd, const char *mode)
{
	f->flags = (f->flags & F_PERM) | (strchr(mode, '+') ? 0 : *mode == 'r' ? F_NOWR : F_NORD);
	if (*mode == 'a') f->flags |= F_APP;
	f->fd = fd;
	f->read = read_file;
	f->write = write_file;
	f->seek = seek_file;
	f->close = close_file;
	f->rpos = f->rend = 0;
	f->wpos = f->wbase = f->wend = 0;
	f->lbf = EOF;
	f->mode = 0;
}

FILE *fdopen(int fd, const char *mode)
{
	if (open_flags(mode) < 0) {
		errno = EINVAL;
		return 0;
	}
	FILE *f = malloc(sizeof *f + UNGET + BUFSIZ);
	if (!f) return 0;
	memset(f, 0, sizeof *f);
	f->buf = (unsigned char *)f + sizeof *f + UNGET;
	f->buf_size = BUFSIZ;
	f->lock = -1;
	attach(f, fd, mode);
	return __ofl_add(f);
}

FILE *fopen(const char *restrict path, const char *restrict mode)
{
	int flags = open_flags(mode);
	if (flags < 0) {
		errno = EINVAL;
		return 0;
	}
	int fd = (int)result(zembed_rt_open(path, flags, 0666));
	if (fd < 0) return 0;
	FILE *f = fdopen(fd, mode);
	if (!f) zembed_rt_close(fd);
	return f;
}

FILE *freopen(const char *restrict path, const char *restrict mode, FILE *restrict f)
{
	int flags = open_flags(mode);
	if (!path || flags < 0) {
		fclose(f);
		errno = path ? EINVAL : ENOTSUP;
		return 0;
	}
	fflush(f);
	int fd = (int)result(zembed_rt_open(path, flags, 0666));
	if (fd < 0) {
		fclose(f);
		return 0;
	}
	close_file(f);
	attach(f, fd, mode);
	return f;
}

FILE *tmpfile(void)
{
	errno = ENOTSUP;
	return 0;
}

int remove(const char *path)
{
	(void)path;
	errno = ENOTSUP;
	return -1;
}

int rename(const char *from, const char *to)
{
	(void)from;
	(void)to;
	errno = ENOTSUP;
	return -1;
}

int open(const char *path, int flags, ...)
{
	return (int)result(zembed_rt_open(path, flags, 0666));
}

ssize_t read(int fd, void *buf, size_t n)
{
	return result(zembed_rt_read(fd, buf, n));
}

ssize_t write(int fd, const void *buf, size_t n)
{
	return result(zembed_rt_write(fd, buf, n));
}

off_t lseek(int fd, off_t offset, int whence)
{
	long long position = zembed_rt_seek(fd, offset, whence);
	if (position >= 0) return position;
	errno = (int)-position;
	return -1;
}

int close(int fd)
{
	return (int)result(zembed_rt_close(fd));
}

int isatty(int fd)
{
	(void)fd;
	errno = ENOTTY;
	return 0;
}
