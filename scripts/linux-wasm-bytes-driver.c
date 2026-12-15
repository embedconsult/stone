/* Runs scripts/stone-wasm-bytes.c's module (argv[1]) through StoneWasm and
 * checks that a binary page comes back whole: stone_wasm_run_hosted_len
 * gives every byte the module wrote, zero bytes and non-UTF-8 bytes
 * included (stone run 92e392368a: the Lab's compiler.wasm, "\0asm" first,
 * reached the page empty). Built and run by scripts/linux-wasm-test.cr. */
#include "StoneWasm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
static char seen_names[256], seen_request[512];

/* Stands in for PluginHost: records the call and answers as HostCache.read
 * would for "abc" (base64 YWJj). */
static char *answer(void *context, const char *name, const char *request) {
    strncat(seen_names, name, sizeof seen_names - strlen(seen_names) - 2);
    strcat(seen_names, ";");
    if (strcmp(name, "ocx_host_v1.cache") == 0)
        snprintf(seen_request, sizeof seen_request, "%s", request);
    const char *text = "{\"data\":\"YWJj\",\"length\":3}";
    char *copy = malloc(strlen(text) + 1);
    if (copy) strcpy(copy, text);
    return copy;
}
static void check(const char *label, int ok) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", label);
    if (!ok) failures++;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 2; }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *module = malloc((size_t)size);
    if (!module || fread(module, 1, (size_t)size, f) != (size_t)size) return 2;
    fclose(f);

    const char *env[] = { "REQUEST_METHOD=GET", "PATH_INFO=/compiler.wasm" };
    const char head[] = "Status: 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n";
    unsigned char page[512];
    for (int i = 0; i < 512; i++) page[i] = (unsigned char)(i & 0xFF);

    char *out = NULL, *err = NULL;
    unsigned int len = 12345;
    int code = stone_wasm_run_hosted_len(module, (unsigned int)size, env, 2, "", 0, NULL, NULL, &out, &len, &err);
    check("binary page: exit 0", code == 0);
    if (code != 0) printf("   stderr: %s\n", err ? err : "(null)");
    check("binary page: every byte counted", len == sizeof head - 1 + sizeof page);
    check("binary page: the head", out && len >= sizeof head - 1 && memcmp(out, head, sizeof head - 1) == 0);
    check("binary page: the bytes, zeros and all", out && len == sizeof head - 1 + sizeof page
          && memcmp(out + sizeof head - 1, page, sizeof page) == 0);
    check("binary page: still ends with a NUL", out && out[len] == 0);
    printf("      (%u bytes)\n", len);
    free(out);
    free(err);

    /* The text entry point is unchanged: the same run, cut at the first zero. */
    out = err = NULL;
    code = stone_wasm_run_hosted(module, (unsigned int)size, env, 2, "", 0, NULL, NULL, &out, &err);
    check("text entry point: exit 0", code == 0);
    check("text entry point: as text, ends at the first zero byte", out && strlen(out) == sizeof head - 1);
    free(out);
    free(err);

    /* ocx_host_v1 `cache` (argv[2], scripts/stone-wasm-cache.c): the module
     * links against Stone's imports, its call reaches the host as
     * "ocx_host_v1.cache" with the request whole, and the reply comes back. */
    if (argc > 2) {
        f = fopen(argv[2], "rb");
        if (!f) { perror(argv[2]); return 2; }
        fseek(f, 0, SEEK_END);
        long csize = ftell(f);
        fseek(f, 0, SEEK_SET);
        unsigned char *cmodule = malloc((size_t)csize);
        if (!cmodule || fread(cmodule, 1, (size_t)csize, f) != (size_t)csize) return 2;
        fclose(f);
        out = err = NULL;
        code = stone_wasm_run_hosted(cmodule, (unsigned int)csize, env, 2, "", 0, answer, NULL, &out, &err);
        check("cache: exit 0", code == 0);
        if (code != 0) printf("   stderr: %s\n", err ? err : "(null)");
        check("cache: reaches the host as ocx_host_v1.cache, then console_host sync as sync",
              strcmp(seen_names, "ocx_host_v1.cache;sync;") == 0);
        check("cache: the request whole", strstr(seen_request, "\"operation\":\"read\"") != NULL
              && strstr(seen_request, "\"length\":3}") != NULL);
        check("cache: the reply reaches the page", out && strstr(out, "{\"data\":\"YWJj\",\"length\":3}") != NULL);
        const char *first = out ? strstr(out, "{\"data\"") : NULL;
        check("cache: console_host.reply reads the same v1 reply", first && strstr(first + 1, "\n{\"data\":\"YWJj\",\"length\":3}") != NULL);
        free(out);
        free(err);
        free(cmodule);
    }
    printf(failures ? "\n%d FAILURE(S)\n" : "\nALL PASS\n", failures);
    return failures ? 1 : 0;
}
