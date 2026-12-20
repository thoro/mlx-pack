#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static int64_t now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return t.tv_sec * INT64_C(1000000000) + t.tv_nsec;
}

/// Time ordinary opens and reads, plus the same raw identity check used by acquire.
int main(int argc, char **argv) {
    if (argc != 2) return 1;
    const int n = 100000;
    const char *path = "source/weights";
    int remote = open("tree", O_DIRECTORY | O_RDONLY);
    if (remote < 0) return 1;
    int64_t begin = now();
    for (int i = 0; i < n; i++) {
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0 || close(fd)) abort();
    }
    int64_t opens = now() - begin;
    int fd = open(path, O_RDONLY);
    char b[4096];
    begin = now();
    for (int i = 0; i < n; i++) {
        if (i % 1024 == 0 && lseek(fd, 0, SEEK_SET)) abort();
        if (read(fd, b, sizeof b) != sizeof b) abort();
    }
    int64_t reads = now() - begin;
    struct stat expected, st;
    // Keep an O_PATH fd in both runs, regardless of preload.
    int probe = open("tree/lib/model/weights", O_PATH);
    if (fstat(probe, &expected)) abort();
    begin = now();
    for (int i = 0; i < n; i++) {
        if (syscall(SYS_fstat, probe, &st) || st.st_ino != expected.st_ino ||
            st.st_dev != expected.st_dev) abort();
    }
    int64_t checks = now() - begin;
    printf("%s open+close %ld read %ld fstat+compare %ld ns/call\n",
           argv[1], opens / n, reads / n, checks / n);
    return close(probe) || close(fd) || close(remote);
}
