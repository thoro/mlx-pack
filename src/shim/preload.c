// One descriptor table, position and transfer path. Only the ABI adapters
// below know how to reach the original libc calls and create a probe fd.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(off_t) == 8, "requires 64-bit file offsets");
#ifdef __APPLE__
#include "macos.h"
#else
#include "linux.h"
#endif

typedef struct Reader Reader;
typedef struct Remote Remote;
#pragma GCC visibility push(hidden)
extern Reader *mp_init(void (*enter)(void), void (*message)(const char *, const char *),
                       const char **reason, uint64_t dev, uint64_t ino, bool root);
extern Remote *mp_lookup(Reader *, uint64_t dev, uint64_t ino, const char **name);
extern bool mp_pin(Remote *);
extern void mp_unpin(Remote *);
extern uint64_t mp_deadline(Remote *);
extern ssize_t mp_read(Remote *, const struct iovec *, size_t, uint64_t, uint64_t);
extern void mp_fork(Reader *, int phase);
#pragma GCC visibility pop

typedef struct {
    Remote *remote;
    const char *name;
    Identity id;
    off_t size, offset;
    pthread_mutex_t position;
    atomic_uint refs; // descriptors plus readers that have left the table lock
} Description;

typedef struct Entry {
    int fd;
    Description *file;
    struct Entry *next;
} Entry;

static _Thread_local bool internal;
static struct {
    pthread_once_t logging;
    pthread_mutex_t starting, lock;
    pthread_cond_t ready;
    bool loading;
    atomic_bool initialized;
    bool fork_ready;
    _Atomic(Reader *) reader;
    Entry *slots[256];
    atomic_int log;
    atomic_bool warned_child;
    atomic_bool warned_child_open, warned_internal, warned_unindexed, warned_pin;
    bool child;
    atomic_bool loaded; // set by the constructor
} state = {
    .logging = PTHREAD_ONCE_INIT, .starting = PTHREAD_MUTEX_INITIALIZER,
    .ready = PTHREAD_COND_INITIALIZER, .lock = PTHREAD_MUTEX_INITIALIZER, .log = STDERR_FILENO
};

static int served_fcntl(int, int, unsigned long, Description *);
static FILE *stream_for(int);
static FILE *native_fopen(const char *, const char *);
static unsigned long argument(int, va_list);
enum { PASS = -2 };
static int inspect(int, const char *, int, struct stat *);
static bool marked(const struct stat *);
static uint64_t device(dev_t);
static int lock_position(pthread_mutex_t *, uint64_t);

// dyld can run an interposer while libSystem itself initializes, before
// this image's thread-locals exist. Until the constructor has run, treat
// every call as internal and read no thread-local.
static bool in_shim(void) {
    return !atomic_load_explicit(&state.loaded, memory_order_acquire) || internal;
}

static void message(const char *cause, const char *name) {
    struct iovec v[] = {
        { "mlx-pack: ", 10 }, { (void *)cause, strlen(cause) },
        { (void *)name, strlen(name) }, { "\n", 1 }
    };
    native_writev(state.log, v, 4);
}

static void warn_once(atomic_bool *warned, const char *cause) {
    if (!atomic_exchange(warned, true)) message(cause, "");
}

static void configure_log(void) {
    const char *path = getenv("MLX_PACK_LOG");
    if (!path || !*path) return;
    struct stat st;
    if (!native_fstatat(AT_FDCWD, path, &st, 0)) {
        if (marked(&st)) {
            warn_once(&state.warned_internal, "internal placeholder open refused");
            return;
        }
    } else if (errno != ENOENT) return;
    int fd = native_openat(AT_FDCWD, path,
                           O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_CLOEXEC, 0600);
    if (fd >= 0) state.log = fd;
}

static void wait_for_startup(void) {
    pthread_mutex_lock(&state.starting);
    while (state.loading) pthread_cond_wait(&state.ready, &state.starting);
}

static void prepare_fork(void) {
    wait_for_startup();
    pthread_mutex_lock(&state.lock);
    if (!state.child && state.reader) mp_fork(state.reader, 0);
}
static void parent_fork(void) {
    if (!state.child && state.reader) mp_fork(state.reader, 1);
    pthread_mutex_unlock(&state.lock);
    pthread_mutex_unlock(&state.starting);
}
static void child_fork(void) {
    internal = true;
    if (!state.child && state.reader) mp_fork(state.reader, 2);
    state.child = true;
    internal = false;
    pthread_mutex_unlock(&state.lock);
    pthread_mutex_unlock(&state.starting);
}

