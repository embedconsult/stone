/* Runs Stone's test module through StoneWasm (the same C the app builds)
 * and prints its exit code, stdout and stderr. Built and checked by
 * scripts/linux-wasm-test.cr. */
#include "StoneWasm.h"
#include <stdio.h>
#include <stdlib.h>

#include <string.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    char *baseline = NULL;
    unsigned int size;
    const unsigned char *module = stone_wasm_hello_module(&size);
    const char *env[] = { "REQUEST_METHOD=GET", "PATH_INFO=/" };
    for (int round = 0; round < 3; round++) {   /* one instance per request */
        char *out, *err;
        struct stone_wasm_times times;
        int code = stone_wasm_run_hosted_len_timed(module, size, env, 2, "", 0, NULL, NULL,
                                                   &out, NULL, &err, &times);
        if (!(times.lock_ms >= 0 && times.load_ms > 0 && times.instantiate_ms >= 0 && times.main_ms >= 0)) {
            fprintf(stderr, "Invalid timings (ms): lock %g, load %g, instantiate %g, main %g\n",
                    times.lock_ms, times.load_ms, times.instantiate_ms, times.main_ms);
            return 1;
        }
        printf("exit %d\n--- stdout\n%s\n--- stderr\n%s\n", code, out, err);
        if (!round) baseline = out; else free(out);
        free(err);
        if (code != 0) return 1;
    }
    const char *keys[] = { "a", "a", "b", NULL, "b", "b" };
    for (int i = 0; i < 6; ++i) {
        if (i == 5) stone_wasm_drop_loaded();
        char *out, *err;
        struct stone_wasm_times times;
        int code = stone_wasm_run_hosted_len_keyed(module, size, env, 2, "", 0, NULL, NULL,
                                                   &out, NULL, &err, &times, keys[i]);
        if (code || strcmp(out, baseline) || *err ||
            !(i == 1 ? times.load_ms == 0 : times.load_ms > 0)) {
            fprintf(stderr, "hello run %d: load %g ms, exit %d, %s\n", i, times.load_ms, code, err);
            return 1;
        }
        free(out);
        free(err);
    }
    free(baseline);
    puts("PASS: hello reuse, replacement, unkeyed run and explicit drop");

    FILE *file = fopen(argv[1], "rb");
    if (!file) return 2;
    unsigned char counter[8192];
    size = fread(counter, 1, sizeof counter, file);
    if (!feof(file) || ferror(file)) return 2;
    fclose(file);
    for (int i = 0; i < 5; ++i) {
        int trap = i == 3;
        char *out, *err;
        struct stone_wasm_times times;
        int code = stone_wasm_run_hosted_len_keyed(counter, size, NULL, 0, "!", trap, NULL, NULL,
                                                   &out, NULL, &err, &times, "counter");
        if (!(i ? times.load_ms == 0 : times.load_ms > 0) ||
            (trap ? code != -1 || !strstr(err, "unreachable") || *out
                  : code || strcmp(out, "1") || *err)) {
            fprintf(stderr, "counter run %d: exit %d, output '%s', %s\n", i, code, out, err);
            return 1;
        }
        free(out);
        free(err);
    }
    /* The same key with a different size must load again, not reuse. */
    {
        char *out, *err;
        struct stone_wasm_times times;
        int code = stone_wasm_run_hosted_len_keyed(counter, size - 1, NULL, 0, "", 0, NULL, NULL,
                                                   &out, NULL, &err, &times, "counter");
        if (code != -1 || times.load_ms <= 0) {
            fprintf(stderr, "truncated counter under the kept key: exit %d, load %g ms\n", code, times.load_ms);
            return 1;
        }
        free(out);
        free(err);
    }
    stone_wasm_drop_loaded();
    puts("PASS: fresh counter on every instance, including after a trap");
    return 0;
}
