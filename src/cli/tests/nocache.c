// Darwin fault injection for the CLI's source descriptors. A successful
// normal run plus a refused F_NOCACHE(1) proves the hint is checked.
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>

static int reject_cache_hint(int fd, int cmd, ...) {
    if (cmd == F_GETFL || cmd == F_GETFD) return fcntl(fd, cmd);
    va_list ap;
    va_start(ap, cmd);
    if (cmd == F_GETPATH) {
        char *path = va_arg(ap, char *);
        va_end(ap);
        return fcntl(fd, cmd, path);
    }
    int arg = va_arg(ap, int);
    va_end(ap);
    if (cmd == F_NOCACHE && arg == 1) {
        errno = EIO;
        return -1;
    }
    return fcntl(fd, cmd, arg);
}

__attribute__((used, section("__DATA,__interpose,interposing")))
static const struct { const void *replacement, *original; } hook = {
    reject_cache_hint, fcntl
};
