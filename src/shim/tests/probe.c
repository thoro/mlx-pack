// Small enough for the native smoke run. Keep every failure self-contained.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>
#include "raw.h"

#define PATH "tree/lib/model/weights"
#define EXPECT(file, call, code, test) do { \
    errno = 0; \
    int ok = (test), actual_errno = errno; \
    fprintf(stderr, "%s call=%s errno=%d file=%s%s\n", ok ? "ok" : "FAIL", \
            call, ok ? (code) : actual_errno, file, ok ? "" : " expected " #test); \
    if (!ok) exit(1); \
} while (0)
#define CHECK(file, call, test) EXPECT(file, call, 0, test)
#define TEST(call, test) CHECK(PATH, call, test)

static void refused(const char *path, int err) {
    EXPECT(path, "open", err, open(path, O_RDONLY) == -1 && errno == err);
    EXPECT(path, "fopen", err, !fopen(path, "r") && errno == err);
}

// Diagnose filesystem support even if sync cannot create its first marker.
// Leave the file outside the tree for the later unindexed-open check.
static void marker(void) {
    const char *path = "unindexed";
    int fd;
    CHECK(path, "open(create)", (fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0)) >= 0);
    CHECK(path, "ftruncate", !ftruncate(fd, 4096));
#ifdef __APPLE__
    CHECK(path, "fchflags(UF_NODUMP)", !fchflags(fd, UF_NODUMP));
#else
    CHECK(path, "fchmod", !fchmod(fd, S_ISVTX));
#endif
    CHECK(path, "close", !close(fd));
    EXPECT(path, "faccessat", EACCES, faccessat(AT_FDCWD, path, R_OK, 0) == -1 && errno == EACCES);
    refused(path, EACCES);
}

static void *load(void *context) {
    const char *path = context;
    int fd = open(path, O_RDONLY);
    unsigned char *buf = malloc(3 << 20);
    if (fd < 0 || !buf || pread(fd, buf, 3 << 20, 0) != (3 << 20) || close(fd)) {
        fprintf(stderr, "FAIL call=pread errno=%d file=%s\n", errno, path);
        exit(1);
    }
    free(buf);
    return NULL;
}

static void rate(void) {
    pthread_t threads[4];
    for (int i = 0; i < 4; ++i)
        TEST("pthread_create", !pthread_create(&threads[i], NULL, load, PATH));
    for (int i = 0; i < 4; ++i)
        TEST("pread(3MiB)", !pthread_join(threads[i], NULL));
}

