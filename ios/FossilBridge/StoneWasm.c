/* StoneWasm.c: see StoneWasm.h. */
#include "StoneWasm.h"
#include "StoneWasmHello.h"
#include "wasm_export.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t stone_wasm_lock = PTHREAD_MUTEX_INITIALIZER;
static int stone_wasm_ready = 0;

/* The run in progress (runs are serialized by stone_wasm_lock): who answers
 * its imports, and the last reply, which `reply` copies. */
static stone_wasm_host_fn stone_wasm_host = NULL;
static void *stone_wasm_context = NULL;
static char *stone_wasm_reply = NULL;
static uint32_t stone_wasm_reply_size = 0;

static int32_t stone_wasm_call(const char *name, const uint8_t *request, uint32_t size) {
    /* Each call clears the previous reply first (docs/wasm-host.md). */
    free(stone_wasm_reply);
    stone_wasm_reply = NULL;
    stone_wasm_reply_size = 0;
    if (!stone_wasm_host) return -1;
    char *text = malloc((size_t)size + 1);
    if (!text) return -1;
    memcpy(text, request, size);
    text[size] = 0;
    char *reply = stone_wasm_host(stone_wasm_context, name, text);
    free(text);
    if (!reply) return -1;
    stone_wasm_reply = reply;
    stone_wasm_reply_size = (uint32_t)strlen(reply);
    return (int32_t)stone_wasm_reply_size;
}

/* Each import's signature is "(*~)i": WAMR checks that (pointer, size) lies
 * in the module's memory and passes a native pointer. One function serves
 * every call: its NativeSymbol attachment is the name the host callback
 * gets, so a new host call is one table line. */
static int32_t stone_wasm_named(wasm_exec_env_t env, uint8_t *p, uint32_t n) {
    return stone_wasm_call((const char *)wasm_runtime_get_function_attachment(env), p, n);
}

static int32_t stone_wasm_copy_reply(wasm_exec_env_t env, uint8_t *buffer, uint32_t size) {
    uint32_t n = size < stone_wasm_reply_size ? size : stone_wasm_reply_size;
    if (n) memcpy(buffer, stone_wasm_reply, n);
    return (int32_t)n;
}

/* The agreed WASM host API (ollama docs/wasm-host.md, ocx_host_v1): its
 * calls reach the host callback as "ocx_host_v1.NAME". Stone answers
 * `fossil` (forum_post, markdown), `cache`, `fetch` and `media`; `reply` is shared.
 * Kept that way on purpose: console_host.reply and ocx_host_v1.reply read
 * the same buffer, whichever module the call came from. stone-media copies
 * its cache reply with console_host.reply, since Crystal names a wasm
 * import by its import name and two imports called reply collide (stone
 * run 92e392368a, Dec 11). */
static char *stone_wasm_copy(const char *text);

static int32_t stone_wasm_v1_named(wasm_exec_env_t env, uint8_t *p, uint32_t n) {
    /* An exact-length request: a NUL in it is invalid, not a cut. */
    if (memchr(p, 0, n) != NULL) {
        free(stone_wasm_reply);
        stone_wasm_reply = stone_wasm_copy("{\"error\":{\"code\":\"invalid\",\"message\":\"the request holds a NUL byte\"}}");
        stone_wasm_reply_size = stone_wasm_reply ? (uint32_t)strlen(stone_wasm_reply) : 0;
        return stone_wasm_reply ? (int32_t)stone_wasm_reply_size : -1;
    }
    return stone_wasm_call((const char *)wasm_runtime_get_function_attachment(env), p, n);
}

/* cache: get, status, read and drop of files named by their SHA3; fetch is
 * binary-safe (the body as base64); fetch and media as the draft defines them. */
static NativeSymbol stone_wasm_v1_imports[] = {
    { "fossil", (void *)stone_wasm_v1_named, "(*~)i", (void *)"ocx_host_v1.fossil" },
    { "cache", (void *)stone_wasm_v1_named, "(*~)i", (void *)"ocx_host_v1.cache" },
    { "fetch", (void *)stone_wasm_v1_named, "(*~)i", (void *)"ocx_host_v1.fetch" },
    { "media", (void *)stone_wasm_v1_named, "(*~)i", (void *)"ocx_host_v1.media" },
    { "reply", (void *)stone_wasm_copy_reply, "(*~)i", NULL },
};

static NativeSymbol stone_wasm_imports[] = {
    { "fossil", (void *)stone_wasm_named, "(*~)i", (void *)"fossil" },
    { "query", (void *)stone_wasm_named, "(*~)i", (void *)"query" },
    { "projects", (void *)stone_wasm_named, "(*~)i", (void *)"projects" },
    { "sync", (void *)stone_wasm_named, "(*~)i", (void *)"sync" },
    { "fetch", (void *)stone_wasm_named, "(*~)i", (void *)"fetch" },
    { "media", (void *)stone_wasm_named, "(*~)i", (void *)"media" },
    { "reply", (void *)stone_wasm_copy_reply, "(*~)i", NULL },
};

