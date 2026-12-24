#!/usr/bin/env bash
# Exercise DXMT's native SQLite shader bridge with a temporary DB, no Wine or GPU.
# Usage: tests/dxmt/run-shader-cache.sh [patched DXMT tree] [--bench]
# --bench omits statement instrumentation so it can also time the previous patch level.
# TMPDIR selects the parent of the temporary build and database.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
src="$repo/build/dxmt-src"
if [[ $# -gt 0 && $1 != -* ]]; then src=$1; shift; fi
src="$src/src/winemetal/unix"
case "$#:${1:-}" in
  0:) mode=-DCHECK_STATEMENTS ;;
  1:--bench) mode=-DBENCHMARK ;;
  *) printf 'usage: %s [patched DXMT tree] [--bench]\n' "$0" >&2; exit 2 ;;
esac
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT

clang -O2 -fblocks -fno-objc-arc -framework Foundation -lsqlite3 -DDXMT_NO_PRIVATE_API \
  "$mode" -I"$src" -x objective-c -o "$work/cache" - <<'OBJC'
#import <Foundation/Foundation.h>
#include <assert.h>
#include <time.h>
#include <sqlite3.h>

#ifdef CHECK_STATEMENTS
static unsigned resets, bound, releases;
static void release_mapping(dispatch_data_t data) {
  assert(!bound && "mapped bytes released while bound to SQLite");
  ++releases;
  dispatch_release(data);
}
#pragma push_macro("dispatch_release")
#undef dispatch_release
#define dispatch_release(data) release_mapping(data)
#define sqlite3_reset(stmt) (++resets, sqlite3_reset(stmt))
#define sqlite3_bind_blob64(...) (bound = 1, sqlite3_bind_blob64(__VA_ARGS__))
#define sqlite3_clear_bindings(stmt) (bound = 0, sqlite3_clear_bindings(stmt))
#endif
#include <cache.c>
#ifdef CHECK_STATEMENTS
#pragma pop_macro("dispatch_release")
#endif

/* Stand in for the 32-bit memory window normally exported by Wine. */
unsigned long long __wine_wow_window_base;

static void check_statement(void) {
#ifdef CHECK_STATEMENTS
  assert(resets == 1 && !bound);
  resets = 0;
#endif
}

static dispatch_data_t get(obj_handle_t reader, const void *key, size_t length) {
  struct unixcall_cache_get req = {.cache = reader, .key.ptr = key, .key_length = length};
  assert(_CacheReader_get(&req) == 0);
  check_statement();
  return (dispatch_data_t)req.ret_data;
}

static void put(obj_handle_t writer, const void *key, size_t length, const void *value, size_t size) {
  dispatch_data_t data;
  if (size > 1) {
    /* Mapping separate regions can allocate storage owned only by the map. */
    size_t split = size / 2;
    dispatch_data_t a = dispatch_data_create(value, split, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    dispatch_data_t b = dispatch_data_create((const uint8_t *)value + split, size - split, nil,
                                             DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    data = dispatch_data_create_concat(a, b);
    dispatch_release(a);
    dispatch_release(b);
  } else {
    data = dispatch_data_create(value, size, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  }
  struct unixcall_cache_set req = {.cache = writer, .key.ptr = key, .key_length = length,
                                   .value_data = (obj_handle_t)data};
  assert(_CacheWriter_set(&req) == 0);
  check_statement();
#ifdef CHECK_STATEMENTS
  assert(releases == 1);
  releases = 0;
#endif
  dispatch_release(data);
}

static void expect(dispatch_data_t data, const void *expected, size_t size) {
  assert(data);
  const void *bytes;
  size_t len;
  dispatch_data_t flat = dispatch_data_create_map(data, &bytes, &len);
  assert(len == size && !memcmp(bytes, expected, size));
  dispatch_release(flat);
  dispatch_release(data);
}

int main(int argc, char **argv) {
  assert(argc == 2);
  @autoreleasepool {
    struct unixcall_cache_alloc_init db = {.path.ptr = argv[1], .version = 7};
    assert(!_CacheWriter_alloc_init(&db) && db.ret_cache);
    obj_handle_t writer = db.ret_cache;
    assert(!_CacheReader_alloc_init(&db) && db.ret_cache);
    obj_handle_t reader = db.ret_cache;
    uint8_t key[40] = {1}, value[4096] = {2, 0, 3};
    value[4095] = 4;
    assert(!get(reader, key, sizeof(key)));
    put(writer, key, sizeof(key), value, sizeof(value));
    dispatch_data_t held = get(reader, key, sizeof(key));
    assert(held);
    key[39] = 1;
    assert(!get(reader, key, sizeof(key)));
    __wine_wow_window_base = (uintptr_t)key & ~UINT64_C(0xffffffff);
    const void *guest = wmt_guest_ptr(key);
    assert(guest && guest != key);
    put(writer, guest, sizeof(key), "B", 1);
    key[39] = 0;
    put(writer, key, sizeof(key), "new", 3);
    assert(!get(reader, key, sizeof(key) - 1));
    expect(get(reader, guest, sizeof(key)), "new", 3);
    __wine_wow_window_base = 0;
    key[39] = 1;
    expect(get(reader, key, sizeof(key)), "B", 1);
#ifdef BENCHMARK
    for (unsigned i = 0; i < 256; i++) {
      key[39] = i;
      put(writer, key, sizeof(key), value, sizeof(value));
    }
    for (unsigned i = 0; i < 256; i++) {
      key[39] = i;
      expect(get(reader, key, sizeof(key)), value, sizeof(value));
    }
    const unsigned n = 100000;
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (unsigned i = 0; i < n; i++) {
      key[39] = i & 255;
      dispatch_data_t hit = get(reader, key, sizeof(key));
      assert(hit);
      dispatch_release(hit);
    }
    printf("%u warm 4 KiB hits, %.1f ns/hit\n", n,
           (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / n);
#endif
    [(id)reader release];
    [(id)writer release];
    expect(held, value, sizeof(value));
    puts("DXMT: shader misses, binary keys, replacement and held data passed");
  }
}
OBJC
"$work/cache" "$work/shaders.db"
