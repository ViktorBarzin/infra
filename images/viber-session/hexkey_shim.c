/*
 * hexkey_shim.so: LD_PRELOAD into Viber Desktop to catch its store key
 * (specs/003-viber research.md R2, key.memory-only).
 *
 * Viber links sqlite statically and opens its store with
 * "PRAGMA hexkey='<64 hex>'", so sqlite3_key cannot be interposed. The
 * statement does pass through libc memcpy. This shim interposes memcpy (and
 * __memcpy_chk, its fortified twin): the first buffer that holds "PRAGMA"
 * and "hexkey='" followed by 64 hex digits and a quote is written once to
 * $VIBER_KEY_FILE (default /run/viber/key, a memory-backed volume), mode 600,
 * through a temp file and a rename. Every call is then forwarded unchanged.
 * Requiring the 64 hex digits skips the "PRAGMA hexkey='%1'" template.
 * The shim never logs and never prints the buffer.
 *
 * Build: cc -O2 -shared -fPIC -fno-builtin -fno-tree-loop-distribute-patterns
 *        -o hexkey_shim.so hexkey_shim.c -ldl
 * (the two -f flags stop the compiler from turning the fallback byte loop
 * back into a memcpy call, which would recurse).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <unistd.h>

typedef void *(*memcpy_fn)(void *, const void *, size_t);
typedef void *(*memcpy_chk_fn)(void *, const void *, size_t, size_t);

static memcpy_fn real_memcpy;
static memcpy_chk_fn real_memcpy_chk;
/* 0: still looking, 1: one thread is writing or has written the key. */
static atomic_int captured;
/* Set while this thread is inside the shim (dlsym, file writes). */
static __thread int busy __attribute__((tls_model("initial-exec")));

#define MIN_LEN 80   /* strlen("PRAGMA hexkey='") + 64 + 1: the bare statement, no NUL */
#define MAX_LEN 4096 /* the statement is short; skip bulk copies */

static void *byte_copy(void *dst, const void *src, size_t n) {
    volatile unsigned char *d = dst;
    const volatile unsigned char *s = src;
    for (size_t i = 0; i < n; i++)
        d[i] = s[i];
    return dst;
}

static int is_hex(unsigned char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

/* "hexkey='" + 64 hex + "'" somewhere in buf, and "PRAGMA" somewhere too. */
static int holds_key(const unsigned char *buf, size_t n) {
    static const char tag[] = "hexkey='";
    const size_t tag_len = sizeof(tag) - 1;
    if (n < MIN_LEN || n > MAX_LEN)
        return 0;
    if (!memmem(buf, n, "PRAGMA", 6))
        return 0;
    const unsigned char *p = buf;
    size_t left = n;
    while (left >= tag_len + 65) {
        const unsigned char *hit = memmem(p, left, tag, tag_len);
        if (!hit)
            return 0;
        size_t off = (size_t)(hit - buf) + tag_len;
        if (n - off >= 65) {
            size_t i = 0;
            while (i < 64 && is_hex(buf[off + i]))
                i++;
            if (i == 64 && buf[off + 64] == '\'')
                return 1;
        }
        p = hit + 1;
        left = n - (size_t)(p - buf);
    }
    return 0;
}

static void write_key(const unsigned char *buf, size_t n) {
    const char *path = getenv("VIBER_KEY_FILE");
    if (!path || !*path)
        path = "/run/viber/key";
    char tmp[4096];
    int len = snprintf(tmp, sizeof(tmp), "%s.%ld.tmp", path, (long)getpid());
    if (len <= 0 || (size_t)len >= sizeof(tmp))
        return;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0)
        return;
    fchmod(fd, 0600);
    size_t done = 0;
    while (done < n) {
        ssize_t w = write(fd, buf + done, n - done);
        if (w <= 0)
            break;
        done += (size_t)w;
    }
    close(fd);
    if (done == n && rename(tmp, path) == 0)
        return;
    unlink(tmp);
}

static void inspect(const void *src, size_t n) {
    if (atomic_load_explicit(&captured, memory_order_relaxed) || busy)
        return;
    busy = 1;
    if (holds_key(src, n)) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&captured, &expected, 1))
            write_key(src, n);
    }
    busy = 0;
}

static void resolve(void) {
    busy = 1;
    if (!real_memcpy)
        real_memcpy = (memcpy_fn)dlsym(RTLD_NEXT, "memcpy");
    if (!real_memcpy_chk)
        real_memcpy_chk = (memcpy_chk_fn)dlsym(RTLD_NEXT, "__memcpy_chk");
    busy = 0;
}

void *memcpy(void *dst, const void *src, size_t n) {
    if (!real_memcpy) {
        if (busy)
            return byte_copy(dst, src, n);
        resolve();
        if (!real_memcpy)
            return byte_copy(dst, src, n);
    }
    inspect(src, n);
    return real_memcpy(dst, src, n);
}

void *__memcpy_chk(void *dst, const void *src, size_t n, size_t dstlen) {
    if (!real_memcpy_chk) {
        if (busy)
            return byte_copy(dst, src, n);
        resolve();
        if (!real_memcpy_chk)
            return byte_copy(dst, src, n);
    }
    inspect(src, n);
    return real_memcpy_chk(dst, src, n, dstlen);
}

/* key.memory-only: Viber holds the store key in memory. No core file and no
 * crash-handler minidump may copy that memory to the volume, so Viber's
 * process is marked not dumpable as soon as the shim loads. */
__attribute__((constructor)) static void no_core_dumps(void) {
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);
}