/* A temporary file in TMPDIR (the app's own tmp folder on iOS), already
 * unlinked, so it goes away when closed. */
static int stone_wasm_temp(void) {
    const char *dir = getenv("TMPDIR");
    char path[1024];
    snprintf(path, sizeof path, "%s/stone-wasm-XXXXXX", dir && *dir ? dir : "/tmp");
    int fd = mkstemp(path);
    if (fd >= 0) unlink(path);
    return fd;
}

/* The whole file behind fd, NUL-terminated. */
static char *stone_wasm_slurp(int fd, unsigned int *out_len) {
    off_t size = lseek(fd, 0, SEEK_END);
    if (size < 0) size = 0;
    char *text = malloc((size_t)size + 1);
    if (!text) return NULL;
    lseek(fd, 0, SEEK_SET);
    size_t have = 0;
    while (have < (size_t)size) {
        ssize_t n = read(fd, text + have, (size_t)size - have);
        if (n <= 0) break;
        have += (size_t)n;
    }
    text[have] = 0;
    if (out_len) *out_len = (unsigned int)have;
    return text;
}

static char *stone_wasm_copy(const char *text) {
    char *copy = malloc(strlen(text) + 1);
    if (copy) strcpy(copy, text);
    return copy;
}

int stone_wasm_run(const unsigned char *module, unsigned int size,
                   const char *const env[], int envc,
                   const char *input, unsigned int input_len,
                   char **out_text, char **err_text) {
    return stone_wasm_run_hosted(module, size, env, envc, input, input_len, NULL, NULL, out_text, err_text);
}

int stone_wasm_run_hosted(const unsigned char *module, unsigned int size,
                          const char *const env[], int envc,
                          const char *input, unsigned int input_len,
                          stone_wasm_host_fn host, void *context,
                          char **out_text, char **err_text) {
    return stone_wasm_run_hosted_len(module, size, env, envc, input, input_len, host, context,
                                     out_text, NULL, err_text);
}

int stone_wasm_run_hosted_len(const unsigned char *module, unsigned int size,
                              const char *const env[], int envc,
                              const char *input, unsigned int input_len,
                              stone_wasm_host_fn host, void *context,
                              char **out_text, unsigned int *out_len, char **err_text) {
    return stone_wasm_run_hosted_len_timed(module, size, env, envc, input, input_len, host, context,
                                           out_text, out_len, err_text, NULL);
}

static double monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000.0 + now.tv_nsec / 1e6;
}

/* Protected by stone_wasm_lock. WAMR borrows the mutable copy until unload. */
static wasm_module_t kept_module;
static unsigned char *kept_bytes;
static char *kept_key;
/* Reuse also needs the same size: a wrong key with other bytes reloads. */
static unsigned int kept_size;

static void drop_loaded_locked(void) {
    if (kept_module) wasm_runtime_unload(kept_module);
    free(kept_bytes);
    free(kept_key);
    kept_module = NULL;
    kept_bytes = NULL;
    kept_key = NULL;
    kept_size = 0;
}

void stone_wasm_drop_loaded(void) {
    pthread_mutex_lock(&stone_wasm_lock);
    drop_loaded_locked();
    pthread_mutex_unlock(&stone_wasm_lock);
}

int stone_wasm_run_hosted_len_timed(const unsigned char *module, unsigned int size,
                                    const char *const env[], int envc,
                                    const char *input, unsigned int input_len,
                                    stone_wasm_host_fn host, void *context,
                                    char **out_text, unsigned int *out_len, char **err_text,
                                    struct stone_wasm_times *times) {
    return stone_wasm_run_hosted_len_keyed(module, size, env, envc, input, input_len, host, context,
                                           out_text, out_len, err_text, times, NULL);
}

