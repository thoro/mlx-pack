#include <errno.h>

/// Simulate glibc running out of memory while registering the fork handlers.
int __register_atfork(void (*prepare)(void), void (*parent)(void), void (*child)(void), void *dso) {
    (void)prepare;
    (void)parent;
    (void)child;
    (void)dso;
    return ENOMEM;
}
