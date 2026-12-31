// The files a Blood program links, each as read-only data of the executable. A Blood byte string of
// 36 MB needs over 6 GB of memory to compile, and `#embed` about 230 MB. The files end in `.inc`,
// which Blood's cache of compiled C watches as it watches headers.
typedef __SIZE_TYPE__ size;
typedef void lend(const unsigned char *bytes, size len);

// The heap in the stored image starts 16 bytes into a page, where an allocator starts a cell's heap,
// so `blood/pages` can map the one over the other. `image.inc` starts with those 16 bytes.
#define OFFSET 16
_Alignas(4096) static const unsigned char image[] = {
#embed "image.inc"
};

static const unsigned char locales[] = {
#embed "locales.inc"
};

void zembed_realm_image(lend *to) { to(image + OFFSET, sizeof image - OFFSET); }

void zembed_realm_locales(lend *to) { to(locales, sizeof locales); }
