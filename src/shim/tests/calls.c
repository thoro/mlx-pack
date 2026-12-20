#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MODEL "tree/lib/model/"
#define WEIGHTS MODEL "weights"
#define ODD MODEL "nested/deep/odd"
#define SIZE 5271911
#define THREADS 8
#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "%s:%d: %s (%s)\n", __FILE__, __LINE__, #condition, strerror(errno)); abort(); \
} } while (0)

static unsigned char *source(const char *path, size_t size) {
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    unsigned char *data = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    CHECK(data != MAP_FAILED);
    CHECK(close(fd) == 0);
    return data;
}

static void refused(const char *path) {
    struct stat st;
    int fd = open(path, O_PATH);
    CHECK(fd >= 0 && !fstat(fd, &st) && st.st_mode == (S_IFREG | S_ISVTX));
    CHECK(!close(fd));
    for (int i = 0; i < 3; i++) {
        CHECK(open(path, O_RDONLY) == -1 && errno == EIO);
        CHECK(openat64(AT_FDCWD, path, O_RDONLY) == -1 && errno == EIO);
        CHECK(!fopen(path, "rb") && errno == EIO);
    }
}

static void check_passthrough(void) {
    unsigned char *local = source(MODEL "local", 12951);
    unsigned char *orig = source("source/local", 12951);
    CHECK(!memcmp(local, orig, 12951) && !munmap(local, 12951) && !munmap(orig, 12951));
    int fd = open("unrelated", O_RDONLY);
    if (geteuid() == 0) {
        // Prove the kernel would let this process read a mode-0000 file.
        char b[4];
        CHECK(fd >= 0 && read(fd, b, 4) == 4 && !memcmp(b, "pass", 4) && !close(fd));
    } else CHECK(fd == -1 && errno == EACCES);
}

typedef struct {
    const unsigned char *expected;
    int fd;
    pthread_barrier_t *barrier;
} Job;

static void *stress(void *arg) {
    Job *job = arg;
    pthread_barrier_wait(job->barrier);
    int fd = job->fd < 0 ? open(WEIGHTS, O_RDONLY) : job->fd;
    CHECK(fd >= 0);
    unsigned char buf[5003];
    struct iovec v[] = {{buf, 19}, {NULL, 0}, {buf + 19, 4984}};
    for (int i = 0; i < 128; i++) {
        off_t at = i * 139 + 3;
        CHECK(preadv(fd, v, 3, at) == sizeof buf);
        CHECK(!memcmp(buf, job->expected + at, sizeof buf));
    }
    if (job->fd < 0) CHECK(!close(fd));
    return NULL;
}

static void concurrent(const unsigned char *expected) {
    pthread_t threads[THREADS];
    pthread_barrier_t barrier;
    CHECK(!pthread_barrier_init(&barrier, NULL, THREADS));
    // Race initialization, then share a single descriptor and mix in others.
    for (int round = 0; round < 2; round++) {
        int fd = round ? open(WEIGHTS, O_RDONLY) : -1;
        Job jobs[THREADS];
        for (int i = 0; i < THREADS; i++) {
            jobs[i] = (Job){expected, i % 2 ? fd : -1, &barrier};
            CHECK(!pthread_create(&threads[i], NULL, stress, jobs + i));
        }
        for (int i = 0; i < THREADS; i++) CHECK(!pthread_join(threads[i], NULL));
        if (round) CHECK(!close(fd));
    }
    CHECK(!pthread_barrier_destroy(&barrier));
}

static void stale(void) {
    int fd = open(WEIGHTS, O_RDONLY), s[2];
    CHECK(fd >= 0 && !syscall(SYS_close, fd));
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, s));
    CHECK(s[0] == fd);
    CHECK(write(s[1], "pipe", 4) == 4);
    char b[4];
    CHECK(read(fd, b, 4) == 4 && !memcmp(b, "pipe", 4));
    CHECK(!close(s[0]) && !close(s[1]));
}

// Check the actual symbol family, including aliases glibc's headers redirect.
static void fortified(int dir, const unsigned char *expected) {
    char b[37];
    for (int large = 0; large <= 1; large++) {
        int (*op)(const char *, int) = dlsym(RTLD_DEFAULT, large ? "__open64_2" : "__open_2");
        int (*at)(int, const char *, int) = dlsym(RTLD_DEFAULT, large ? "__openat64_2" : "__openat_2");
        ssize_t (*r)(int, void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "__read_chk");
        ssize_t (*pr)(int, void *, size_t, off_t, size_t) =
            dlsym(RTLD_DEFAULT, large ? "__pread64_chk" : "__pread_chk");
        CHECK(op && at && r && pr);
        int fd = op(WEIGHTS, O_RDONLY);
        CHECK(r(fd, b, 31, sizeof b) == 31 && !memcmp(b, expected, 31));
        CHECK(!close(fd));
        fd = at(dir, "weights", O_RDONLY);
        CHECK(pr(fd, b, 29, 3, sizeof b) == 29 && !memcmp(b, expected + 3, 29));
        CHECK(!close(fd));
    }
}

