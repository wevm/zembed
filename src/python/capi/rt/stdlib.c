/* Integer parsing on musl's scanner, and sorting, searching and division. */
#include <inttypes.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include "stdio_impl.h"
#include "intscan.h"
#include "shgetc.h"

static unsigned long long scan(const char *text, char **end, int base, unsigned long long limit)
{
	FILE f;
	sh_fromstring(&f, text);
	shlim(&f, 0);
	unsigned long long value = __intscan(&f, (unsigned)base, 1, limit);
	if (end) *end = (char *)text + shcnt(&f);
	return value;
}

unsigned long long strtoull(const char *restrict text, char **restrict end, int base)
{
	return scan(text, end, base, ULLONG_MAX);
}

long long strtoll(const char *restrict text, char **restrict end, int base)
{
	return (long long)scan(text, end, base, LLONG_MIN);
}

unsigned long strtoul(const char *restrict text, char **restrict end, int base)
{
	return (unsigned long)scan(text, end, base, ULONG_MAX);
}

long strtol(const char *restrict text, char **restrict end, int base)
{
	return (long)scan(text, end, base, 0UL + LONG_MIN);
}

intmax_t strtoimax(const char *restrict text, char **restrict end, int base)
{
	return strtoll(text, end, base);
}

uintmax_t strtoumax(const char *restrict text, char **restrict end, int base)
{
	return strtoull(text, end, base);
}

int atoi(const char *text)
{
	return (int)strtol(text, 0, 10);
}

long atol(const char *text)
{
	return strtol(text, 0, 10);
}

long long atoll(const char *text)
{
	return strtoll(text, 0, 10);
}

div_t div(int numerator, int denominator)
{
	return (div_t){numerator / denominator, numerator % denominator};
}

ldiv_t ldiv(long numerator, long denominator)
{
	return (ldiv_t){numerator / denominator, numerator % denominator};
}

lldiv_t lldiv(long long numerator, long long denominator)
{
	return (lldiv_t){numerator / denominator, numerator % denominator};
}

void *bsearch(const void *key, const void *base, size_t count, size_t size,
	int (*compare)(const void *, const void *))
{
	while (count > 0) {
		const char *middle = (const char *)base + size * (count / 2);
		int sign = compare(key, middle);
		if (sign == 0) return (void *)middle;
		if (sign > 0) {
			base = middle + size;
			count -= count / 2 + 1;
		} else {
			count /= 2;
		}
	}
	return 0;
}

static void swap(char *left, char *right, size_t size)
{
	char byte;
	for (; size; size--, left++, right++) byte = *left, *left = *right, *right = byte;
}

typedef int (*compare_r)(const void *, const void *, void *);

/* Moves the element at root down the max-heap of count elements. */
static void sift(char *base, size_t root, size_t count, size_t size, compare_r compare, void *arg)
{
	for (size_t child; (child = 2 * root + 1) < count; root = child) {
		if (child + 1 < count && compare(base + child * size, base + (child + 1) * size, arg) < 0)
			child++;
		if (compare(base + root * size, base + child * size, arg) >= 0) return;
		swap(base + root * size, base + child * size, size);
	}
}

/* Sorts with insertion below 16 elements and heapsort above, so no input takes quadratic
 * time and no call recurses or allocates. */
void qsort_r(void *data, size_t count, size_t size, compare_r compare, void *arg)
{
	char *base = data;
	if (count < 16) {
		for (size_t at = 1; at < count; at++)
			for (size_t back = at; back && compare(base + (back - 1) * size,
					base + back * size, arg) > 0; back--)
				swap(base + (back - 1) * size, base + back * size, size);
		return;
	}
	for (size_t root = count / 2; root-- > 0;) sift(base, root, count, size, compare, arg);
	for (size_t end = count; --end > 0;) {
		swap(base, base + end * size, size);
		sift(base, 0, end, size, compare, arg);
	}
}

static int forward(const void *left, const void *right, void *compare)
{
	return ((int (*)(const void *, const void *))compare)(left, right);
}

void qsort(void *data, size_t count, size_t size, int (*compare)(const void *, const void *))
{
	qsort_r(data, count, size, forward, (void *)compare);
}
