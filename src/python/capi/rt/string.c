/* The string and memory routines that neither musl's remaining sources nor compiler-rt hold.
 * Each one is the plain loop: extensions call them on short strings. */
#include <stdint.h>
#include <string.h>
#include <wchar.h>

#undef memcpy
#undef memmove
#undef memset
#undef memcmp
#undef strlen

void *memchr(const void *data, int wanted, size_t length)
{
	const unsigned char *at = data;
	for (; length; length--, at++)
		if (*at == (unsigned char)wanted) return (void *)at;
	return 0;
}

void *memrchr(const void *data, int wanted, size_t length)
{
	const unsigned char *at = data;
	while (length--)
		if (at[length] == (unsigned char)wanted) return (void *)(at + length);
	return 0;
}

void *memmem(const void *haystack, size_t length, const void *needle, size_t size)
{
	const unsigned char *at = haystack;
	if (!size) return (void *)haystack;
	for (; length >= size; length--, at++)
		if (*at == *(const unsigned char *)needle && !memcmp(at, needle, size))
			return (void *)at;
	return 0;
}

size_t strnlen(const char *text, size_t limit)
{
	const char *end = memchr(text, 0, limit);
	return end ? (size_t)(end - text) : limit;
}

int strcmp(const char *left, const char *right)
{
	for (; *left == *right && *left; left++, right++);
	return *(const unsigned char *)left - *(const unsigned char *)right;
}

int strncmp(const char *left, const char *right, size_t length)
{
	const unsigned char *l = (const void *)left, *r = (const void *)right;
	if (!length--) return 0;
	for (; *l && *r && length && *l == *r; l++, r++, length--);
	return *l - *r;
}

char *strchrnul(const char *text, int wanted)
{
	for (; *text && *(const unsigned char *)text != (unsigned char)wanted; text++);
	return (char *)text;
}

char *strchr(const char *text, int wanted)
{
	char *at = strchrnul(text, wanted);
	return *(unsigned char *)at == (unsigned char)wanted ? at : 0;
}

char *strrchr(const char *text, int wanted)
{
	return memrchr(text, wanted, strlen(text) + 1);
}

char *strstr(const char *haystack, const char *needle)
{
	return memmem(haystack, strlen(haystack), needle, strlen(needle));
}

char *stpcpy(char *restrict destination, const char *restrict source)
{
	for (; (*destination = *source); source++, destination++);
	return destination;
}

char *strcpy(char *restrict destination, const char *restrict source)
{
	stpcpy(destination, source);
	return destination;
}

char *stpncpy(char *restrict destination, const char *restrict source, size_t length)
{
	for (; length && (*destination = *source); length--, source++, destination++);
	memset(destination, 0, length);
	return destination;
}

char *strncpy(char *restrict destination, const char *restrict source, size_t length)
{
	stpncpy(destination, source, length);
	return destination;
}

char *strcat(char *restrict destination, const char *restrict source)
{
	strcpy(destination + strlen(destination), source);
	return destination;
}

char *strncat(char *restrict destination, const char *restrict source, size_t length)
{
	char *at = destination + strlen(destination);
	while (length && *source) length--, *at++ = *source++;
	*at = 0;
	return destination;
}

/* Marks each byte of set in a 256-bit map. */
static void mark(size_t map[32 / sizeof(size_t)], const char *set)
{
	memset(map, 0, 32);
	for (; *set; set++) {
		unsigned char byte = (unsigned char)*set;
		map[byte / (8 * sizeof *map)] |= (size_t)1 << byte % (8 * sizeof *map);
	}
}

static int marked(const size_t map[32 / sizeof(size_t)], unsigned char byte)
{
	return (map[byte / (8 * sizeof *map)] >> byte % (8 * sizeof *map)) & 1;
}

size_t strspn(const char *text, const char *accept)
{
	size_t map[32 / sizeof(size_t)];
	mark(map, accept);
	const char *at = text;
	for (; *at && marked(map, (unsigned char)*at); at++);
	return (size_t)(at - text);
}

size_t strcspn(const char *text, const char *reject)
{
	size_t map[32 / sizeof(size_t)];
	mark(map, reject);
	const char *at = text;
	for (; *at && !marked(map, (unsigned char)*at); at++);
	return (size_t)(at - text);
}

char *strpbrk(const char *text, const char *accept)
{
	text += strcspn(text, accept);
	return *text ? (char *)text : 0;
}

char *strsep(char **text, const char *separators)
{
	char *start = *text;
	if (!start) return 0;
	char *end = start + strcspn(start, separators);
	if (*end) *end++ = 0;
	else end = 0;
	*text = end;
	return start;
}

char *strtok_r(char *restrict text, const char *restrict separators, char **restrict state)
{
	if (!text && !(text = *state)) return 0;
	text += strspn(text, separators);
	if (!*text) return *state = 0;
	*state = text + strcspn(text, separators);
	if (**state) *(*state)++ = 0;
	else *state = 0;
	return text;
}

char *strtok(char *restrict text, const char *restrict separators)
{
	static char *state;
	return strtok_r(text, separators, &state);
}

size_t wcslen(const wchar_t *text)
{
	const wchar_t *at = text;
	for (; *at; at++);
	return (size_t)(at - text);
}

wchar_t *wmemchr(const wchar_t *data, wchar_t wanted, size_t length)
{
	for (; length; length--, data++)
		if (*data == wanted) return (wchar_t *)data;
	return 0;
}

int wmemcmp(const wchar_t *left, const wchar_t *right, size_t length)
{
	for (; length && *left == *right; length--, left++, right++);
	return length ? (*left < *right ? -1 : 1) : 0;
}

wchar_t *wmemcpy(wchar_t *restrict destination, const wchar_t *restrict source, size_t length)
{
	return memcpy(destination, source, length * sizeof(wchar_t));
}

wchar_t *wmemmove(wchar_t *destination, const wchar_t *source, size_t length)
{
	return memmove(destination, source, length * sizeof(wchar_t));
}

wchar_t *wmemset(wchar_t *destination, wchar_t value, size_t length)
{
	for (size_t at = 0; at < length; at++) destination[at] = value;
	return destination;
}