static void check_reads(int fd, const unsigned char *expected) {
    unsigned char *b = malloc(SIZE + 16);
    CHECK(b);
    struct stat st;
    CHECK(!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size == SIZE);
    CHECK(fcntl(fd, F_GETFL) == O_RDONLY && fcntl64(fd, F_GETFD) == FD_CLOEXEC);
    CHECK(syscall(SYS_read, fd, b, 4) == -1 && errno == EBADF);
    CHECK(!posix_fadvise(fd, 0, SIZE, POSIX_FADV_RANDOM));
    CHECK(!posix_fadvise64(fd, 0, 0, POSIX_FADV_WILLNEED));
    CHECK(!readahead(fd, 2, 1024));
    CHECK(mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == ENODEV);
    CHECK(mmap64(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == ENODEV);
    CHECK(pread(fd, b, SIZE + 16, 0) == SIZE && !memcmp(b, expected, SIZE));
    CHECK(pread64(fd, b, 14, SIZE + 1) == 0);
    CHECK(pread(fd, b, 8, -1) == -1 && errno == EINVAL);
    CHECK(lseek(fd, -1, SEEK_SET) == -1 && errno == EINVAL);
    CHECK(read(fd, b, 7) == 7 && !memcmp(b, expected, 7));
    int first = dup(fd);
    CHECK(first >= 0);
    int copy = dup(fd), other = open("/dev/null", O_RDONLY);
    CHECK(copy >= 0 && other >= 0 && dup2(fd, fd) == fd);
    CHECK(copy != first && close(first) == 0);
    CHECK(dup2(copy, other) == other && lseek64(other, 3, SEEK_CUR) == 10);
    CHECK(dup3(fd, copy, O_CLOEXEC) == copy && fcntl(copy, F_GETFD) == FD_CLOEXEC);
    int a = fcntl64(fd, F_DUPFD, 40), d = fcntl(other, F_DUPFD_CLOEXEC, 45);
    CHECK(a >= 40 && d >= 45 && fcntl(d, F_GETFD) == FD_CLOEXEC);
    int next = fcntl(fd, F_DUPFD, a);
    CHECK(next > a && !close(next));
    int list[] = {fd, copy, other, a, d};
    for (int i = 0; i < 5; i++)
        CHECK(read(list[i], b, 13) == 13 && !memcmp(b, expected + 10 + i * 13, 13));
    int ordinary = open("/dev/null", O_RDONLY);
    CHECK(dup2(ordinary, other) == other && read(other, b, 1) == 0);
    CHECK(!close(ordinary));
    CHECK(!close(other) && !close(a) && !close(d));
    struct iovec v[10];
    for (int i = 0; i < 10; i++) v[i] = (struct iovec){b + 257 * i, 257};
    CHECK(preadv64(copy, v, 10, 3919) == 2570 && !memcmp(b, expected + 3919, 2570));
    CHECK(preadv2(fd, v, 2, -1, 0) == 514 && !memcmp(b, expected + 75, 514));
    CHECK(preadv64v2(fd, v, 1, 10, 0) == 257 && !memcmp(b, expected + 10, 257));
    CHECK(preadv2(fd, v, 1, 0, RWF_NOWAIT) == -1 && errno == EOPNOTSUPP);
    CHECK(lseek(copy, -333, SEEK_END) == SIZE - 333);
    CHECK(readv(fd, v, 2) == 333 && !memcmp(b, expected + SIZE - 333, 333));
    CHECK(read(copy, b, 1) == 0 && !close(copy));
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        alarm(5);
        CHECK(pread(fd, b, 9, 2) == -1 && errno == EIO);
        CHECK(read(fd, b, 9) == -1 && errno == EIO);
        refused(WEIGHTS);
        check_passthrough();
        CHECK(!close(fd));
        _exit(0);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(pread(fd, b, 9, 2) == 9 && !memcmp(b, expected + 2, 9));
    free(b);
}

static void check_streams(const unsigned char *expected) {
    unsigned char *buf = malloc(SIZE);
    CHECK(buf);
    FILE *f = fopen(WEIGHTS, "rbe");
    CHECK(f && fileno(f) == -1);
    CHECK(fread(buf, 1, SIZE, f) == SIZE && !memcmp(buf, expected, SIZE));
    CHECK(fseek(f, -10, SEEK_END) == 0 && ftell(f) == SIZE - 10);
    CHECK(fread(buf, 1, 11, f) == 10 && !memcmp(buf, expected + SIZE - 10, 10) && feof(f));
    CHECK(!fclose(f));
    f = fopen64(WEIGHTS, "rb");
    CHECK(f && fread(buf, 1, 13, f) == 13 && !memcmp(buf, expected, 13));
    CHECK(!fclose(f));
    f = fopen(MODEL "local", "r");
    CHECK(f && fileno(f) >= 0 && !fclose(f));
    f = fopen("created", "wb");
    CHECK(f && fputs("ordinary", f) >= 0 && !fclose(f) && !unlink("created"));
    CHECK(!fopen(WEIGHTS, "wb") && errno == EROFS);
    free(buf);
}

static void normal(const unsigned char *expected) {
    concurrent(expected);
    int dir = open(MODEL, O_DIRECTORY | O_RDONLY);
    CHECK(dir >= 0 && !symlink(WEIGHTS, "link"));
    int fd = openat64(dir, "weights", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0);
    check_reads(fd, expected);
    fortified(dir, expected);
    check_streams(expected);
    int link = open("link", O_RDONLY);
    char b[12];
    CHECK(read(link, b, 12) == 12 && !memcmp(b, expected, 12) && !close(link));
    CHECK(open("link", O_RDONLY | O_NOFOLLOW) == -1 && errno == ELOOP);
    CHECK(!unlink("link"));
    CHECK(open(WEIGHTS, O_WRONLY | O_TRUNC) == -1 && errno == EROFS);
    CHECK(open64(WEIGHTS, O_RDWR) == -1 && errno == EROFS);
    CHECK(!fopen(WEIGHTS, "r+") && errno == EROFS);
    CHECK(open(WEIGHTS, O_DIRECTORY) == -1 && errno == ENOTDIR);
    int temp = openat(AT_FDCWD, "ordinary", O_RDWR | O_CREAT | O_EXCL, 0600);
    struct stat st;
    CHECK(temp >= 0 && !fstat(temp, &st) && (st.st_mode & 0777) == 0600 && !close(temp));
    int empty = openat(dir, "empty", O_RDONLY);
    CHECK(empty >= 0 && !read(empty, b, 1) && !close(empty));
    unsigned char *odd = source("source/nested/deep/odd", 17117);
    int odd_fd = open64(ODD, O_RDONLY);
    CHECK(read(odd_fd, b, 12) == 12 && !memcmp(b, odd, 12) && !close(odd_fd));
    CHECK(!munmap(odd, 17117));
    check_passthrough();
    stale();
    CHECK(!close(dir) && !close(fd));
}

/// Run one ABI scenario in a fresh process.
int main(int argc, char **argv) {
    alarm(75);
    if (argc > 1 && !strcmp(argv[1], "lazy")) {
        int fd = open("unrelated", O_RDONLY);
        CHECK(fd == -1 && errno == EACCES);
        CHECK(access(getenv("MLX_PACK_LOG"), F_OK) == -1 && errno == ENOENT);
        // Even when the first matching open is a symlink outside the tree.
        CHECK(!symlink(WEIGHTS, "alias"));
        fd = open("alias", O_RDONLY);
        CHECK(fd >= 0 && !close(fd) && !unlink("alias"));
        return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "disabled")) {
        check_passthrough();
        refused(WEIGHTS);
        check_passthrough();
        return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "unindexed")) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (!pid) {
            alarm(5);
            refused(WEIGHTS);
            _exit(0);
        }
        int status;
        CHECK(waitpid(pid, &status, 0) == pid && status == 0);
        refused("unindexed");
        int fd = open(WEIGHTS, O_RDONLY);
        CHECK(fd >= 0 && !close(fd));
        refused("unindexed");
        return 0;
    }
    unsigned char *expected = source("source/weights", SIZE);
    if (argc == 1) normal(expected);
    else {
        int fd = open(WEIGHTS, O_RDONLY);
        unsigned char buf[4096], old[4096];
        memcpy(old, expected, sizeof old);
        CHECK(fd >= 0 && read(fd, buf, sizeof buf) == sizeof buf && !memcmp(buf, old, sizeof buf));
        CHECK(!close(open("ready", O_CREAT | O_WRONLY, 0600)));
        while (access("resume", F_OK)) usleep(10000);
        CHECK(pread(fd, buf, sizeof buf, 0) == sizeof buf && !memcmp(buf, old, sizeof buf));
        CHECK(!close(fd));
    }
    CHECK(!munmap(expected, SIZE));
    return 0;
}
