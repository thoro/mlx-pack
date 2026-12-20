// A deliberate bypass for the tests. Never call the reader's read wrapper here.
#ifdef __APPLE__
extern ssize_t __read_nocancel(int, void *, size_t);
#define raw_read __read_nocancel
#else
#include <sys/syscall.h>
#define raw_read(fd, dst, size) syscall(SYS_read, fd, dst, size)
#endif
