/* A test module that calls ocx_host_v1 `cache` once, with the request a
 * page would send, and writes the host's reply as its page. Built
 * freestanding, as scripts/stone-wasm-bytes.c, by scripts/linux-wasm-test.cr;
 * checked by scripts/linux-wasm-bytes-driver.c. */
typedef unsigned int u32;
typedef struct { const void *buf; u32 len; } ciovec;

__attribute__((import_module("wasi_snapshot_preview1"), import_name("fd_write")))
int fd_write(int fd, const ciovec *iovs, u32 count, u32 *written);
__attribute__((import_module("ocx_host_v1"), import_name("cache")))
int cache(const char *request, u32 size);
__attribute__((import_module("ocx_host_v1"), import_name("reply")))
int reply(char *buffer, u32 size);
/* console_host `sync`: reaches the host under its own name too (one native
 * function serves every call, by its attachment). */
__attribute__((import_module("console_host"), import_name("sync")))
int sync_repo(const char *request, u32 size);
/* stone-media copies its cache reply this way: both replies share one buffer. */
__attribute__((import_module("console_host"), import_name("reply")))
int console_reply(char *buffer, u32 size);

static const char head[] = "Content-Type: application/json\r\n\r\n";
static const char request[] =
    "{\"operation\":\"read\",\"sha3\":\"3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532\","
    "\"offset\":0,\"length\":3}";
static char answer[4096], again[4096];
static const char gap[] = "\n";

void _start(void) {
    int n = cache(request, sizeof request - 1);
    int got = n > 0 ? reply(answer, n < (int)sizeof answer ? (u32)n : sizeof answer) : 0;
    int got2 = n > 0 ? console_reply(again, n < (int)sizeof again ? (u32)n : sizeof again) : 0;
    ciovec out[4] = { { head, sizeof head - 1 }, { answer, got > 0 ? (u32)got : 0 },
                      { gap, 1 }, { again, got2 > 0 ? (u32)got2 : 0 } };
    sync_repo("{}", 2);
    u32 written;
    fd_write(1, out, 4, &written);
}
