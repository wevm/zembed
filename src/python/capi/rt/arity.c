/* The parameter counts of address-taken extension functions, for the bridge's casts.
 *
 * On wasm each extension source carries a table of (function, parameter count) pairs that
 * tools/capi_arity.zig wrote, and the registry lists the tables. The first lookup sorts all
 * pairs into one array, and each lookup after it is a binary search. */
#include <stdlib.h>
#include "zembed_rt.h"

#if defined(__wasm__)

extern const unsigned *const zembed_rt_arity_tables[];

struct entry {
	unsigned function;
	unsigned params;
};

static struct entry *entries;
static size_t count;
static int sorted;

static int by_function(const void *left, const void *right)
{
	unsigned l = ((const struct entry *)left)->function;
	unsigned r = ((const struct entry *)right)->function;
	return (l > r) - (l < r);
}

/* Returns the count from the tables without the sorted array, for a heap too full for it. */
static int scan(unsigned function)
{
	for (const unsigned *const *table = zembed_rt_arity_tables; *table; table++)
		for (const unsigned *pair = *table; pair[0]; pair += 2)
			if (pair[0] == function) return (int)pair[1];
	return -1;
}

static void sort(void)
{
	size_t total = 0;
	for (const unsigned *const *table = zembed_rt_arity_tables; *table; table++)
		for (const unsigned *pair = *table; pair[0]; pair += 2) total++;
	entries = malloc(total ? total * sizeof *entries : 1);
	if (!entries) return;
	for (const unsigned *const *table = zembed_rt_arity_tables; *table; table++)
		for (const unsigned *pair = *table; pair[0]; pair += 2)
			entries[count++] = (struct entry){pair[0], pair[1]};
	qsort(entries, count, sizeof *entries, by_function);
	sorted = 1;
}

int zembed_rt_arity(void (*fn)(void))
{
	unsigned function = (unsigned)(size_t)fn;
	if (!function) return -1;
	if (!sorted) sort();
	if (!sorted) return scan(function);
	struct entry key = {function, 0};
	const struct entry *found = bsearch(&key, entries, count, sizeof *entries, by_function);
	return found ? (int)found->params : -1;
}

#else

int zembed_rt_arity(void (*fn)(void))
{
	(void)fn;
	return -1;
}

#endif