/// Check the native marker, descriptor identity, data calls and failure modes.
int main(int argc, char **argv) {
    alarm(45);
    if (argc != 2) return 2;
    const char *op = argv[1];
    if (!strcmp(op, "marker")) { marker(); return 0; }
    if (!strcmp(op, "rate")) { rate(); return 0; }
    if (!strcmp(op, "disabled")) { refused(PATH, EIO); return 0; }
    if (!strcmp(op, "unindexed")) { refused("unindexed", EIO); return 0; }
    struct stat expected, path, st;
    CHECK("source/weights", "stat", !stat("source/weights", &expected));
    TEST("stat", !stat(PATH, &path) && S_ISREG(path.st_mode) && path.st_size == expected.st_size);
    if (!strcmp(op, "plain")) {
#ifdef __APPLE__
        TEST("stat(mode,UF_NODUMP)", path.st_mode == S_IFREG && (path.st_flags & UF_NODUMP));
#else
        TEST("stat(mode)", path.st_mode == (S_IFREG | S_ISVTX));
#endif
        refused(PATH, EACCES);
        return 0;
    }

    int fd, dir, src;
    unsigned char actual[8209], bytes[sizeof actual];
    CHECK("tree/lib/model", "open", (dir = open("tree/lib/model", O_RDONLY | O_DIRECTORY)) >= 0);
    TEST("openat", (fd = openat(dir, "weights", O_RDONLY | O_CLOEXEC)) >= 0);
    TEST("fstat", !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size == path.st_size &&
         st.st_dev == path.st_dev && st.st_ino == path.st_ino);
    TEST("fstatat", !fstatat(dir, "weights", &st, 0) && st.st_size == path.st_size);
    EXPECT(PATH, "raw read", EBADF, raw_read(fd, actual, 1) == -1 && errno == EBADF);
    TEST("F_GETFD", fcntl(fd, F_GETFD) == FD_CLOEXEC);
    TEST("F_GETFL", fcntl(fd, F_GETFL) == O_RDONLY);
    CHECK("source/weights", "read", (src = open("source/weights", O_RDONLY)) >= 0 &&
          read(src, bytes, sizeof bytes) == sizeof bytes && !close(src));
    TEST("pread", pread(fd, actual, 4099, 3) == 4099 && !memcmp(actual, bytes + 3, 4099));
    if (!strcmp(op, "smoke")) {
        TEST("close", !close(fd) && !close(dir));
        return 0;
    }
#ifdef __APPLE__
    char name[PATH_MAX];
    struct radvisory advice = {0, 4096};
    TEST("F_GETPATH", !fcntl(fd, F_GETPATH, name) && !stat(name, &st) && st.st_ino == path.st_ino);
    TEST("F_RDADVISE", !fcntl(fd, F_RDADVISE, &advice));
    TEST("F_RDAHEAD", !fcntl(fd, F_RDAHEAD, 0));
    TEST("F_NOCACHE", !fcntl(fd, F_NOCACHE, 1));
#endif
    refused("unrelated", EACCES);
    TEST("read", read(fd, actual, 7) == 7 && !memcmp(actual, bytes, 7));
    int copy, other;
    TEST("dup", (copy = dup(fd)) >= 0);
    TEST("F_SETFD", !fcntl(copy, F_SETFD, FD_CLOEXEC) && fcntl(copy, F_GETFD) == FD_CLOEXEC);
    TEST("F_DUPFD", (other = fcntl(copy, F_DUPFD, 32)) >= 32);
    TEST("dup2", dup2(fd, copy) == copy && !close(other));
    TEST("F_DUPFD_CLOEXEC", (other = fcntl(copy, F_DUPFD_CLOEXEC, 32)) >= 32);
    TEST("fstat(dup)", !fstat(other, &st) && st.st_ino == path.st_ino);
    struct iovec vec[] = {{actual, 17}, {actual + 17, 4080}};
    TEST("readv", readv(copy, vec, 2) == 4097 && !memcmp(actual, bytes + 7, 4097));
    TEST("preadv", preadv(other, vec, 2, 4101) == 4097 && !memcmp(actual, bytes + 4101, 4097));
    TEST("lseek", lseek(fd, 0, SEEK_CUR) == 4104 && lseek(copy, -3, SEEK_END) == path.st_size - 3);
    TEST("read(EOF)", read(other, actual, 5) == 3 && !read(fd, actual, 1));
    TEST("close(dup)", !close(other) && !close(copy));
    EXPECT(PATH, "mmap", ENODEV, mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == ENODEV);
    FILE *stream;
    TEST("fopen", (stream = fopen(PATH, "rb")) != NULL);
    TEST("fread", fread(actual, 1, sizeof actual, stream) == sizeof actual && !memcmp(actual, bytes, sizeof bytes));
    TEST("fseek", !fseek(stream, 7, SEEK_SET) && fread(actual, 1, 19, stream) == 19 && !memcmp(actual, bytes + 7, 19));
    TEST("fclose", !fclose(stream));
    EXPECT(PATH, "open(write)", EROFS, open(PATH, O_WRONLY | O_TRUNC) == -1 && errno == EROFS);
    pid_t pid = fork();
    if (!pid) {
        alarm(5);
        EXPECT(PATH, "pread(child)", EIO, pread(fd, actual, 1, 0) == -1 && errno == EIO);
        refused(PATH, EIO);
        _exit(0);
    }
    int status;
    TEST("fork/waitpid", pid > 0 && waitpid(pid, &status, 0) == pid && status == 0);
    TEST("pread(parent)", pread(fd, actual, 8, 0) == 8 && !memcmp(bytes, actual, 8));
    TEST("close", !close(fd) && !close(dir));
    return 0;
}