static void enter(void) { internal = true; }

// A child may make the first placeholder open in the entire process tree.
__attribute__((constructor)) static void register_fork(void) {
    state.fork_ready = !pthread_atfork(prepare_fork, parent_fork, child_fork);
    atomic_store_explicit(&state.loaded, true, memory_order_release);
}

static void initialize(const struct stat *st) {
    internal = true;
    wait_for_startup();
    if (state.initialized) goto done;
    state.loading = true;
    pthread_mutex_unlock(&state.starting);
    pthread_once(&state.logging, configure_log);
    const char *reason = "cannot register fork handlers";
    Reader *reader = NULL;
    if (state.fork_ready)
        reader = mp_init(enter, message, &reason, device(st->st_dev), st->st_ino, S_ISDIR(st->st_mode));
    if (!reader && !reason) goto finished; // different tree or unindexed marker
    if (!reader) message("preload disabled: ", reason);
    state.reader = reader;
    state.initialized = true;
finished:
    pthread_mutex_lock(&state.starting);
    state.loading = false;
    pthread_cond_broadcast(&state.ready);
done:
    pthread_mutex_unlock(&state.starting);
    internal = false;
}

static Entry **slot(int fd) {
    Entry **p = &state.slots[(unsigned)fd % 256];
    while (*p && (*p)->fd != fd) p = &(*p)->next;
    return p;
}

static Description *detach(int fd) {
    Entry **p = slot(fd);
    if (!*p) return NULL;
    Entry *old = *p;
    *p = old->next;
    Description *file = old->file;
    free(old);
    return file;
}

// Never take a lease or perform transport I/O while holding the table lock.
static void release(Description *f) {
    if (!f || atomic_fetch_sub(&f->refs, 1) != 1) return;
    if (!state.child) {
        int saved = errno;
        internal = true;
        mp_unpin(f->remote);
        internal = false;
        pthread_mutex_destroy(&f->position);
        errno = saved;
    }
    free(f);
}

static Description *checked(int fd, Description **stale) {
    Entry *e = *slot(fd);
    if (!e) return NULL;
    if (matches(fd, &e->file->id)) return e->file;
    *stale = detach(fd);
    return NULL;
}

static Description *acquire(int fd) {
    if (in_shim() || !state.reader || fd < 0) return NULL;
    Description *stale = NULL;
    pthread_mutex_lock(&state.lock);
    Description *file = checked(fd, &stale);
    if (file) atomic_fetch_add(&file->refs, 1);
    pthread_mutex_unlock(&state.lock);
    release(stale);
    return file;
}

static int install(int fd, struct stat *st, Remote *remote, const char *name) {
    Description *f = malloc(sizeof(*f));
    Entry *e = malloc(sizeof(*e));
    if (!f || !e) {
        free(f);
        free(e);
        return ENOMEM;
    }
    *f = (Description){ .size = st->st_size,
        .remote = remote, .name = name, .refs = 1, .position = PTHREAD_MUTEX_INITIALIZER };
    if (!identify(fd, st, &f->id)) {
        free(e);
        free(f);
        return EIO;
    }
    internal = true;
    bool pinned = mp_pin(remote);
    internal = false;
    if (!pinned) {
        warn_once(&state.warned_pin, "cannot pin placeholder");
        free(e);
        free(f);
        return EIO;
    }
    pthread_mutex_lock(&state.lock);
    Description *old = detach(fd);
    *e = (Entry){ fd, f, NULL };
    *slot(fd) = e;
    pthread_mutex_unlock(&state.lock);
    release(old);
    return 0;
}

// The kernel resolves dirfds, symlinks and relative paths. inspect returns
// a descriptor safe against bypass reads, or PASS for ordinary native opens.
static int probe(int dir, const char *path, int flags) {
    struct stat st;
    int fd = inspect(dir, path, flags, &st);
    if (fd < 0) return fd;
    int err = EIO;
    if (!marked(&st)) {
        if (!in_shim() && !state.child && S_ISDIR(st.st_mode) && !state.initialized) {
            struct stat marker;
            if (!native_fstatat(fd, ".mlx-pack-index", &marker, AT_SYMLINK_NOFOLLOW))
                initialize(&st);
        }
        native_close(fd);
        return PASS;
    }

    // Even root must never get a data descriptor for a sparse placeholder.
    if (in_shim()) {
        warn_once(&state.warned_internal, "internal placeholder open refused");
        goto fail;
    }
    if (state.child) {
        warn_once(&state.warned_child_open, "placeholder open after fork");
        goto fail;
    }
    if (!state.initialized) initialize(&st);
    if (!state.reader && state.initialized) goto fail; // initialize logged the reason
    const char *name;
    Remote *remote = state.reader ? mp_lookup(state.reader, device(st.st_dev), st.st_ino, &name) : NULL;
    if (!remote) {
        warn_once(&state.warned_unindexed, "placeholder absent from reader index");
        goto fail;
    }
    if (flags & (O_ACCMODE | O_TRUNC | O_APPEND)) err = EROFS;
    else if (flags & O_DIRECTORY) err = ENOTDIR;
    else if ((flags & (O_EXCL | O_CREAT)) == (O_EXCL | O_CREAT)) err = EEXIST;
    else err = install(fd, &st, remote, name);
    if (!err) return fd;
fail:
    native_close(fd);
    errno = err;
    return -1;
}

