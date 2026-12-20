// Pause the first source read until the driver releases it. Config reads
// are smaller than a transfer chunk. Other threads and sockets stay live.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <sys/uio.h>
#include <unistd.h>

ssize_t preadv64(int fd, const struct iovec *iov, int count, off64_t offset) {
    ssize_t (*real)(int, const struct iovec *, int, off64_t) = dlsym(RTLD_NEXT, "preadv64");
    if (offset == 0 && count && iov[0].iov_len == 1024 * 1024) {
        char c;
        if (write(1, "waiting\n", 8) != 8 || read(0, &c, 1) != 1) _exit(70);
    }
    return real(fd, iov, count, offset);
}
