// dyld leaves references from the interposing image bound to the originals.
#define HOOK(name) shim_##name
typedef int ModeArg; // mode_t is promoted in variadic calls
#define NEEDS_MODE(f) ((f) & O_CREAT)
#define native_openat openat
#define native_fstatat fstatat
#define native_writev writev
#define native_fcntl fcntl
#define native_lseek lseek
#define native_mmap mmap
#define native_scalar(fd, p, n, off, seq) ((seq) ? read(fd, p, n) : pread(fd, p, n, off))
enum { V_READ, V_PREAD };

extern int native_close(int) __asm("_close$NOCANCEL");

static int native_replace(int fd, int dst, int flags) {
    (void)flags;
    return dup2(fd, dst);
}

static bool streaming(int op, off_t off) {
    (void)off;
    return op == V_READ;
}

static ssize_t native_vectors(int op, int fd, const struct iovec *v, int n, off_t off, int flags) {
    (void)flags;
    return op == V_READ ? readv(fd, v, n) : preadv(fd, v, n, off);
}

typedef struct {
    struct stat file;
    dev_t dev;
    ino_t ino;
} Identity;

static bool identify(int fd, const struct stat *st, Identity *id) {
    struct stat pipe;
    if (fstat(fd, &pipe)) return false;
    *id = (Identity){*st, pipe.st_dev, pipe.st_ino};
    return true;
}

static bool matches(int fd, const Identity *id) {
    struct stat st;
    return !fstat(fd, &st) && S_ISFIFO(st.st_mode) && st.st_dev == id->dev && st.st_ino == id->ino;
}