static int do_open(int dir, const char *path, int flags, mode_t mode) {
    int fd = probe(dir, path, flags);
    return fd == PASS ? (int)native_openat(dir, path, flags, mode) : fd;
}

#define OPEN_BODY(dir) do {                       \
    mode_t mode = 0;                               \
    if (NEEDS_MODE(flags)) {                        \
        va_list ap; va_start(ap, flags);            \
        mode = va_arg(ap, ModeArg); va_end(ap);      \
    }                                               \
    return do_open(dir, path, flags, mode);         \
} while (0)
/// Open relative to the working directory.
int HOOK(open)(const char *path, int flags, ...) { OPEN_BODY(AT_FDCWD); }
/// Open relative to a supplied directory.
int HOOK(openat)(int dir, const char *path, int flags, ...) { OPEN_BODY(dir); }

/// Drop the mapping with the descriptor, leaving active reads and aliases alive.
int HOOK(close)(int fd) {
    if (in_shim() || !state.reader) return native_close(fd);
    pthread_mutex_lock(&state.lock);
    Description *f = detach(fd);
    int rc = native_close(fd);
    pthread_mutex_unlock(&state.lock);
    release(f);
    return rc;
}

// F_DUPFD is zero. Use a separate sentinel for exact replacement.
enum { REPLACE = -1 };
static int duplicate(int fd, int dst, int flags, int cmd) {
    if (in_shim() || !state.reader)
        return cmd != REPLACE ? native_fcntl(fd, cmd, dst) : native_replace(fd, dst, flags);
    Description *stale = NULL, *old = NULL;
    pthread_mutex_lock(&state.lock);
    Description *f = checked(fd, &stale);
    Entry *e = f ? malloc(sizeof(*e)) : NULL;
    int n = -1;
    if (f && !e) errno = ENOMEM;
    else n = cmd != REPLACE ? native_fcntl(fd, cmd, dst) : native_replace(fd, dst, flags);
    if (n >= 0) {
        old = detach(n);
        if (f) {
            atomic_fetch_add(&f->refs, 1);
            *e = (Entry){ n, f, NULL };
            *slot(n) = e;
        }
    } else free(e);
    pthread_mutex_unlock(&state.lock);
    release(stale);
    release(old);
    return n;
}

/// Share the original open description.
int HOOK(dup)(int fd) { return duplicate(fd, 0, 0, F_DUPFD); }
/// Handle the self-dup exception before replacement.
int HOOK(dup2)(int fd, int dst) {
    if (fd == dst) return native_fcntl(fd, F_GETFD, 0) < 0 ? -1 : fd;
    return duplicate(fd, dst, 0, REPLACE);
}
/// Interpret only the commands that affect virtual descriptions.
int HOOK(fcntl)(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    unsigned long arg = argument(cmd, ap);
    va_end(ap);
    if (cmd == F_DUPFD || cmd == F_DUPFD_CLOEXEC
#ifdef F_DUPFD_CLOFORK
        || cmd == F_DUPFD_CLOFORK
#endif
    ) return duplicate(fd, arg, 0, cmd);
    Description *f = acquire(fd);
    if (f) {
        int result = cmd == F_GETFL ? O_RDONLY : served_fcntl(fd, cmd, arg, f);
        release(f);
        return result;
    }
    return native_fcntl(fd, cmd, arg);
}

