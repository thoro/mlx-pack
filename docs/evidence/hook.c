#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdarg.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/uio.h>
#include <sys/types.h>
#define LOG(name) do { char b[96]; int n = snprintf(b, sizeof b, "[hook] %s\n", name); write(2, b, n); } while (0)
#define HOOK(ret, name, params, args) \
  ret name params { static ret (*real) params; if (!real) real = dlsym(RTLD_NEXT, #name); LOG(#name); return real args; }
HOOK(ssize_t, pread, (int fd, void *b, size_t n, off_t o), (fd, b, n, o))
HOOK(ssize_t, pread64, (int fd, void *b, size_t n, off_t o), (fd, b, n, o))
HOOK(ssize_t, preadv, (int fd, const struct iovec *v, int c, off_t o), (fd, v, c, o))
HOOK(ssize_t, preadv64, (int fd, const struct iovec *v, int c, off_t o), (fd, v, c, o))
HOOK(ssize_t, read, (int fd, void *b, size_t n), (fd, b, n))
int openat(int d, const char *p, int f, ...) { static int (*real)(int, const char *, int, ...); if (!real) real = dlsym(RTLD_NEXT, "openat"); va_list a; va_start(a, f); int m = va_arg(a, int); va_end(a); LOG("openat"); return real(d, p, f, m); }
int openat64(int d, const char *p, int f, ...) { static int (*real)(int, const char *, int, ...); if (!real) real = dlsym(RTLD_NEXT, "openat64"); va_list a; va_start(a, f); int m = va_arg(a, int); va_end(a); LOG("openat64"); return real(d, p, f, m); }
int open(const char *p, int f, ...) { static int (*real)(const char *, int, ...); if (!real) real = dlsym(RTLD_NEXT, "open"); va_list a; va_start(a, f); int m = va_arg(a, int); va_end(a); LOG("open"); return real(p, f, m); }
int open64(const char *p, int f, ...) { static int (*real)(const char *, int, ...); if (!real) real = dlsym(RTLD_NEXT, "open64"); va_list a; va_start(a, f); int m = va_arg(a, int); va_end(a); LOG("open64"); return real(p, f, m); }
