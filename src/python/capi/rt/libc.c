/* The parts of the C library that touch the host or need no data: errno, the heap over the
 * allocation hooks, the clock, exit, the C locale, character classes and string routines. */
#include <ctype.h>
#include <errno.h>
#include <langinfo.h>
#include <locale.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include "zembed_rt.h"

#if defined(__wasm__)
static int error_number;
#else
static _Thread_local int error_number;
#endif

int *__errno_location(void)
{
	return &error_number;
}

/* Every block carries max_align_t's alignment, which C requires of malloc. */
#define ALIGN _Alignof(max_align_t)

void *malloc(size_t size)
{
	void *p = zembed_rt_alloc(size ? size : 1, ALIGN);
	if (!p) errno = ENOMEM;
	return p;
}

void *calloc(size_t count, size_t size)
{
	size_t total;
	if (__builtin_mul_overflow(count, size, &total)) {
		errno = ENOMEM;
		return 0;
	}
	void *p = malloc(total);
	if (p) memset(p, 0, total);
	return p;
}

void *realloc(void *p, size_t size)
{
	if (!p) return malloc(size);
	void *q = zembed_rt_realloc(p, size ? size : 1);
	if (!q) errno = ENOMEM;
	return q;
}

void free(void *p)
{
	if (p) zembed_rt_free(p);
}

void *aligned_alloc(size_t align, size_t size)
{
	if (!align || (align & (align - 1))) {
		errno = EINVAL;
		return 0;
	}
	void *p = zembed_rt_alloc(size ? size : 1, align < ALIGN ? ALIGN : align);
	if (!p) errno = ENOMEM;
	return p;
}

int posix_memalign(void **out, size_t align, size_t size)
{
	if (align < sizeof(void *) || (align & (align - 1))) return EINVAL;
	void *p = zembed_rt_alloc(size ? size : 1, align < ALIGN ? ALIGN : align);
	if (!p) return ENOMEM;
	*out = p;
	return 0;
}

char *strdup(const char *text)
{
	size_t length = strlen(text) + 1;
	char *copy = malloc(length);
	if (copy) memcpy(copy, text, length);
	return copy;
}

char *strndup(const char *text, size_t limit)
{
	size_t length = strnlen(text, limit);
	char *copy = malloc(length + 1);
	if (!copy) return 0;
	memcpy(copy, text, length);
	copy[length] = 0;
	return copy;
}

_Noreturn void abort(void)
{
	zembed_rt_abort("abort() called from C or C++ code");
}

_Noreturn void exit(int code)
{
	(void)code;
	fflush(0);
	zembed_rt_abort("exit() called from C or C++ code");
}

_Noreturn void _Exit(int code)
{
	(void)code;
	zembed_rt_abort("_Exit() called from C or C++ code");
}

int atexit(void (*function)(void))
{
	(void)function;
	return -1;
}

char *getenv(const char *name)
{
	(void)name;
	return 0;
}

int system(const char *command)
{
	(void)command;
	errno = ENOSYS;
	return command ? -1 : 0;
}

int clock_gettime(clockid_t clock, struct timespec *now)
{
	if (clock != CLOCK_REALTIME && clock != CLOCK_MONOTONIC) {
		errno = EINVAL;
		return -1;
	}
	long long ns = zembed_rt_time_ns(clock);
	now->tv_sec = ns / 1000000000;
	now->tv_nsec = (long)(ns % 1000000000);
	return 0;
}

int clock_getres(clockid_t clock, struct timespec *resolution)
{
	if (clock != CLOCK_REALTIME && clock != CLOCK_MONOTONIC) {
		errno = EINVAL;
		return -1;
	}
	if (resolution) {
		resolution->tv_sec = 0;
		resolution->tv_nsec = 1;
	}
	return 0;
}

clock_t clock(void)
{
	return zembed_rt_time_ns(CLOCK_MONOTONIC) / 1000;
}

time_t time(time_t *out)
{
	time_t now = zembed_rt_time_ns(CLOCK_REALTIME) / 1000000000;
	if (out) *out = now;
	return now;
}

