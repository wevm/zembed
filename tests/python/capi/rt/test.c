/* Exercises the C runtime through its public headers. The same program links against the
 * host's libc as the oracle, so every line it prints must match that build byte for byte. */
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

void cxx_tests(void);

static void formats(void)
{
	char text[128];
	snprintf(text, sizeof text, "[%8.3f] [%-10.2e] [%g] [%+.0f] [%05d] [%-6s] [%x]", 3.14159,
		-12345.678, 0.0001, 2.5, 42, "ab", 255u);
	printf("snprintf: %s\n", text);
	int length = snprintf(text, 8, "%s", "truncated output");
	printf("snprintf truncated: %d [%s]\n", length, text);
	printf("printf: %.17g %.3Lf %lld %zu %%\n", 0.1, (long double)1.5, LLONG_MIN, (size_t)7);
}

static void parsing(void)
{
	char *end;
	double value = strtod("  -1.25e3xyz", &end);
	printf("strtod: %.17g rest=%s\n", value, end);
	printf("strtod: %.17g %.17g\n", strtod("0x1.8p1", 0), strtod("inf", 0));
	errno = 0;
	long big = strtol("99999999999999999999", &end, 10);
	printf("strtol: %d %d rest=%s\n", big == LONG_MAX, errno == ERANGE, end);
	printf("strtoull: %llu %lld %d\n", strtoull("0xffff", 0, 16), strtoll("-0777", 0, 0),
		atoi(" 12abc"));
	int day, month;
	char name[8];
	int fields = sscanf("17/11 Monday", "%d/%d %7s", &day, &month, name);
	printf("sscanf: %d %d %d %s\n", fields, day, month, name);
}

static int ascending(const void *left, const void *right)
{
	int l = *(const int *)left, r = *(const int *)right;
	return (l > r) - (l < r);
}

static void sorting(void)
{
	int values[40];
	unsigned state = 12345;
	for (int i = 0; i < 40; i++) {
		state = state * 1103515245u + 12345u;
		values[i] = (int)(state >> 8) % 1000 * 40 + i;
	}
	qsort(values, 40, sizeof *values, ascending);
	int ordered = 1;
	for (int i = 1; i < 40; i++) ordered &= values[i - 1] < values[i];
	printf("qsort: %d first=%d last=%d\n", ordered, values[0], values[39]);
	int key = values[17];
	int *found = bsearch(&key, values, 40, sizeof *values, ascending);
	printf("bsearch: %d\n", found ? (int)(found - values) : -1);
}

static void maths(void)
{
	printf("libm: %.12g %.12g %.12g %.12g\n", sin(1.0), cos(2.0), tan(0.5), atan2(1.0, -2.0));
	printf("libm: %.12g %.12g %.12g %.12g\n", exp(1.0), log(10.0), pow(2.0, 0.5), cbrt(27.5));
	printf("libm: %.12g %.12g %.12g %.12g\n", expm1(1e-5), log1p(1e-5), hypot(3, 4), fmod(7.5, 2));
	printf("libm: %.12g %.12g %.12g\n", (double)expm1l(0.5L), (double)sinhl(1.0L), lgamma(4.5));
	int exponent;
	double fraction = frexp(48.0, &exponent);
	printf("libm: %g %d %g %g %g\n", fraction, exponent, ldexp(0.75, 4), floor(-2.5), rint(2.5));
	printf("libm: %.9g %.9g %.9g\n", (double)sinf(1.0f), (double)expf(2.0f), (double)tanhf(0.3f));
}

static jmp_buf jump;

static void deep(int depth)
{
	if (depth == 0) longjmp(jump, 7);
	deep(depth - 1);
}

static void jumps(void)
{
	volatile int stage = 0;
	int value = setjmp(jump);
	if (value == 0) {
		stage = 1;
		deep(3);
	}
	printf("longjmp: %d %d\n", value, stage);
}

static void files(void)
{
	FILE *out = fopen("capi-rt.txt", "w");
	if (!out) {
		printf("fopen: failed %d\n", errno);
		return;
	}
	for (int i = 0; i < 300; i++) fprintf(out, "line %03d %s\n", i, i % 2 ? "odd" : "even");
	fclose(out);
	FILE *in = fopen("capi-rt.txt", "r");
	char line[64];
	int lines = 0;
	while (fgets(line, sizeof line, in)) lines++;
	fseek(in, 9 * 120, SEEK_SET);
	long at = ftell(in);
	fgets(line, sizeof line, in);
	printf("file: %d lines, at %ld: %s", lines, at, line);
	fclose(in);
	printf("missing: %d\n", fopen("no-such-file.txt", "r") == 0);
	remove("capi-rt.txt");
}

static void strings(void)
{
	char text[32] = "alpha,beta,,gamma";
	char *state;
	printf("strtok:");
	for (char *word = strtok_r(text, ",", &state); word; word = strtok_r(0, ",", &state))
		printf(" %s", word);
	printf("\nstring: %zu %d %s %s %d\n", strspn("abcde", "cab"), strncmp("abc", "abd", 2),
		strstr("haystack", "st"), strrchr("a/b/c", '/'), toupper('q'));
	char *copy = strdup("duplicate");
	printf("strdup: %s %d\n", copy, (int)strlen(copy));
	free(copy);
	struct tm tm;
	time_t when = 1700000000;
	gmtime_r(&when, &tm);
	strftime(text, sizeof text, "%Y-%m-%d %H:%M:%S %a", &tm);
	printf("strftime: %s %d\n", text, tm.tm_yday);
}

/* The functions whose parameter counts zembed_rt_arity must report on wasm. */
static int none(void) { return 0; }
static int one(int a) { return a; }
static int two(int a, int b) { return a + b; }
static double three(double a, int b, const char *c) { return a + b + (c != 0); }

#if defined(CAPI_RT)
int zembed_rt_arity(void (*fn)(void));
#else
/* The build on the host's libc has no runtime, and reports no count, as a native runtime. */
static int zembed_rt_arity(void (*fn)(void))
{
	(void)fn;
	return -1;
}
#endif

static void arity(void)
{
	void (*functions[])(void) = {(void (*)(void))none, (void (*)(void))one,
		(void (*)(void))two, (void (*)(void))three};
	int wrong = 0;
	for (int i = 0; i < 4; i++) {
		int count = zembed_rt_arity(functions[i]);
#if !defined(__wasm__)
		if (count == -1) count = i;
#endif
		if (count != i) wrong = 1, printf("arity: function %d has %d\n", i, count);
	}
	printf("arity: %s\n", wrong ? "wrong" : "ok");
}

int capi_rt_test(void)
{
	formats();
	parsing();
	sorting();
	maths();
	jumps();
	files();
	strings();
	arity();
	cxx_tests();
	return fflush(stdout);
}
