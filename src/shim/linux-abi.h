// glibc aliases, fortified calls, O_PATH and GNU stdio.
#include <dlfcn.h>
#define ALIAS(name, target) extern __typeof(target) name __attribute__((alias(#target)))

static int served_fcntl(int fd, int cmd, unsigned long arg, Description *file) {
    (void)file;
    return native_fcntl(fd, cmd, arg);
}

// Sync checks the same exact mode after sizing the file (linux.zig).
static bool marked(const struct stat *st) {
    return st->st_mode == (S_IFREG | S_ISVTX);
}

static uint64_t device(dev_t dev) {
    return ((uint64_t)major(dev) << 32) | minor(dev);
}

static int inspect(int dir, const char *path, int flags, struct stat *st) {
    if (flags & O_PATH) return PASS;
    int fd = syscall(SYS_openat, dir, path, O_PATH | (flags & (O_NOFOLLOW | O_CLOEXEC)), 0);
    if (fd < 0) return errno == ENOENT && (flags & O_CREAT) ? PASS : -1;
    if (syscall(SYS_fstat, fd, st)) {
        syscall(SYS_close, fd);
        errno = EIO;
        return -1;
    }
    return fd;
}

static int lock_position(pthread_mutex_t *mutex, uint64_t end) {
    struct timespec until = {end / 1000000000, end % 1000000000};
    return pthread_mutex_clocklock(mutex, CLOCK_MONOTONIC, &until);
}

extern void __chk_fail(void) __attribute__((noreturn));
/// Preserve glibc's missing-mode check.
int __openat_2(int dir, const char *path, int flags) {
    if (NEEDS_MODE(flags)) __chk_fail();
    return do_open(dir, path, flags, 0);
}
ALIAS(__openat64_2, __openat_2);
/// Fortified open without a directory.
int __open_2(const char *path, int flags) { return __openat_2(AT_FDCWD, path, flags); }
ALIAS(__open64_2, __open_2);

/// Atomically replace a descriptor with optional close-on-exec.
int dup3(int fd, int dst, int flags) { return duplicate(fd, dst, flags, REPLACE); }

static unsigned long argument(int cmd, va_list ap) {
    unsigned long arg = 0;
    switch (cmd) {
    case F_GETFD: case F_GETFL: case F_GETOWN: case F_GETSIG: case F_GETLEASE:
    case F_GETPIPE_SZ: case F_GET_SEALS: break;
    case F_DUPFD: case F_DUPFD_CLOEXEC: case F_SETFD: case F_SETFL: case F_SETOWN:
    case F_SETSIG: case F_SETLEASE: case F_SETPIPE_SZ: case F_ADD_SEALS:
        arg = va_arg(ap, int); break;
    case F_NOTIFY: arg = va_arg(ap, unsigned long); break;
    default: arg = (uintptr_t)va_arg(ap, void *); break;
    }
    return arg;
}

/// Check the destination before a fortified read.
ssize_t __read_chk(int fd, void *p, size_t count, size_t size) {
    if (count > size) __chk_fail();
    return read(fd, p, count);
}
/// Check the destination before a fortified pread.
ssize_t __pread_chk(int fd, void *p, size_t count, off_t off, size_t size) {
    if (count > size) __chk_fail();
    return pread(fd, p, count, off);
}
ALIAS(__pread64_chk, __pread_chk);

/// Recognize the Linux offset -1 convention and reject unsupported RWF flags.
ssize_t preadv2(int fd, const struct iovec *v, int n, off_t off, int flags) {
    return vectors(SYS_preadv2, fd, v, n, off, flags);
}
ALIAS(preadv64v2, preadv2);

/// Remote files have no kernel page cache.
int posix_fadvise(int fd, off_t off, off_t len, int advice) {
    int saved = errno;
    Description *f = acquire(fd);
    int rc = f || !syscall(SYS_fadvise64, fd, off, len, advice) ? 0 : errno;
    release(f);
    errno = saved;
    return rc;
}
ALIAS(posix_fadvise64, posix_fadvise);
/// Ignore speculative page-cache fills for virtual files.
ssize_t readahead(int fd, off64_t off, size_t count) {
    Description *f = acquire(fd);
    if (!f) return syscall(SYS_readahead, fd, off, count);
    release(f);
    return 0;
}

static ssize_t cookie_read(void *ctx, char *buf, size_t n) {
    return read((intptr_t)ctx, buf, n);
}
static int cookie_seek(void *ctx, off64_t *off, int how) {
    off_t pos = lseek((intptr_t)ctx, *off, how);
    if (pos == -1) return -1;
    *off = pos;
    return 0;
}
static int cookie_close(void *ctx) { return close((intptr_t)ctx); }

static FILE *stream_for(int fd) {
    return fopencookie((void *)(intptr_t)fd, "r", (cookie_io_functions_t){
        .read = cookie_read, .seek = cookie_seek, .close = cookie_close
    });
}

static FILE *native_fopen(const char *path, const char *mode) {
    FILE *(*next)(const char *, const char *) = dlsym(RTLD_NEXT, "fopen");
    if (!next) { errno = ENOSYS; return NULL; }
    return next(path, mode);
}

ALIAS(open64, open);
ALIAS(openat64, openat);
ALIAS(fcntl64, fcntl);
ALIAS(pread64, pread);
ALIAS(preadv64, preadv);
ALIAS(lseek64, lseek);
ALIAS(mmap64, mmap);
ALIAS(fopen64, fopen);
