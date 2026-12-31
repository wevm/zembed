// The compressed realm image and prelude, as read-only data of a module for Wasm (`realm.c`), and
// the image such a module keeps once it is unpacked.
typedef __SIZE_TYPE__ size;
typedef void lend(const unsigned char *bytes, size len);
extern void *malloc(size bytes);

static const unsigned char packed[] = {
#embed "packed.inc"
};
static unsigned char *kept;
static size kept_len;

void zembed_realm_packed(lend *to) { to(packed, sizeof packed); }

int zembed_realm_kept(lend *to) {
  if (kept == 0) return 0;
  to(kept, kept_len);
  return 1;
}

// The first caller's bytes stay until the program ends.
int zembed_realm_keep(const unsigned char *bytes, size len) {
  if (kept != 0) return 1;
  unsigned char *to = malloc(len);
  if (to == 0) return 0;
  __builtin_memcpy(to, bytes, len);
  kept_len = len;
  kept = to;
  return 1;
}
