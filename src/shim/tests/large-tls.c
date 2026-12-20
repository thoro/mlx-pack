// glibc reserves static TLS inside every new thread's stack. Touch the
// whole block and use it for the served read so it survives optimization.
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static __thread unsigned char data[3 * 1024 * 1024];

/// Compare a served read and file metadata with the original on disk.
int main(void) {
    const char *path = "tree/lib/model/weights";
    memset(data, 0x55, sizeof data);
    int src = open("source/weights", O_RDONLY);
    int fd = open(path, O_RDONLY);
    if (src < 0 || fd < 0) {
        perror("large TLS open");
        return 1;
    }
    unsigned char expected[4096];
    struct stat original, served;
    if (pread(src, expected, sizeof expected, 37) != sizeof expected ||
        pread(fd, data, sizeof expected, 37) != sizeof expected ||
        memcmp(expected, data, sizeof expected) != 0 ||
        stat(path, &served) || fstat(src, &original) ||
        served.st_size != original.st_size || !S_ISREG(served.st_mode) ||
        close(fd) || close(src)) {
        fprintf(stderr, "large TLS preload check failed\n");
        return 1;
    }
    return 0;
}
