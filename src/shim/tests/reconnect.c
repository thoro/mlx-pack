#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "raw.h"

#define CHECK(c) do { if (!(c)) { \
    fprintf(stderr, "FAIL call=%s errno=%d file=tree/lib/model/weights (%s:%d)\n", #c, errno, __FILE__, __LINE__); abort(); \
} } while (0)
enum { THREADS = 8, CHUNK = 256 * 1024 };
static int model;
static unsigned char *expected;
static size_t length;
static atomic_bool streaming;
static pthread_t stream_thread;

static void verify(int fd, int index) {
    unsigned char buf[CHUNK];
    off_t offset = index * CHUNK;
    CHECK(pread(fd, buf, sizeof buf, offset) == sizeof buf);
    CHECK(!memcmp(buf, expected + offset, sizeof buf));
}

static void *read_chunk(void *index) {
    verify(model, *(int *)index);
    return index;
}

static void denied(void) {
    unsigned char buf[4096];
    memset(buf, 0x7b, sizeof buf);
    CHECK(pread(model, buf, sizeof buf, 0) == -1 && errno == EIO);
    for (size_t i = 0; i < sizeof buf; ++i) CHECK(buf[i] == 0x7b);
}

static void *sequential(void *index) {
    unsigned char buf[64];
    CHECK(read(model, buf, sizeof buf) == -1 && errno == EIO);
    return index;
}

static long now_us(void) {
    struct timespec t;
#ifdef __APPLE__
    CHECK(!clock_gettime(CLOCK_UPTIME_RAW, &t));
#else
    CHECK(!clock_gettime(CLOCK_MONOTONIC, &t));
#endif
    return t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

static long now_ms(void) {
    return now_us() / 1000;
}

// Cover the entire file including its unaligned tail, on the same descriptor.
static void *stream(void *timed) {
    unsigned char buf[CHUNK];
    FILE *samples = timed ? fopen("samples", "w") : NULL;
    CHECK(!timed || samples);
    size_t off = 0, calls = 0;
    do {
        size_t n = length - off < CHUNK ? length - off : CHUNK;
        long start = now_us();
        CHECK(pread(model, buf, sizeof buf, off) == (ssize_t)n);
        long end = now_us();
        CHECK(!memcmp(buf, expected + off, n));
        off = off + n == length ? 0 : off + n;
        calls++;
        if (samples) fprintf(samples, "%ld %ld\n", start, end);
        else usleep(4000);
    } while (atomic_load(&streaming) || off);
    if (samples) CHECK(!fclose(samples));
    fprintf(stderr, "%zu stream reads verified\n", calls);
    return NULL;
}

/// Keep the same open descriptions across restarts controlled by test.sh.
int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "now")) {
        printf("%ld\n", now_ms());
        return 0;
    }
    alarm(360);
    setbuf(stdout, NULL);
    int src = open("source/weights", O_RDONLY);
    struct stat st;
    CHECK(src >= 0 && !fstat(src, &st) && st.st_size >= THREADS * CHUNK);
    length = st.st_size;
    expected = malloc(length);
    CHECK(expected && read(src, expected, length) == st.st_size && !close(src));
    model = open("tree/lib/model/weights", O_RDONLY);
    int other = open("tree/lib/new/weights", O_RDONLY);
    CHECK(model >= 0 && other >= 0);
    if (argc == 1) {
        verify(model, 0);
        verify(other, 1);
    } else {
        CHECK(!strcmp(argv[1], "offline"));
        // Even while disconnected these must be metadata descriptors.
        unsigned char byte;
        CHECK(raw_read(model, &byte, 1) == -1 && errno == EBADF);
        int copy = open("tree/lib/model/weights", O_RDONLY);
        CHECK(copy >= 0 && !close(copy));
    }
    pthread_t threads[THREADS];
    int ids[THREADS];
    for (int i = 0; i < THREADS; i++) ids[i] = i;
    for (;;) {
        puts("ok");
        int cmd = getchar();
        switch (cmd) {
        case 'S':
        case 'M':
            CHECK(!atomic_exchange(&streaming, true));
            CHECK(!pthread_create(&stream_thread, NULL, stream, cmd == 'M' ? expected : NULL));
            break;
        case 'E':
            CHECK(atomic_exchange(&streaming, false));
            CHECK(!pthread_join(stream_thread, NULL));
            break;
        case 'i':
            CHECK(!pthread_create(&threads[0], NULL, read_chunk, &ids[0]));
            break;
        case 'j':
            for (int i = 1; i < THREADS; i++)
                CHECK(!pthread_create(&threads[i], NULL, read_chunk, &ids[i]));
            puts("started");
            for (int i = 0; i < THREADS; i++) {
                void *result;
                CHECK(!pthread_join(threads[i], &result) && result == &ids[i]);
            }
            break;
        case 'f': {
            pid_t pid = fork();
            CHECK(pid >= 0);
            if (!pid) {
                alarm(1);
                denied();
                CHECK(open("tree/lib/model/weights", O_RDONLY) == -1 && errno == EIO);
                _exit(0);
            }
            int status;
            CHECK(waitpid(pid, &status, 0) == pid && status == 0);
            break;
        }
        case 't': {
            long start = now_ms();
            for (int i = 0; i < THREADS; i++)
                CHECK(!pthread_create(&threads[i], NULL, sequential, &ids[i]));
            denied();
            for (int i = 0; i < THREADS; i++) CHECK(!pthread_join(threads[i], NULL));
            long elapsed = now_ms() - start;
            CHECK(elapsed >= 1950 && elapsed < 3500);
            CHECK(lseek(model, 0, SEEK_CUR) == 0);
            break;
        }
        case 'g':
            for (int i = 0; i < 10; i++) denied();
            verify(other, 3);
            break;
        case 'r':
            verify(model, 0);
            verify(other, 2);
            break;
        case 'q':
            CHECK(!atomic_load(&streaming) && !close(model) && !close(other));
            free(expected);
            return 0;
        default: abort();
        }
    }
}