int timespec_get(struct timespec *now, int base)
{
	if (base != TIME_UTC) return 0;
	return clock_gettime(CLOCK_REALTIME, now) ? 0 : base;
}

int nanosleep(const struct timespec *request, struct timespec *remaining)
{
	(void)request;
	(void)remaining;
	errno = ENOSYS;
	return -1;
}

/* The guest's time zone is UTC. */
struct tm *localtime_r(const time_t *restrict t, struct tm *restrict tm)
{
	return gmtime_r(t, tm);
}

struct tm *localtime(const time_t *t)
{
	return gmtime(t);
}

time_t mktime(struct tm *tm)
{
	return timegm(tm);
}

const char __utc[] = "UTC";

const char *__tm_to_tzname(const struct tm *tm)
{
	return tm->tm_zone ? tm->tm_zone : __utc;
}

int isalnum(int c)
{
	return isalpha(c) || isdigit(c);
}

int isalpha(int c)
{
	return ((unsigned)c | 32) - 'a' < 26;
}

int isblank(int c)
{
	return c == ' ' || c == '\t';
}

int iscntrl(int c)
{
	return (unsigned)c < 32 || c == 127;
}

int isdigit(int c)
{
	return (unsigned)c - '0' < 10;
}

int isgraph(int c)
{
	return (unsigned)c - 0x21 < 0x5e;
}

int islower(int c)
{
	return (unsigned)c - 'a' < 26;
}

int isprint(int c)
{
	return (unsigned)c - 0x20 < 0x5f;
}

int ispunct(int c)
{
	return isgraph(c) && !isalnum(c);
}

int isspace(int c)
{
	return c == ' ' || (unsigned)c - '\t' < 5;
}

int isupper(int c)
{
	return (unsigned)c - 'A' < 26;
}

int isxdigit(int c)
{
	return isdigit(c) || ((unsigned)c | 32) - 'a' < 6;
}

int tolower(int c)
{
	return isupper(c) ? c | 32 : c;
}

int toupper(int c)
{
	return islower(c) ? c & 0x5f : c;
}

int tolower_l(int c, locale_t locale)
{
	(void)locale;
	return tolower(c);
}

int toupper_l(int c, locale_t locale)
{
	(void)locale;
	return toupper(c);
}

int strcasecmp(const char *left, const char *right)
{
	const unsigned char *l = (const void *)left, *r = (const void *)right;
	for (; *l && *r && (*l == *r || tolower(*l) == tolower(*r)); l++, r++);
	return tolower(*l) - tolower(*r);
}

int strncasecmp(const char *left, const char *right, size_t length)
{
	const unsigned char *l = (const void *)left, *r = (const void *)right;
	if (!length--) return 0;
	for (; *l && *r && length && (*l == *r || tolower(*l) == tolower(*r)); l++, r++, length--);
	return tolower(*l) - tolower(*r);
}

int strcoll(const char *left, const char *right)
{
	return strcmp(left, right);
}

int strcoll_l(const char *left, const char *right, locale_t locale)
{
	(void)locale;
	return strcmp(left, right);
}

size_t strxfrm(char *restrict destination, const char *restrict source, size_t length)
{
	size_t needed = strlen(source);
	if (needed < length) memcpy(destination, source, needed + 1);
	return needed;
}

size_t strxfrm_l(char *destination, const char *source, size_t length, locale_t locale)
{
	(void)locale;
	return strxfrm(destination, source, length);
}

static const char *const messages[] = {
#define E(number, text) [number] = text,
#include "strerror.h"
#undef E
};

char *strerror(int number)
{
	if (number < 0 || (size_t)number >= sizeof messages / sizeof *messages || !messages[number])
		number = 0;
	return (char *)messages[number];
}

struct __locale_struct {
	int mask;
};

static struct __locale_struct c_locale = {LC_ALL_MASK};
static char c_name[] = "C";
static char empty[] = "";
static char point[] = ".";
static struct lconv c_conventions = {
	point, empty, empty, empty, empty, empty, empty, empty, empty, empty,
	127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
};

