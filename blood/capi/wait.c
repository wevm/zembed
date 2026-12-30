// The waits on an address that Blood's runtime calls on Apple systems, for the versions before
// macOS 14.4 and iOS 17.4, whose C library lacks them. release.sh compiles this file into the
// libraries for Apple targets, which run from macOS 11.0 and iOS 17.0.
//
// A waiter compares the word under the lock of its address's bucket and sleeps on the bucket's
// condition. A waker takes that lock after it changed the word, so no wake falls between the two.
// Addresses share buckets, so a wake can reach another waiter, which its caller expects: each one
// reads its word again.
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>

enum { BUCKETS = 64 };

static struct {
  pthread_mutex_t lock;
  pthread_cond_t changed;
} buckets[BUCKETS] = {[0 ... BUCKETS - 1] = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER}};

static uint32_t bucket_of(const void *address) {
  uint64_t bits = (uint64_t)(uintptr_t)address >> 2;
  return (uint32_t)((bits * 0x9e3779b97f4a7c15ull) >> 58);
}

// Sleeps while the word at `address` holds `value`, for `ns` nanoseconds or without end at 0.
static int wait_while(void *address, uint64_t value, size_t size, uint64_t ns) {
  if (size != 4) { errno = EINVAL; return -1; }
  uint32_t at = bucket_of(address);
  int code = 0;
  pthread_mutex_lock(&buckets[at].lock);
  if (atomic_load_explicit((_Atomic uint32_t *)address, memory_order_seq_cst) == (uint32_t)value) {
    if (ns == 0) {
      code = pthread_cond_wait(&buckets[at].changed, &buckets[at].lock);
    } else {
      struct timespec span = {(time_t)(ns / 1000000000u), (long)(ns % 1000000000u)};
      code = pthread_cond_timedwait_relative_np(&buckets[at].changed, &buckets[at].lock, &span);
    }
  }
  pthread_mutex_unlock(&buckets[at].lock);
  if (code == 0) return 0;
  errno = code;
  return -1;
}

int os_sync_wait_on_address(void *address, uint64_t value, size_t size, uint32_t flags) {
  (void)flags;
  return wait_while(address, value, size, 0);
}

int os_sync_wait_on_address_with_timeout(void *address, uint64_t value, size_t size, uint32_t flags,
                                         uint32_t clock, uint64_t ns) {
  (void)flags, (void)clock;
  if (ns == 0) { errno = EINVAL; return -1; }
  return wait_while(address, value, size, ns);
}

int os_sync_wake_by_address_all(void *address, size_t size, uint32_t flags) {
  (void)size, (void)flags;
  uint32_t at = bucket_of(address);
  pthread_mutex_lock(&buckets[at].lock);
  pthread_cond_broadcast(&buckets[at].changed);
  pthread_mutex_unlock(&buckets[at].lock);
  return 0;
}

// Wakes the whole bucket, since the condition cannot pick the waiters of one address.
int os_sync_wake_by_address_any(void *address, size_t size, uint32_t flags) {
  return os_sync_wake_by_address_all(address, size, flags);
}
