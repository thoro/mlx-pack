// Arm64 libSystem uses unsuffixed 64-bit stat structures.
static uint64_t device(dev_t dev) { return (uint32_t)dev; }

static bool marked(const struct stat *st) {
    return st->st_mode == S_IFREG && (st->st_flags & UF_NODUMP);
}

static int inspect(int dir, const char *path, int flags, struct stat *st) {
    int how = flags & (O_NOFOLLOW | O_SYMLINK) ? AT_SYMLINK_NOFOLLOW : 0;
    if (fstatat(dir, path, st, how))
        return errno == ENOENT && (flags & O_CREAT) ? PASS : -1;
    if (!marked(st)) {
        if (S_ISDIR(st->st_mode) && !in_shim() && !state.child && !state.initialized)
            return openat(dir, path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | (flags & O_NOFOLLOW));
        return PASS;
    }

    // Only the write end escapes. Even a private read outside dyld's hooks
    // fails with EBADF. No data open of the stand-in is ever necessary.
    int ends[2];
    if (pipe(ends)) return -1;
    native_close(ends[0]);
    int fd = ends[1];
    if (fcntl(fd, F_SETNOSIGPIPE, 1) < 0 ||
        ((flags & O_CLOEXEC) && fcntl(fd, F_SETFD, FD_CLOEXEC) < 0)) {
        int saved = errno;
        native_close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

static int shim_fstat(int fd, struct stat *st) {
    Description *file = acquire(fd);
    if (!file) return fstat(fd, st);
    if (st) *st = file->id.file;
    release(file);
    if (!st) { errno = EFAULT; return -1; }
    return 0;
}

// std.Io's awake clock on Darwin is CLOCK_UPTIME_RAW. There is no
// pthread_mutex_clocklock here. Poll only on shared-offset contention.
static int lock_position(pthread_mutex_t *mutex, uint64_t end) {
    int rc;
    while ((rc = pthread_mutex_trylock(mutex)) == EBUSY) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now >= end) return ETIMEDOUT;
        struct timespec delay = {0, end - now < 1000000 ? end - now : 1000000};
        nanosleep(&delay, NULL);
    }
    return rc;
}

static unsigned long argument(int cmd, va_list ap) {
    switch (cmd) {
    case F_GETFD: case F_GETFL: case F_GETOWN: case F_GETNOSIGPIPE: case F_GETLEASE:
    case F_GETPROTECTIONCLASS: case F_GETPROTECTIONLEVEL: case F_FULLFSYNC:
    case F_BARRIERFSYNC: case F_FLUSH_DATA: case F_FREEZE_FS: case F_THAW_FS:
        return 0;
    case F_DUPFD: case F_DUPFD_CLOEXEC: case F_DUPFD_CLOFORK:
    case F_SETFD: case F_SETFL: case F_SETOWN: case F_SETNOSIGPIPE: case F_SETLEASE:
    case F_NOCACHE: case F_NOCACHE_EXT: case F_RDAHEAD: case F_NODIRECT:
    case F_SETPROTECTIONCLASS: case F_GLOBAL_NOCACHE:
        return va_arg(ap, int);
    default: return (uintptr_t)va_arg(ap, void *);
    }
}

static int served_fcntl(int fd, int cmd, unsigned long arg, Description *file) {
    switch (cmd) {
    case F_NOCACHE: case F_NOCACHE_EXT: case F_RDADVISE: case F_RDAHEAD:
        return 0;
    case F_GETPATH:
        if (!arg) { errno = EFAULT; return -1; }
        if (strlen(file->name) >= PATH_MAX) { errno = ENAMETOOLONG; return -1; }
        strcpy((char *)arg, file->name);
        return 0;
    default: return fcntl(fd, cmd, arg);
    }
}

static int cookie_read(void *ctx, char *buf, int n) {
    return (int)shim_read((intptr_t)ctx, buf, n);
}
static fpos_t cookie_seek(void *ctx, fpos_t off, int how) {
    return shim_lseek((intptr_t)ctx, off, how);
}
static int cookie_close(void *ctx) { return shim_close((intptr_t)ctx); }

static FILE *stream_for(int fd) {
    return funopen((void *)(intptr_t)fd, cookie_read, NULL, cookie_seek, cookie_close);
}

static FILE *native_fopen(const char *path, const char *mode) {
    return fopen(path, mode);
}

// The second field is a binding to libSystem, the first is a local rebase.
// Zig std.Io closes through close$NOCANCEL, C through close.
#define PAIR(name) { (const void *)shim_##name, (const void *)name }
__attribute__((used, section("__DATA,__interpose,interposing")))
static const struct { const void *replacement, *original; } hooks[] = {
    PAIR(open), PAIR(openat), PAIR(close), { shim_close, native_close },
    PAIR(dup), PAIR(dup2), PAIR(fcntl), PAIR(fstat), PAIR(lseek),
    PAIR(read), PAIR(pread), PAIR(readv), PAIR(preadv), PAIR(fopen), PAIR(mmap)
};
