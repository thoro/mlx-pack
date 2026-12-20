// Call the kernel directly to avoid recursively entering our glibc wrappers.
#include <sys/syscall.h>
#include <sys/sysmacros.h>

#define HOOK(name) name
typedef mode_t ModeArg;
#define NEEDS_MODE(f) (((f) & O_CREAT) || ((f) & O_TMPFILE) == O_TMPFILE)
#define native_openat(...) syscall(SYS_openat, __VA_ARGS__)
#define native_fstatat(...) syscall(SYS_newfstatat, __VA_ARGS__)
#define native_writev(...) syscall(SYS_writev, __VA_ARGS__)
#define native_close(fd) syscall(SYS_close, fd)
#define native_fcntl(...) syscall(SYS_fcntl, __VA_ARGS__)
#define native_replace(...) syscall(SYS_dup3, __VA_ARGS__)
#define native_lseek(...) syscall(SYS_lseek, __VA_ARGS__)
#define native_mmap(...) ((void *)syscall(SYS_mmap, __VA_ARGS__))
#define native_scalar(fd, p, n, off, seq) syscall((seq) ? SYS_read : SYS_pread64, fd, p, n, off)
#define native_vectors(op, fd, v, n, off, flags) syscall(op, fd, v, n, off, 0L, flags)
enum { V_READ = SYS_readv, V_PREAD = SYS_preadv };

static bool streaming(int op, off_t off) {
    return op == V_READ || (op == SYS_preadv2 && off == -1);
}

typedef struct { dev_t dev; ino_t ino; } Identity;

static bool identify(int fd, const struct stat *st, Identity *id) {
    (void)fd;
    *id = (Identity){st->st_dev, st->st_ino};
    return true;
}

static bool matches(int fd, const Identity *id) {
    struct stat st;
    return !syscall(SYS_fstat, fd, &st) && st.st_dev == id->dev && st.st_ino == id->ino;
}