int stone_wasm_run_hosted_len_keyed(const unsigned char *module, unsigned int size,
                                    const char *const env[], int envc,
                                    const char *input, unsigned int input_len,
                                    stone_wasm_host_fn host, void *context,
                                    char **out_text, unsigned int *out_len, char **err_text,
                                    struct stone_wasm_times *times, const char *key) {
    char error[256] = "";
    int code = -1;
    int in_fd = -1, out_fd = -1, err_fd = -1;
    unsigned char *bytes = NULL;
    wasm_module_t loaded = NULL;
    wasm_module_inst_t instance = NULL;
    *out_text = NULL;
    if (out_len) *out_len = 0;
    *err_text = NULL;

    if (times) *times = (struct stone_wasm_times){0};
    double start = monotonic_ms();
    pthread_mutex_lock(&stone_wasm_lock);
    if (times) times->lock_ms = monotonic_ms() - start;
    if (!stone_wasm_ready) {
        RuntimeInitArgs args;
        memset(&args, 0, sizeof args);
        args.mem_alloc_type = Alloc_With_System_Allocator;
        if (!wasm_runtime_full_init(&args)) {
            snprintf(error, sizeof error, "WAMR didn't start");
            goto done;
        }
        if (!wasm_runtime_register_natives("console_host", stone_wasm_imports,
                                           sizeof stone_wasm_imports / sizeof stone_wasm_imports[0])) {
            snprintf(error, sizeof error, "WAMR didn't take Stone's imports");
            goto done;
        }
        if (!wasm_runtime_register_natives("ocx_host_v1", stone_wasm_v1_imports,
                                           sizeof stone_wasm_v1_imports / sizeof stone_wasm_v1_imports[0])) {
            snprintf(error, sizeof error, "WAMR didn't take Stone's ocx_host_v1 imports");
            goto done;
        }
        stone_wasm_ready = 1;
    }
    stone_wasm_host = host;
    stone_wasm_context = context;

    in_fd = stone_wasm_temp();
    out_fd = stone_wasm_temp();
    err_fd = stone_wasm_temp();
    if (in_fd < 0 || out_fd < 0 || err_fd < 0) {
        snprintf(error, sizeof error, "no temporary file for the module's input and output");
        goto done;
    }
    if (input_len && write(in_fd, input, input_len) != (ssize_t)input_len) {
        snprintf(error, sizeof error, "couldn't write the module's input");
        goto done;
    }
    lseek(in_fd, 0, SEEK_SET);

    if (key && kept_key && size == kept_size && strcmp(key, kept_key) == 0) {
        loaded = kept_module;
    } else {
        drop_loaded_locked();
        bytes = malloc(size);
        if (!bytes) goto done;
        memcpy(bytes, module, size);
        start = monotonic_ms();
        loaded = wasm_runtime_load(bytes, size, error, sizeof error);
        if (times) times->load_ms = monotonic_ms() - start;
        if (!loaded) goto done;

        /* If copying the key fails, finish this run without keeping it. */
        if (key) kept_key = stone_wasm_copy(key);
        if (kept_key) {
            kept_module = loaded;
            kept_bytes = bytes;
            kept_size = size;
            bytes = NULL;
        }
    }

    /* WASI closes the descriptors it's given, so it gets duplicates; the
     * originals stay open to read the output back. */
    char *argv[] = { "module" };
    wasm_runtime_set_wasi_args_ex(loaded, NULL, 0, NULL, 0, (const char **)env, (uint32_t)envc,
                                  argv, 1, dup(in_fd), dup(out_fd), dup(err_fd));
    start = monotonic_ms();
    instance = wasm_runtime_instantiate(loaded, 1024 * 1024, 0, error, sizeof error);
    if (times) times->instantiate_ms = monotonic_ms() - start;
    if (!instance) goto done;

    start = monotonic_ms();
    int executed = wasm_application_execute_main(instance, 0, NULL);
    if (times) times->main_ms = monotonic_ms() - start;
    if (executed) {
        code = (int)wasm_runtime_get_wasi_exit_code(instance);
    } else {
        const char *exception = wasm_runtime_get_exception(instance);
        snprintf(error, sizeof error, "%s", exception ? exception : "the module trapped");
        code = -1;
    }

done:
    stone_wasm_host = NULL;
    stone_wasm_context = NULL;
    free(stone_wasm_reply);
    stone_wasm_reply = NULL;
    stone_wasm_reply_size = 0;
    if (instance) wasm_runtime_deinstantiate(instance);
    if (loaded && loaded == kept_module) {
        /* Forget borrowed request pointers and closed descriptors. */
        wasm_runtime_set_wasi_args_ex(loaded, NULL, 0, NULL, 0, NULL, 0, NULL, 0, -1, -1, -1);
    } else if (loaded) {
        wasm_runtime_unload(loaded);
    }
    free(bytes);
    if (out_fd >= 0) *out_text = stone_wasm_slurp(out_fd, out_len);
    /* What the module wrote to stderr comes first, then the trap or load
     * error: a module often says why just before it traps (ocx-console
     * forum 8cde6f1077: only "Exception: unreachable" reached the page). */
    char *said = err_fd >= 0 ? stone_wasm_slurp(err_fd, NULL) : NULL;
    if (error[0]) {
        size_t n = said ? strlen(said) : 0;
        while (n > 0 && (said[n - 1] == '\n' || said[n - 1] == '\r' || said[n - 1] == ' ')) said[--n] = '\0';
        char *both = n ? (char *)malloc(n + strlen(error) + 3) : NULL;
        if (both) {
            snprintf(both, n + strlen(error) + 3, "%s\n%s", said, error);
            *err_text = both;
        } else {
            *err_text = stone_wasm_copy(error);
        }
        free(said);
    } else {
        *err_text = said;
    }
    if (!*out_text) *out_text = stone_wasm_copy("");
    if (!*err_text) *err_text = stone_wasm_copy("");
    if (in_fd >= 0) close(in_fd);
    if (out_fd >= 0) close(out_fd);
    if (err_fd >= 0) close(err_fd);
    pthread_mutex_unlock(&stone_wasm_lock);
    return code;
}

const unsigned char *stone_wasm_hello_module(unsigned int *size) {
    *size = (unsigned int)sizeof stone_wasm_hello;
    return stone_wasm_hello;
}
