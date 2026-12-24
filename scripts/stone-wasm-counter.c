/* A byte on stdin asks this instance to trap after changing its memory. */
typedef unsigned int u32;
typedef struct { char *buf; u32 len; } iovec;

__attribute__((import_module("wasi_snapshot_preview1"), import_name("fd_read")))
int fd_read(int fd, iovec *iov, u32 count, u32 *read);
__attribute__((import_module("wasi_snapshot_preview1"), import_name("fd_write")))
int fd_write(int fd, iovec *iov, u32 count, u32 *written);

static volatile int counter;

void _start(void) {
    ++counter;
    char byte;
    iovec io = { &byte, 1 };
    u32 n;
    if (fd_read(0, &io, 1, &n) || n) __builtin_trap();
    byte = '0' + counter;
    fd_write(1, &io, 1, &n);
}