static int is_c(const char *name)
{
	return name[0] == 0 || strcmp(name, "C") == 0 || strcmp(name, "POSIX") == 0 ||
		strcmp(name, "C.UTF-8") == 0;
}

/* The guest's locale is always "C". */
char *setlocale(int category, const char *name)
{
	if (category < LC_CTYPE || category > LC_ALL) return 0;
	return name == 0 || is_c(name) ? c_name : 0;
}

struct lconv *localeconv(void)
{
	return &c_conventions;
}

locale_t newlocale(int mask, const char *name, locale_t base)
{
	(void)mask;
	(void)base;
	if (name == 0 || !is_c(name)) {
		errno = name ? ENOENT : EINVAL;
		return 0;
	}
	return &c_locale;
}

locale_t duplocale(locale_t locale)
{
	(void)locale;
	return &c_locale;
}

void freelocale(locale_t locale)
{
	(void)locale;
}

locale_t uselocale(locale_t locale)
{
	(void)locale;
	return LC_GLOBAL_LOCALE;
}

static const char c_time[] =
	"Sun\0" "Mon\0" "Tue\0" "Wed\0" "Thu\0" "Fri\0" "Sat\0"
	"Sunday\0" "Monday\0" "Tuesday\0" "Wednesday\0"
	"Thursday\0" "Friday\0" "Saturday\0"
	"Jan\0" "Feb\0" "Mar\0" "Apr\0" "May\0" "Jun\0"
	"Jul\0" "Aug\0" "Sep\0" "Oct\0" "Nov\0" "Dec\0"
	"January\0" "February\0" "March\0" "April\0"
	"May\0" "June\0" "July\0" "August\0"
	"September\0" "October\0" "November\0" "December\0"
	"AM\0" "PM\0"
	"%a %b %e %T %Y\0"
	"%m/%d/%y\0"
	"%H:%M:%S\0"
	"%I:%M:%S %p\0"
	"\0"
	"\0"
	"%m/%d/%y\0"
	"0123456789\0"
	"%a %b %e %T %Y\0"
	"%H:%M:%S";

static const char c_messages[] = "^[yY]\0" "^[nN]\0" "yes\0" "no";
static const char c_numeric[] = ".\0" "";

char *__nl_langinfo_l(nl_item item, locale_t locale)
{
	(void)locale;
	int index = item & 65535;
	const char *text;
	if (item == CODESET) return "UTF-8";
	switch (item >> 16) {
	case 1:
		if (index > 1) return "";
		text = c_numeric;
		break;
	case 2:
		if (index > 0x31) return "";
		text = c_time;
		break;
	case 5:
		if (index > 3) return "";
		text = c_messages;
		break;
	default:
		return "";
	}
	for (; index; index--, text++)
		for (; *text; text++);
	return (char *)text;
}

char *nl_langinfo_l(nl_item item, locale_t locale)
{
	return __nl_langinfo_l(item, locale);
}

char *nl_langinfo(nl_item item)
{
	return __nl_langinfo_l(item, 0);
}

float strtof_l(const char *text, char **end, locale_t locale)
{
	(void)locale;
	return strtof(text, end);
}

double strtod_l(const char *text, char **end, locale_t locale)
{
	(void)locale;
	return strtod(text, end);
}

long double strtold_l(const char *text, char **end, locale_t locale)
{
	(void)locale;
	return strtold(text, end);
}

long long strtoll_l(const char *text, char **end, int base, locale_t locale)
{
	(void)locale;
	return strtoll(text, end, base);
}

unsigned long long strtoull_l(const char *text, char **end, int base, locale_t locale)
{
	(void)locale;
	return strtoull(text, end, base);
}

static unsigned long long rand_state;

/* The generator never draws entropy: a cell that skips srand repeats the same sequence. */
void srand(unsigned seed)
{
	rand_state = seed - 1;
}

int rand(void)
{
	rand_state = 6364136223846793005ULL * rand_state + 1;
	return (int)(rand_state >> 33);
}