static ssize_t transfer(Description *f, const struct iovec *v, int n, off_t off, bool sequential) {
    if (state.child) {
        if (!atomic_exchange(&state.warned_child, true)) message("read after fork: ", f->name);
        errno = EIO;
        return -1;
    }
    if (n < 0 || n > IOV_MAX || (!sequential && off < 0)) { errno = EINVAL; return -1; }
    if (n == 0) return 0;
    if (!v) { errno = EFAULT; return -1; }
    size_t total = 0;
    for (int i = 0; i < n; ++i) {
        if (v[i].iov_len > SSIZE_MAX - total) { errno = EINVAL; return -1; }
        if (v[i].iov_len && !v[i].iov_base) { errno = EFAULT; return -1; }
        total += v[i].iov_len;
    }
    // Readers sharing an offset also share the outage. Waiting for the
    // preceding read must not restart this call's recovery timeout.
    uint64_t end = mp_deadline(f->remote);
    if (sequential) {
        if (lock_position(&f->position, end)) {
            errno = EIO;
            return -1;
        }
        off = f->offset;
    }
    internal = true;
    ssize_t got = mp_read(f->remote, v, n, off, end);
    internal = false;
    if (sequential) {
        if (got > 0) f->offset += got;
        pthread_mutex_unlock(&f->position);
    }
    if (got < 0) errno = EIO;
    return got;
}

static ssize_t scalar(int fd, void *p, size_t count, off_t off, bool sequential) {
    Description *f = acquire(fd);
    if (!f) return native_scalar(fd, p, count, off, sequential);
    struct iovec v = {p, count};
    ssize_t got = transfer(f, &v, 1, off, sequential);
    release(f);
    return got;
}

/// Sequential read sharing the offset with duplicates.
ssize_t HOOK(read)(int fd, void *p, size_t count) { return scalar(fd, p, count, 0, true); }
/// Positional read independent of the shared offset.
ssize_t HOOK(pread)(int fd, void *p, size_t count, off_t off) { return scalar(fd, p, count, off, false); }

static ssize_t vectors(int op, int fd, const struct iovec *v, int n, off_t off, int flags) {
    Description *f = acquire(fd);
    if (!f) return native_vectors(op, fd, v, n, off, flags);
    bool sequential = streaming(op, off);
    ssize_t got;
    if (flags) { errno = EOPNOTSUPP; got = -1; }
    else got = transfer(f, v, n, off, sequential);
    release(f);
    return got;
}

/// Scatter a streaming read into the caller's buffers.
ssize_t HOOK(readv)(int fd, const struct iovec *v, int n) { return vectors(V_READ, fd, v, n, 0, 0); }
/// Scatter a positional read into the caller's buffers.
ssize_t HOOK(preadv)(int fd, const struct iovec *v, int n, off_t off) {
    return vectors(V_PREAD, fd, v, n, off, 0);
}

/// Change the offset on the shared description, allowing seeks past EOF.
off_t HOOK(lseek)(int fd, off_t off, int whence) {
    Description *f = acquire(fd);
    if (!f) return native_lseek(fd, off, whence);
    if (state.child) { release(f); errno = EIO; return -1; }
    pthread_mutex_lock(&f->position);
    off_t base = whence == SEEK_SET ? 0 : whence == SEEK_CUR ? f->offset : f->size;
    off_t pos;
    if ((whence != SEEK_SET && whence != SEEK_CUR && whence != SEEK_END) ||
        __builtin_add_overflow(base, off, &pos) || pos < 0) {
        pos = -1;
        errno = EINVAL;
    } else f->offset = pos;
    pthread_mutex_unlock(&f->position);
    release(f);
    return pos;
}

/// Reject remote mappings explicitly so the caller can change placement.
void *HOOK(mmap)(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    Description *f = (flags & MAP_ANONYMOUS) ? NULL : acquire(fd);
    if (!f) return native_mmap(addr, len, prot, flags, fd, off);
    message("mmap unavailable, place this file local: ", f->name);
    release(f);
    errno = ENODEV;
    return MAP_FAILED;
}

/// Adapt stdio because libc's internal reads bypass interposition.
FILE *HOOK(fopen)(const char *path, const char *mode) {
    int flags = *mode == 'r' && !strchr(mode, '+') ? O_RDONLY : O_RDWR;
    if (*mode == 'w' || *mode == 'a') flags |= O_CREAT;
    if (strchr(mode, 'e')) flags |= O_CLOEXEC;
    int fd = probe(AT_FDCWD, path, flags);
    if (fd == PASS) return native_fopen(path, mode);
    if (fd < 0) return NULL;
    FILE *stream = stream_for(fd);
    if (!stream) HOOK(close)(fd);
    return stream;
}

#ifdef __APPLE__
#include "macos-abi.h"
#else
#include "linux-abi.h"
#endif
