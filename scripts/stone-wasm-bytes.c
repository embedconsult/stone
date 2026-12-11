/* A test module whose page is binary: a CGI head, then the bytes 0..255
 * twice (zero bytes, and bytes that aren't UTF-8), as the Lab's
 * compiler.wasm is ("\0asm" first). Stone must serve them unchanged.
 * Built freestanding, no libc, by scripts/linux-wasm-test.cr:
 *   clang --target=wasm32 -nostdlib -O2 -Wl,--export=_start -Wl,--allow-undefined
 * Checked by scripts/linux-wasm-bytes-driver.c. */
typedef unsigned int u32;
typedef struct { const void *buf; u32 len; } ciovec;

__attribute__((import_module("wasi_snapshot_preview1"), import_name("fd_write")))
int fd_write(int fd, const ciovec *iovs, u32 count, u32 *written);

static const char head[] = "Status: 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n";
static unsigned char page[512];

void _start(void) {
    for (u32 i = 0; i < sizeof page; i++) page[i] = (unsigned char)(i & 0xFF);
    ciovec out[2] = { { head, sizeof head - 1 }, { page, sizeof page } };
    u32 written;
    fd_write(1, out, 2, &written);
}
