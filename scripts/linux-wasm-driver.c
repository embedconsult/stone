/* Runs Stone's test module through StoneWasm (the same C the app builds)
 * and prints its exit code, stdout and stderr. Built and checked by
 * scripts/linux-wasm-test.cr. */
#include "StoneWasm.h"
#include <stdio.h>
#include <stdlib.h>

int main(void) {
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
        free(out);
        free(err);
        if (code != 0) return 1;
    }
    return 0;
}
