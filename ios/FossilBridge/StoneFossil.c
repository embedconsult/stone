/*
 * StoneFossil — bridge implementation.
 *
 * Responsibilities, each isolated in its own helper:
 *   1. invoke_fossil()          run fossil_main() once, capturing stdout/stderr.
 *   2. stone_fossil_run()       public wrapper for one-shot commands.
 *   3. the loopback HTTP server reads one request, hands it to
 *      `fossil http <repo> --in REQ --out RESP --localauth`, returns the reply.
 *
 * The server mirrors exactly how Fossil's own `server`/`ui` commands dispatch
 * work (spawning `fossil http --in --out` per connection) — but in-process,
 * so no fork/exec is needed (and none is permitted on iOS).
 */

#include "StoneFossil.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <time.h>
#include <zlib.h>

/* Fossil's own bundled SQLite (extsrc/sqlite3.c, compiled into this same
 * archive -- see build-fossil-xcframework.sh/linux-crosslink-test.cr). Used
 * only by stone_fossil_query() below, which is the ONE place other than
 * Fossil's own command dispatch that touches a .fossil file's SQLite
 * directly -- deliberately the same library instance. */
#include "sqlite3.h"

/* Provided by the vendored Fossil core (src/main.c). */
extern int fossil_main(int argc, char **argv);

/* One lock guards every entry into Fossil (global state + single-threaded
 * SQLite). It is recursive so a writer can hold it across several commands
 * (stone_fossil_hold, e.g. a reply's four), which re-enter it on the same
 * thread. The query functions below never take it. */
static pthread_mutex_t g_fossil_lock;
static pthread_once_t lock_once = PTHREAD_ONCE_INIT;

static void init_fossil_lock(void) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) ||
        pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE) ||
        pthread_mutex_init(&g_fossil_lock, &attr)) abort();
    pthread_mutexattr_destroy(&attr);
}

void stone_fossil_hold(void) {
    pthread_once(&lock_once, init_fossil_lock);
    pthread_mutex_lock(&g_fossil_lock);
}

void stone_fossil_release(void) {
    pthread_mutex_unlock(&g_fossil_lock);
}

static pthread_mutex_t holder_lock = PTHREAD_MUTEX_INITIALIZER;
static char *holder_verb, *holder_repo;
static double holder_since;

void stone_fossil_current(char **verb, char **repo, double *since) {
    pthread_mutex_lock(&holder_lock);
    *verb = holder_verb ? strdup(holder_verb) : NULL;
    *repo = holder_repo ? strdup(holder_repo) : NULL;
    *since = holder_since;
    pthread_mutex_unlock(&holder_lock);
}

/* Copy before fossil_main rearranges argv. Never record a remote URL.
 * Each command clears the record when it ends, so between the commands of a
 * writer's hold it reads empty for a few milliseconds; only a reply waiting
 * behind a sync shows it, and a sync never waits behind that gap visibly. */
static void record_holder(int argc, char **argv) {
    const char *verb = argc > 1 ? argv[1] : NULL;
    const char *path = NULL;
    for (int i = 2; i < argc; ++i) {
        if (i + 1 < argc && strcmp(argv[i], "-R") == 0) {
            path = argv[i+1];
            break;
        }
        size_t n = strlen(argv[i]);
        if (n >= 7 && strcmp(argv[i]+n-7, ".fossil") == 0 &&
            !strstr(argv[i], "://")) path = argv[i];
    }
    if (!path && argc > 2 && (!strcmp(verb, "init") || !strcmp(verb, "http")))
        path = argv[2];
    if (!path && argc > 3 && !strcmp(verb, "clone")) path = argv[3];
    if (path && strstr(path, "://")) path = NULL;
    const char *slash = path ? strrchr(path, '/') : NULL;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    pthread_mutex_lock(&holder_lock);
    free(holder_verb);
    free(holder_repo);
    holder_verb = verb ? strdup(verb) : NULL;
    holder_repo = path ? strdup(slash ? slash+1 : path) : NULL;
    holder_since = verb ? now.tv_sec + now.tv_nsec / 1e9 : 0;
    pthread_mutex_unlock(&holder_lock);
}

/* ------------------------------------------------------------------ */
/* exit() interception                                                 */
/* ------------------------------------------------------------------ */
/*
 * Fossil is built around one-process-per-request: after serving an HTTP
 * request it funnels through fossil_exit() -> exit(), tearing down the whole
 * process. That is wrong for an in-process server, so the Fossil core is
 * compiled with -Dexit=stone_exit (see the build scripts). When a Fossil call
 * is "armed" (we are inside invoke_fossil), stone_exit longjmp()s back to the
 * shim instead of terminating; otherwise it behaves like the real _exit().
 *
 * This is safe because fossil_exit() already calls db_close() before exiting,
 * so the repository is flushed and closed before we unwind. Each fossil_main()
 * begins with memset(&g,0,...), so global state is reset for the next request.
 * The single g_fossil_lock guarantees only one armed call at a time, so a
 * single jmp_buf suffices. The lock is recursive (stone_fossil_hold), so this
 * stays true only while nothing calls invoke_fossil from inside fossil_main
 * on the same thread; nothing does, and a callback that did would clobber
 * this one global.
 */
static jmp_buf g_exit_jmp;
static int g_exit_armed = 0;
static int g_exit_code = 0;

/* Replaces exit() inside the Fossil core (via -Dexit=stone_exit). */
__attribute__((noreturn)) void stone_exit(int rc) {
    if (g_exit_armed) {
        g_exit_code = rc;
        g_exit_armed = 0;
        longjmp(g_exit_jmp, 1);
    }
    _exit(rc);
}

/* ------------------------------------------------------------------ */
/* Temp-file helpers                                                   */
/* ------------------------------------------------------------------ */

/* Build a unique temp path and open it. Returns fd (>=0) or -1.
 * On success, *out_path is a malloc()'d path the caller must free+unlink. */
static int open_tempfile(const char *tag, char **out_path) {
    const char *dir = getenv("TMPDIR");
    if (dir == NULL || dir[0] == '\0') dir = "/tmp";

    size_t need = strlen(dir) + strlen(tag) + 32;
    char *path = (char *)malloc(need);
    if (path == NULL) return -1;
    snprintf(path, need, "%s/stone-%s-XXXXXX", dir, tag);

    int fd = mkstemp(path);
    if (fd < 0) {
        free(path);
        return -1;
    }
    *out_path = path;
    return fd;
}

/* Read an entire file into a NUL-terminated malloc()'d buffer.
 * Returns the byte length (excluding the terminator), or -1 on error. */
static long read_file_all(const char *path, char **out_buf) {
    FILE *f = fopen(path, "rb");
    if (f == NULL) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long n = ftell(f);
    if (n < 0) { fclose(f); return -1; }
    rewind(f);

    char *buf = (char *)malloc((size_t)n + 1);
    if (buf == NULL) { fclose(f); return -1; }
    size_t got = fread(buf, 1, (size_t)n, f);
    fclose(f);
    buf[got] = '\0';
    *out_buf = buf;
    return (long)got;
}

/* ------------------------------------------------------------------ */
/* Core: run fossil_main() with stdout/stderr captured to a buffer.    */
/* ------------------------------------------------------------------ */

/* Fossil needs a user identity for clone/commit. iOS sets no USER environment
 * variable and there is no global Fossil config, so seed a sensible default
 * once. setenv(..., 0) leaves any identity the host already provided intact. */
static pthread_once_t g_env_once = PTHREAD_ONCE_INIT;
static void stone_init_env(void) {
    setenv("USER", "stone", 0);
    setenv("FOSSIL_USER", "stone", 0);
}

void stone_fossil_set_user(const char *user) {
    if (user == NULL || user[0] == '\0') return;
    setenv("USER", user, 1);
    setenv("FOSSIL_USER", user, 1);
}

void stone_fossil_set_ca_file(const char *path) {
    if (path == NULL || path[0] == '\0') return;
    setenv("SSL_CERT_FILE", path, 1);
}

void stone_fossil_set_home(const char *path) {
    if (path == NULL || path[0] == '\0') return;
    setenv("FOSSIL_HOME", path, 1);
}

/* The stall watcher for network commands, defined after the server state. */
struct StallWatch;
static struct StallWatch *stall_watch_begin(int argc, char *argv[], int idle_seconds);
static char *stall_watch_end(struct StallWatch *w);

/* argv here is the FULL vector including "fossil" at index 0. */
static int invoke_fossil(int argc, char *argv[], char **out_text, int idle_seconds) {
    pthread_once(&g_env_once, stone_init_env);
    stone_fossil_hold();
    record_holder(argc, argv);

    char *cap_path = NULL;
    int cap_fd = -1;
    int saved_out = -1, saved_err = -1;

    if (out_text != NULL) {
        cap_fd = open_tempfile("out", &cap_path);
        if (cap_fd >= 0) {
            fflush(stdout);
            fflush(stderr);
            saved_out = dup(STDOUT_FILENO);
            saved_err = dup(STDERR_FILENO);
            dup2(cap_fd, STDOUT_FILENO);
            dup2(cap_fd, STDERR_FILENO);
        }
    }

    /* Arm exit interception so a request that ends in fossil_exit()/exit()
     * unwinds back here instead of terminating the process. */
    int rc;
    g_exit_code = 0;
    struct StallWatch *const watch = stall_watch_begin(argc, argv, idle_seconds);
    if (setjmp(g_exit_jmp) == 0) {
        g_exit_armed = 1;
        rc = fossil_main(argc, argv);
    } else {
        /* Returned via stone_exit()/longjmp after serving the request. */
        rc = g_exit_code;
    }
    g_exit_armed = 0;
    char *stall_note = stall_watch_end(watch);
    /* The note is evidence, not the verdict: Fossil exits 0 from a sync
     * whose server never replied ("Round-trips: 0"), and a command that
     * succeeded anyway lost only a quiet connection that wasn't its own.
     * RepoStore uses the note only for a run that otherwise failed. */
    if (stall_note != NULL) printf("\n%s\n", stall_note);

    if (out_text != NULL && cap_fd >= 0) {
        fflush(stdout);
        fflush(stderr);
        dup2(saved_out, STDOUT_FILENO);
        dup2(saved_err, STDERR_FILENO);
        close(saved_out);
        close(saved_err);
        close(cap_fd);

        char *buf = NULL;
        if (read_file_all(cap_path, &buf) >= 0) {
            *out_text = buf;
        } else {
            *out_text = NULL;
        }
        unlink(cap_path);
        free(cap_path);
    }
    free(stall_note);

    record_holder(0, NULL);
    stone_fossil_release();
    return rc;
}

int stone_fossil_run(int argc, const char *const argv[], char **out_text) {
    return stone_fossil_run_idle(argc, argv, out_text, 0);
}

int stone_fossil_run_idle(int argc, const char *const argv[], char **out_text,
                          int idle_seconds) {
    if (out_text) *out_text = NULL;

    /* Prepend "fossil" to form the full argument vector. */
    int full = argc + 1;
    char **vec = (char **)calloc((size_t)full + 1, sizeof(char *));
    if (vec == NULL) return -1;
    vec[0] = strdup("fossil");
    for (int i = 0; i < argc; i++) vec[i + 1] = strdup(argv[i]);

    /* Fossil edits the argv it is given in place: find_option() removes
     * each option it consumes by shifting the later entries left, so after
     * e.g. "bundle import B -R R --publish --force" vec[] holds some
     * pointers twice and others not at all. Freeing vec[] afterwards was a
     * double free (SIGABRT in stone_fossil_run on the phone, sending a
     * conversation reply). Free the strings from this untouched copy. */
    char **owned = (char **)malloc((size_t)full * sizeof(char *));
    if (owned == NULL) {
        for (int i = 0; i < full; i++) free(vec[i]);
        free(vec);
        return -1;
    }
    memcpy(owned, vec, (size_t)full * sizeof(char *));

    int rc = invoke_fossil(full, vec, out_text, idle_seconds);

    for (int i = 0; i < full; i++) free(owned[i]);
    free(owned);
    free(vec);
    return rc;
}

/* ------------------------------------------------------------------ */
/* Loopback HTTP server                                                */
/* ------------------------------------------------------------------ */

typedef struct {
    int listen_fd;
    int port;
    char *repo_path;
    pthread_t thread;
    volatile int running;
} ServerState;

static ServerState g_server = {.listen_fd = -1, .port = 0, .repo_path = NULL,
                               .running = 0};

/* ------------------------------------------------------------------ */
/* Stall watcher for network commands                                  */
/* ------------------------------------------------------------------ */
/*
 * Fossil's client reads from the network with no timeout: recv() in
 * http_socket.c, BIO_read() in http_ssl.c. A connection left behind when the
 * phone changes networks (Wi-Fi to cellular) gets no data and no error, so a
 * sync waited forever, holding g_fossil_lock, and every later Fossil call
 * queued behind it (stone, forum bf03cfb54e). A connect() that never
 * completes is not watched here; the kernel ends it (about 75 s).
 *
 * While sync, pull, push, clone, configuration or uv sync runs, a thread looks once a
 * second at each connected TCP socket that the command could own: opened
 * since it began (an fd and local port not seen at the start), to the port
 * of the command's URL, and not one of the loopback server's connections.
 * Each socket's own bytes moved are tracked (received, plus sent less
 * retransmitted), so another busy connection cannot hide a dead one. A
 * A socket that has moved nothing for the idle limit (60 s) is shut down,
 * with SIGPIPE off: Fossil's read then fails and the command
 * ends through its own error path. invoke_fossil adds a line starting
 * "Stone ended this sync:" to the output; for a run that failed, RepoStore
 * shows that line as the reason and writes a Hang Log entry. Nothing retries.
 *
 * Fossil itself is untouched. A URLSession connection opened during the
 * command to the same port and silent for the whole limit would also be
 * shut down; those requests report their errors.
 */
#include <sys/resource.h>
#if defined(__linux__)
#include <linux/tcp.h>   /* struct tcp_info, which netinet/tcp.h hides here */
#else
#include <netinet/tcp.h>
#endif

#define STONE_IDLE_DEFAULT 60
#define STONE_WATCH_MAX_FD 4096
#define STONE_WATCH_TRACKED 32

typedef struct {
    int fd, lport, seen;
    unsigned long long moved, rx, tx;
    time_t since;
    char peer[96];
} StallSocket;

typedef struct StallWatch {
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    int done;
    int fired;
    int idle_limit;
    int want_port;              /* the URL's port; 0 = any */
    int max_fd;
    int before[STONE_WATCH_MAX_FD];   /* local port + 1 of each socket open at the start */
    StallSocket tracked[STONE_WATCH_TRACKED];
    int ntracked;
    char note[256];
} StallWatch;

/* Is fd a connected TCP socket with byte counts? If so, sets its local and
 * peer ports, its bytes moved (received, sent, and the total used for
 * progress) and its peer as text, and returns 1. Without byte counts
 * nothing can show a stall, so such a socket is never counted and the
 * watch never fires. */
static int stall_socket(int fd, int *lport, int *pport, unsigned long long *rx,
                        unsigned long long *tx, unsigned long long *moved,
                        char *peer, size_t peer_len) {
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISSOCK(st.st_mode)) return 0;
    int type = 0;
    socklen_t tl = sizeof(type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl) != 0 || type != SOCK_STREAM) return 0;
    struct sockaddr_storage ps, ls;
    socklen_t pl = sizeof(ps), ll = sizeof(ls);
    if (getpeername(fd, (struct sockaddr *)&ps, &pl) != 0) return 0;
    if (ps.ss_family != AF_INET && ps.ss_family != AF_INET6) return 0;
    if (getsockname(fd, (struct sockaddr *)&ls, &ll) != 0) return 0;
    *lport = ls.ss_family == AF_INET ? ntohs(((struct sockaddr_in *)&ls)->sin_port)
                                     : ntohs(((struct sockaddr_in6 *)&ls)->sin6_port);
    if (g_server.port > 0 && *lport == g_server.port) return 0;   /* the loopback server's */
    char host[INET6_ADDRSTRLEN] = "?";
    if (ps.ss_family == AF_INET) {
        inet_ntop(AF_INET, &((struct sockaddr_in *)&ps)->sin_addr, host, sizeof(host));
        *pport = ntohs(((struct sockaddr_in *)&ps)->sin_port);
    } else {
        inet_ntop(AF_INET6, &((struct sockaddr_in6 *)&ps)->sin6_addr, host, sizeof(host));
        *pport = ntohs(((struct sockaddr_in6 *)&ps)->sin6_port);
    }
    snprintf(peer, peer_len, "%s port %d", host, *pport);
    int counted = 0;
#if defined(TCP_CONNECTION_INFO)
    struct tcp_connection_info ci;
    socklen_t cl = sizeof(ci);
    if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &ci, &cl) == 0) {
        *rx = ci.tcpi_rxbytes;
        *tx = ci.tcpi_txbytes;
        *moved = ci.tcpi_rxbytes + (ci.tcpi_txbytes - ci.tcpi_txretransmitbytes);
        counted = 1;
    }
#elif defined(TCP_INFO) && defined(__linux__)
    struct tcp_info ti;
    socklen_t il = sizeof(ti);
    if (getsockopt(fd, IPPROTO_TCP, TCP_INFO, &ti, &il) == 0) {
        *rx = ti.tcpi_bytes_received;
        *tx = ti.tcpi_bytes_acked;
        *moved = *rx + *tx;
        counted = 1;
    }
#endif
    return counted;
}

/* The port of the first http(s) URL among the command's arguments, or 0. */
static int stall_url_port(int argc, char *argv[]) {
    for (int i = 2; i < argc; i++) {
        const char *u = argv[i];
        const char *p = u ? strstr(u, "://") : NULL;
        if (p == NULL) continue;
        int dflt = strncmp(u, "https://", 8) == 0 ? 443 : strncmp(u, "http://", 7) == 0 ? 80 : 0;
        if (dflt == 0) continue;
        const char *h = p + 3;
        const char *end = strchr(h, '/');
        if (end == NULL) end = h + strlen(h);
        for (const char *q = h; q < end; q++) if (*q == '@') h = q + 1;
        const char *colon = NULL;
        if (*h == '[') {
            const char *rb = memchr(h, ']', (size_t)(end - h));
            if (rb && rb + 1 < end && rb[1] == ':') colon = rb + 1;
        } else {
            colon = memchr(h, ':', (size_t)(end - h));
        }
        /* A plain http remote may redirect to https: watch any port. */
        return colon ? atoi(colon + 1) : (dflt == 80 ? 0 : dflt);
    }
    return 0;
}

static void *stall_watch_main(void *arg) {
    StallWatch *w = (StallWatch *)arg;
    pthread_mutex_lock(&w->lock);
    while (!w->done) {
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += 1;
        pthread_cond_timedwait(&w->cond, &w->lock, &until);
        if (w->done) break;
        time_t now = time(NULL);

        for (int i = 0; i < w->ntracked; i++) w->tracked[i].seen = 0;
        for (int fd = 0; fd < w->max_fd; fd++) {
            int lport = 0, pport = 0;
            unsigned long long rx = 0, tx = 0, moved = 0;
            char peer[96];
            if (!stall_socket(fd, &lport, &pport, &rx, &tx, &moved, peer, sizeof(peer))) continue;
            if (w->before[fd] == lport + 1) continue;           /* open at the start */
            if (w->want_port && pport != w->want_port) continue;
            StallSocket *t = NULL;
            for (int i = 0; i < w->ntracked; i++)
                if (w->tracked[i].fd == fd && w->tracked[i].lport == lport) t = &w->tracked[i];
            if (t == NULL) {
                if (w->ntracked == STONE_WATCH_TRACKED) continue;
                t = &w->tracked[w->ntracked++];
                memset(t, 0, sizeof(*t));
                t->fd = fd; t->lport = lport; t->moved = moved; t->since = now;
            } else if (t->moved != moved) {
                t->moved = moved;
                t->since = now;
            }
            t->seen = 1; t->rx = rx; t->tx = tx;
            memcpy(t->peer, peer, sizeof(t->peer));
        }
        int kept = 0;   /* forget sockets that closed */
        for (int i = 0; i < w->ntracked; i++)
            if (w->tracked[i].seen) w->tracked[kept++] = w->tracked[i];
        w->ntracked = kept;

        /* Each socket on its own, so a busy one can't hide a dead one. A
         * quiet one that wasn't the command's is harmless to end: the note
         * counts only for a run that failed (RepoStore). */
        for (int i = 0; i < w->ntracked; i++) {
            StallSocket *t = &w->tracked[i];
            if (now - t->since < w->idle_limit) continue;
#if defined(SO_NOSIGPIPE)
            int one = 1;
            setsockopt(t->fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
            shutdown(t->fd, SHUT_RDWR);
            if (!w->fired) {
                snprintf(w->note, sizeof(w->note),
                         "Stone ended this sync: no data from %s for %ld s, after %llu bytes received and %llu sent.",
                         t->peer, (long)(now - t->since), t->rx, t->tx);
            }
            t->since = now;   /* once; Fossil closes it soon */
            w->fired = 1;
        }
    }
    pthread_mutex_unlock(&w->lock);
    return NULL;
}

/* Starts a watch for a network command (argv[1] is the command), or NULL.
 * idle_seconds <= 0 means the default. */
static StallWatch *stall_watch_begin(int argc, char *argv[], int idle_seconds) {
    if (argc < 2 || argv[1] == NULL) return NULL;
    const char *cmd = argv[1];
    /* uv sync too: it talks to the server under the same lock, and a stalled
     * one held every later Fossil call, a reply's save included (Dec 20). */
    const int uv_sync = strcmp(cmd, "uv") == 0 && argc > 2 && argv[2] != NULL && strcmp(argv[2], "sync") == 0;
    if (strcmp(cmd, "sync") != 0 && strcmp(cmd, "pull") != 0 && strcmp(cmd, "push") != 0
        && strcmp(cmd, "clone") != 0 && strcmp(cmd, "configuration") != 0 && !uv_sync) return NULL;
    StallWatch *w = (StallWatch *)calloc(1, sizeof(StallWatch));
    if (w == NULL) return NULL;
    w->idle_limit = idle_seconds > 0 ? idle_seconds : STONE_IDLE_DEFAULT;
    w->want_port = stall_url_port(argc, argv);
    struct rlimit rl;
    w->max_fd = STONE_WATCH_MAX_FD;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < (rlim_t)STONE_WATCH_MAX_FD)
        w->max_fd = (int)rl.rlim_cur;
    for (int fd = 0; fd < w->max_fd; fd++) {
        struct stat st;
        struct sockaddr_storage ls;
        socklen_t ll = sizeof(ls);
        if (fstat(fd, &st) != 0 || !S_ISSOCK(st.st_mode)) continue;
        if (getsockname(fd, (struct sockaddr *)&ls, &ll) != 0) { w->before[fd] = 1; continue; }
        int lport = ls.ss_family == AF_INET ? ntohs(((struct sockaddr_in *)&ls)->sin_port)
                  : ls.ss_family == AF_INET6 ? ntohs(((struct sockaddr_in6 *)&ls)->sin6_port) : 0;
        w->before[fd] = lport + 1;
    }
    pthread_mutex_init(&w->lock, NULL);
    pthread_cond_init(&w->cond, NULL);
    if (pthread_create(&w->thread, NULL, stall_watch_main, w) != 0) {
        pthread_mutex_destroy(&w->lock);
        pthread_cond_destroy(&w->cond);
        free(w);
        return NULL;
    }
    return w;
}

int stone_fossil_silent_listener(int *out_port) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return -1;
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof(a);
    if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0 || listen(s, 4) != 0
        || getsockname(s, (struct sockaddr *)&a, &len) != 0) {
        close(s);
        return -1;
    }
    if (out_port) *out_port = ntohs(a.sin_port);
    return s;
}

/* Stops the watch. If it ended the command, returns its malloc()'d note. */
static char *stall_watch_end(StallWatch *w) {
    if (w == NULL) return NULL;
    pthread_mutex_lock(&w->lock);
    w->done = 1;
    pthread_cond_signal(&w->cond);
    pthread_mutex_unlock(&w->lock);
    pthread_join(w->thread, NULL);
    char *note = w->fired ? strdup(w->note) : NULL;
    pthread_mutex_destroy(&w->lock);
    pthread_cond_destroy(&w->cond);
    free(w);
    return note;
}

/* Guards g_server.repo_path so it can be swapped (retargeted) from another
 * thread while the accept loop is reading it between requests. */
static pthread_mutex_t g_repo_lock = PTHREAD_MUTEX_INITIALIZER;

/* Read exactly n bytes worth of one HTTP request from the socket into a temp
 * file: request line + headers (until CRLFCRLF) plus Content-Length body.
 * Returns a malloc()'d temp path on success (caller unlink+free), or NULL. */
static char *slurp_request(int fd) {
    size_t cap = 8192, len = 0;
    char *buf = (char *)malloc(cap);
    if (buf == NULL) return NULL;

    long header_end = -1;       /* index just past the CRLFCRLF */
    long content_length = 0;
    long total_needed = -1;

    for (;;) {
        if (len == cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap);
            if (nb == NULL) { free(buf); return NULL; }
            buf = nb;
        }
        ssize_t r = read(fd, buf + len, cap - len);
        if (r < 0) {
            if (errno == EINTR) continue;
            free(buf);
            return NULL;
        }
        if (r == 0) break; /* peer closed */
        len += (size_t)r;

        if (header_end < 0) {
            /* Look for end of headers. */
            for (size_t i = 3; i < len; i++) {
                if (buf[i - 3] == '\r' && buf[i - 2] == '\n' &&
                    buf[i - 1] == '\r' && buf[i] == '\n') {
                    header_end = (long)i + 1;
                    break;
                }
            }
            if (header_end >= 0) {
                /* Parse Content-Length (case-insensitive) within headers. */
                for (long i = 0; i + 15 < header_end; i++) {
                    if (strncasecmp(buf + i, "content-length:", 15) == 0) {
                        content_length = strtol(buf + i + 15, NULL, 10);
                        if (content_length < 0) content_length = 0;
                        break;
                    }
                }
                total_needed = header_end + content_length;
            }
        }
        if (total_needed >= 0 && (long)len >= total_needed) break;
    }

    if (header_end < 0) { free(buf); return NULL; }

    char *path = NULL;
    int tfd = open_tempfile("req", &path);
    if (tfd < 0) { free(buf); return NULL; }
    long want = (total_needed >= 0) ? total_needed : (long)len;
    if (want > (long)len) want = (long)len;
    ssize_t w = write(tfd, buf, (size_t)want);
    close(tfd);
    free(buf);
    if (w != want) { unlink(path); free(path); return NULL; }
    return path;
}

/* Write the whole response buffer to the socket, then close the write side. */
static void send_all(int fd, const char *data, long len) {
    long off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            break;
        }
        off += w;
    }
    shutdown(fd, SHUT_WR);
}

static void handle_connection(int cfd) {
    char *req_path = slurp_request(cfd);
    if (req_path == NULL) return;

    char *resp_path = NULL;
    int rfd = open_tempfile("resp", &resp_path);
    if (rfd < 0) { unlink(req_path); free(req_path); return; }
    close(rfd); /* fossil opens it by name for writing */

    char baseurl[64];
    /* The listening socket is deliberately IPv4-only (INADDR_LOOPBACK).
     * Use its literal address in Fossil's generated redirects too: WKWebView
     * may resolve localhost to ::1 first, where this server is not listening. */
    snprintf(baseurl, sizeof(baseurl), "http://127.0.0.1:%d", g_server.port);

    /* Snapshot the current repo path so a concurrent retarget can't free it
     * out from under this request. */
    pthread_mutex_lock(&g_repo_lock);
    char *repo = g_server.repo_path ? strdup(g_server.repo_path) : NULL;
    pthread_mutex_unlock(&g_repo_lock);
    if (repo == NULL) {
        unlink(req_path); free(req_path);
        unlink(resp_path); free(resp_path);
        return;
    }

    char *argv[] = {
        "fossil", "http", repo,
        "--in", req_path,
        "--out", resp_path,
        "--ipaddr", "127.0.0.1",
        "--baseurl", baseurl,
        "--localauth",   /* localhost gets full admin/read-write access */
        "--nossl",
        "--nocompress",
        NULL};
    int argc = (int)(sizeof(argv) / sizeof(argv[0])) - 1;

    invoke_fossil(argc, argv, NULL, 0);
    free(repo);

    char *resp = NULL;
    long n = read_file_all(resp_path, &resp);
    if (n >= 0 && resp != NULL) {
        send_all(cfd, resp, n);
        free(resp);
    }

    unlink(req_path);
    free(req_path);
    unlink(resp_path);
    free(resp_path);
}

/* Serve one accepted connection, then close it. Runs on its own detached
 * thread (see accept_loop). The Fossil work it triggers is still serialized by
 * g_fossil_lock inside invoke_fossil; threading here only keeps a slow or idle
 * socket from blocking other connections. */
static void *connection_thread(void *arg) {
    int cfd = *(int *)arg;
    free(arg);
    handle_connection(cfd);
    close(cfd);
    return NULL;
}

static void *accept_loop(void *arg) {
    (void)arg;
    while (g_server.running) {
        int cfd = accept(g_server.listen_fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break; /* listen socket closed -> shut down */
        }
        /* Hand each connection to its own short-lived thread. A browser opens
         * several connections per page (and speculative/preconnect sockets that
         * may stay idle); serving them serially here would let one stalled
         * read() block the request the page is actually waiting on. */
        int *pfd = (int *)malloc(sizeof(int));
        if (pfd == NULL) { close(cfd); continue; }
        *pfd = cfd;
        pthread_t t;
        if (pthread_create(&t, NULL, connection_thread, pfd) != 0) {
            free(pfd);
            close(cfd);
            continue;
        }
        pthread_detach(t);
    }

    /* Falling out of the loop means the listening socket is no longer being
     * serviced (either a deliberate shutdown via stone_fossil_server_stop(),
     * which already closed listen_fd itself, or accept() failing for a
     * reason other than EINTR -- e.g. fd exhaustion under load from a large
     * repo's many concurrent WKWebView connections). Either way, reflect
     * that here so a future stone_fossil_server_start() call sees a truthful
     * g_server.running and can recover by starting a fresh listener, instead
     * of believing a silently-dead server is still healthy and handing back
     * a URL nothing is listening on -- which is what "Couldn't load the
     * local Fossil page: Could not connect to the server" looks like from
     * the WebView's side once this happens once, and never goes away for
     * the rest of the app session (see the fix note below).
     */
    g_server.running = 0;
    if (g_server.listen_fd >= 0) {
        close(g_server.listen_fd);
        g_server.listen_fd = -1;
    }
    return NULL;
}

int stone_fossil_server_start(const char *repo_path, int *out_port) {
    if (repo_path == NULL || out_port == NULL) return -1;
    if (g_server.running) {
        /* Already up -- report the real port. Previously this returned
         * success without ever touching *out_port, which left the caller's
         * `var port: Int32 = 0` at its default and produced a URL like
         * http://127.0.0.1:0/ -- an address nothing can ever connect to.
         * That silently-wrong URL is exactly the "Couldn't connect to the
         * server" failure reported for BQ2: whatever repo is opened right
         * after the accept loop dies (see the cleanup added above) hits
         * this branch, since g_server.running was stale-true. */
        *out_port = g_server.port;
        return 0;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK); /* 127.0.0.1 only */
    addr.sin_port = 0;                              /* OS-assigned port */

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    socklen_t alen = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &alen) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 16) < 0) {
        close(fd);
        return -1;
    }

    g_server.listen_fd = fd;
    g_server.port = ntohs(addr.sin_port);
    g_server.repo_path = strdup(repo_path);
    g_server.running = 1;

    if (pthread_create(&g_server.thread, NULL, accept_loop, NULL) != 0) {
        g_server.running = 0;
        close(fd);
        g_server.listen_fd = -1;
        free(g_server.repo_path);
        g_server.repo_path = NULL;
        return -1;
    }

    *out_port = g_server.port;
    return 0;
}

int stone_fossil_server_set_repo(const char *repo_path) {
    if (repo_path == NULL) return -1;
    if (!g_server.running) return -1;

    char *copy = strdup(repo_path);
    if (copy == NULL) return -1;

    pthread_mutex_lock(&g_repo_lock);
    free(g_server.repo_path);
    g_server.repo_path = copy;
    pthread_mutex_unlock(&g_repo_lock);
    return 0;
}

void stone_fossil_server_stop(void) {
    if (!g_server.running) return;
    g_server.running = 0;
    if (g_server.listen_fd >= 0) {
        shutdown(g_server.listen_fd, SHUT_RDWR);
        close(g_server.listen_fd);
        g_server.listen_fd = -1;
    }
    pthread_join(g_server.thread, NULL);
    pthread_mutex_lock(&g_repo_lock);
    free(g_server.repo_path);
    g_server.repo_path = NULL;
    pthread_mutex_unlock(&g_repo_lock);
    g_server.port = 0;
}

/* ------------------------------------------------------------------ */
/* Read-only query (MaintainerRequestScanner)                          */
/* ------------------------------------------------------------------ */

/* Append `srclen` bytes at `src` to the growable buffer `*bufp`/`*lenp`
 * (capacity `*capp`), growing it as needed. Returns 0 on success, -1 on
 * allocation failure (buffer already freed in that case). */
static int query_buf_append(char **bufp, size_t *lenp, size_t *capp,
                             const char *src, size_t srclen) {
    size_t need = *lenp + srclen + 1;
    if (need > *capp) {
        size_t newcap = *capp;
        while (newcap < need) newcap *= 2;
        char *nb = (char *)realloc(*bufp, newcap);
        if (nb == NULL) {
            free(*bufp);
            *bufp = NULL;
            return -1;
        }
        *bufp = nb;
        *capp = newcap;
    }
    memcpy(*bufp + *lenp, src, srclen);
    *lenp += srclen;
    (*bufp)[*lenp] = '\0';
    return 0;
}

/* Provided by the patched Fossil core (src/main.c; scripts/fossil-inprocess.patch):
 * set on a thread whose SQLite errors must not go through Fossil's logger. */
extern __thread int stoneLogMuted;

/* How long a read waits for a sync's write to finish before giving up. A
 * write's COMMIT holds the file exclusively, briefly; with no wait, a read
 * landing in it failed at once and read as "nothing here". */
#define STONE_QUERY_BUSY_MS 2000

/* Why a read failed, as "Error: ..." in a malloc'd *why (when why is not
 * NULL): SQLite's own message, so an app can say what went wrong. */
static void query_why(char **why, const char *what, sqlite3 *db) {
    if (why == NULL) return;
    const char *msg = db ? sqlite3_errmsg(db) : NULL;
    size_t n = strlen(what) + (msg ? strlen(msg) : 0) + 16;
    *why = (char *)malloc(n);
    if (*why) snprintf(*why, n, msg ? "Error: %s: %s" : "Error: %s", what, msg);
}

/* Appends n bytes as padded standard base64, as the WASM host API gives
 * every binary value (ollama docs/wasm-host.md, "Request and reply"). */
static int query_buf_append_base64(char **b, size_t *l, size_t *c, const unsigned char *p, int n) {
    static const char digits[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    char quad[4];
    for (int k = 0; k < n; k += 3) {
        unsigned v = (unsigned)p[k] << 16;
        if (k + 1 < n) v |= (unsigned)p[k + 1] << 8;
        if (k + 2 < n) v |= p[k + 2];
        quad[0] = digits[(v >> 18) & 63];
        quad[1] = digits[(v >> 12) & 63];
        quad[2] = k + 1 < n ? digits[(v >> 6) & 63] : '=';
        quad[3] = k + 2 < n ? digits[v & 63] : '=';
        if (query_buf_append(b, l, c, quad, 4) != 0) return -1;
    }
    return 0;
}
static void shell_content(sqlite3_context *ctx, int argc, sqlite3_value **argv);

/* What an app may not read (stone a5a1b65c55, for social-badge, Dec 15):
 * private artifacts (forum posts awaiting moderation, private branches),
 * shunned ones, and secrets (the user table's password hashes and login
 * cookies; config rows holding a password or the captcha secret). Each table
 * listed is shadowed by a temporary view of the same name keeping only the
 * rows where its condition holds. SQLite looks a name up in temp first, so an
 * app's SQL reads the view unchanged. */
/* Known gaps, left on purpose (The One Place, Dec 15: Jason values
 * parsimony, and an app is one he chose to pin):
 * - References from visible rows to hidden artifacts stay: mlink.fid and pid,
 *   plink.pid, tagxref.srcid and value, event.ecomment, forumpost.fprev and
 *   froot. They give a rid or a copied text, not the artifact.
 * - ticket and chat are readable whole. A pending ticket edit (only on a
 *   clone made with --private) can set ticket fields an app then sees.
 * - A bare count(*) or EXISTS over a real table counts hidden rows (SQLite
 *   doesn't always ask the authorizer when no column is read), and so can
 *   sqlite_stat1 in an analyzed repository.
 * - Names are matched as Fossil's schema spells them (lower case).
 * - A view has no rowid of its own (SELECT rowid FROM mlink), and content()
 *   of a visible artifact whose delta base was shunned after the last
 *   rebuild is NULL.
 * - When a forum post's newest revision is hidden (a pending edit, or a
 *   deletion shunned after the last rebuild), its forumpost row is hidden
 *   too, so an app sees the previous revision as the newest and shows that
 *   text. Fossil's own forum shows a placeholder or nothing. Asked for by
 *   social-badge; left, as rare on a phone clone.
 * - filename is readable whole, so a file name used only on a private
 *   branch shows (wasm-runtime's W.25d review: after a --private commit
 *   adding secret.txt, SELECT name FROM filename gave it). A name, not
 *   the file's content.
 * - main.sqlite_schema is readable: the tables' shape, no rows. */
#define APP_SHOWN(key) key " NOT IN (SELECT rid FROM main.private UNION " \
    "SELECT rid FROM main.blob WHERE uuid IN (SELECT uuid FROM main.shun))"
static const char *const app_views[][2] = {
    {"blob", APP_SHOWN("rid")}, {"delta", APP_SHOWN("rid")}, {"event", APP_SHOWN("objid")},
    {"forumpost", APP_SHOWN("fpid")}, {"mlink", APP_SHOWN("mid")}, {"plink", APP_SHOWN("cid")},
    {"leaf", APP_SHOWN("rid")}, {"tagxref", APP_SHOWN("rid")}, {"backlink", APP_SHOWN("srcid")},
    {"attachment", APP_SHOWN("attachid")}, {"ticketchng", APP_SHOWN("tkt_rid")},
    {"cherrypick", APP_SHOWN("childid")}, {"unclustered", APP_SHOWN("rid")},
    {"unsent", APP_SHOWN("rid")}, {"phantom", APP_SHOWN("rid")}, {"orphan", APP_SHOWN("rid")},
    /* Fossil's names (url.c, login.c, captcha.c, Fossil 2.26). */
    {"config", "name NOT IN ('last-sync-pw', 'parent-project-pw') AND name NOT GLOB 'sync-pw:*' "
               "AND name NOT GLOB 'captcha-secret*'"},
};
#define APP_VIEW_COUNT (sizeof app_views / sizeof app_views[0])

/* The views' names an app can't know. An authorizer only learns a read's
 * innermost view by name, and a CTE an app writes can take any name (Codex's
 * review of 403ea324f2: WITH blob AS (SELECT * FROM main.blob) read every
 * blob). So each view "blob" reads a view "blob_TOKEN", where TOKEN is random
 * for each connection, and only those inner views may read main's tables.
 * The temp schema, which names them, isn't readable by an app. */
typedef struct { char token[33]; } AppHide;

static int app_inner_view(const AppHide *hide, const char *view) {
    if (view == NULL) return 0;
    for (size_t i = 0; i < APP_VIEW_COUNT; i++) {
        size_t n = strlen(app_views[i][0]);
        if (strncmp(view, app_views[i][0], n) == 0 && view[n] == '_' && strcmp(view + n + 1, hide->token) == 0)
            return 1;
    }
    return 0;
}

static int app_view_name(const char *name) {
    for (size_t i = 0; i < APP_VIEW_COUNT; i++)
        if (strcmp(name, app_views[i][0]) == 0) return 1;
    return 0;
}

/* Columns no app reads, view or not: a login's password hash and its
 * session cookie. Login names and capabilities stay readable. */
static int app_secret_column(const char *table, const char *column) {
    return strcmp(table, "user") == 0 &&
           (strcmp(column, "pw") == 0 || strcmp(column, "cookie") == 0 || strcmp(column, "cexpire") == 0);
}

/* Fossil's own bookkeeping, which no app has a use for (The One Place, Dec
 * 15, after Codex's review): subscribers' addresses and tokens, alerts and
 * moderation requests, purged artifacts, the admin log, concealed contact
 * text, receipt records, and the search index (ftsidx, its shadow tables and
 * ftsdocs), which can keep terms of a post shunned after it was indexed.
 * Any value read is refused; a bare count(*) isn't (see the gaps above). */
static int app_internal_table(const char *table) {
    static const char *const no[] = {"subscriber", "pending_alert", "modreq", "purgeitem", "purgeevent",
                                     "admin_log", "concealed", "rcvfrom"};
    if (strncmp(table, "fts", 3) == 0) return 1;
    for (size_t i = 0; i < sizeof no / sizeof no[0]; i++)
        if (strcmp(table, no[i]) == 0) return 1;
    return 0;
}

/* The PRAGMAs an app may run, with any argument: reading a table's or an
 * index's shape. Others change the connection (trusted_schema) or list the
 * temp schema (table_list). */
static int app_pragma(const char *name) {
    static const char *const ok[] = {"table_info", "table_xinfo", "index_list", "index_info", "index_xinfo",
                                     "foreign_key_list"};
    for (size_t i = 0; i < sizeof ok / sizeof ok[0]; i++)
        if (name != NULL && sqlite3_stricmp(name, ok[i]) == 0) return 1;
    return 0;
}

/* After setup an app's SQL may read, and nothing else: a real table that a
 * view shadows only through Stone's inner view, private, shun, the secret
 * columns, the temp schema and the raw-page tables (sqlite_dbpage, dbstat)
 * never, and no temp object made or dropped, so a view can't be taken away.
 * A refusal fails the query with SQLite's "not authorized" or "access to ...
 * is prohibited", never fewer rows. */
static int app_authorize(void *data, int action, const char *a, const char *b,
                         const char *db, const char *view) {
    const AppHide *hide = (const AppHide *)data;
    switch (action) {
    case SQLITE_READ:
        if (a == NULL) return SQLITE_OK;
        if (strcmp(a, "sqlite_dbpage") == 0 || strcmp(a, "dbstat") == 0 || strcmp(a, "sqlite_stmt") == 0)
            return SQLITE_DENY;
        if (db != NULL && strcmp(db, "temp") == 0 && strncmp(a, "sqlite_", 7) == 0) return SQLITE_DENY;
        if (db == NULL || strcmp(db, "main") != 0) return SQLITE_OK;
        if (app_internal_table(a)) return SQLITE_DENY;
        if (b != NULL && app_secret_column(a, b)) return SQLITE_DENY;
        if (strcmp(a, "private") != 0 && strcmp(a, "shun") != 0 && !app_view_name(a)) return SQLITE_OK;
        /* A table named but no column read (count(*), EXISTS): SQLite asks
         * with column "" and no view, even inside a view, so this must pass.
         * It gives a row count, never a value. */
        if (b != NULL && b[0] == '\0') return SQLITE_OK;
        return app_inner_view(hide, view) ? SQLITE_OK : SQLITE_DENY;
    case SQLITE_PRAGMA:
        return app_pragma(a) ? SQLITE_OK : SQLITE_DENY;
    case SQLITE_SELECT:
    case SQLITE_FUNCTION:
    case SQLITE_RECURSIVE:
    case SQLITE_TRANSACTION:
    case SQLITE_SAVEPOINT:
        return SQLITE_OK;
    default:
        return SQLITE_DENY;
    }
}

/* Makes the views, then sets the authorizer; -1 if any step fails, so an
 * app never reads a repository unfiltered. Only a table this repository
 * doesn't have (forumpost before its first post) gets no view; a read of it
 * then fails, as without the view. hide must outlive the connection. */
static int app_hide(sqlite3 *db, AppHide *hide) {
    unsigned char r[16];
    sqlite3_randomness(sizeof r, r);
    for (size_t i = 0; i < sizeof r; i++) snprintf(hide->token + 2 * i, 3, "%02x", r[i]);
    for (size_t i = 0; i < APP_VIEW_COUNT; i++) {
        const char *t = app_views[i][0];
        sqlite3_stmt *exists = NULL;
        int rc = sqlite3_prepare_v2(db, "SELECT 1 FROM main.sqlite_schema WHERE type='table' AND name=?1",
                                    -1, &exists, NULL);
        if (rc == SQLITE_OK) rc = sqlite3_bind_text(exists, 1, t, -1, SQLITE_STATIC);
        if (rc == SQLITE_OK) rc = sqlite3_step(exists);
        sqlite3_finalize(exists);
        if (rc == SQLITE_DONE) continue;
        if (rc != SQLITE_ROW) return -1;
        char *sql = sqlite3_mprintf(
            "CREATE TEMP VIEW \"%w_%s\" AS SELECT * FROM main.\"%w\" WHERE %s; "
            "CREATE TEMP VIEW \"%w\" AS SELECT * FROM temp.\"%w_%s\";",
            t, hide->token, t, app_views[i][1], t, t, hide->token);
        rc = sql == NULL ? SQLITE_NOMEM : sqlite3_exec(db, sql, NULL, NULL, NULL);
        sqlite3_free(sql);
        if (rc != SQLITE_OK) return -1;
    }
    return sqlite3_set_authorizer(db, app_authorize, hide) == SQLITE_OK ? 0 : -1;
}

/* Every read-only open of a repository: no write lock of its own, and a
 * bounded wait for one the embedded Fossil engine or an in-flight sync is
 * holding. For an app (app=1) also this file alone (no ATTACH) and Fossil's
 * content(), so an app's SQL means the same on every path here and on the
 * server (swk-ai's hex(content(uuid)) answered 503 when one path lacked it,
 * wasm-runtime W.25b, Dec 13). NULL when the file can't be opened. */
static sqlite3 *read_open(const char *repo_path, int app) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(repo_path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK
        || db == NULL) {
        if (db) sqlite3_close(db);
        return NULL;
    }
    sqlite3_busy_timeout(db, STONE_QUERY_BUSY_MS);
    if (app) {
        sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0);
        sqlite3_create_function(db, "content", 1, SQLITE_UTF8, NULL, shell_content, NULL, NULL);
        /* The token lives as long as the connection: SQLite frees it on close. */
        AppHide *hide = (AppHide *)sqlite3_malloc(sizeof *hide);
        /* On failure SQLite has already called the destructor on hide. */
        if (hide == NULL || sqlite3_set_clientdata(db, "stone-app-hide", hide, sqlite3_free) != SQLITE_OK) {
            sqlite3_close(db);
            return NULL;
        }
        if (app_hide(db, hide) != 0) {
            sqlite3_close(db);
            return NULL;
        }
    }
    return db;
}

/* The arguments bound by SQLite itself, so "?", "?1", ":name" mean what
 * SQLite says: a whole number as an integer, anything else as text (the
 * values Stone's earlier text splicing gave). As many arguments as the
 * query has parameters, or it fails naming both counts: SQLite would bind
 * NULL for a missing one without a word. */
static int query_bind(sqlite3_stmt *stmt, const char *const *args, int nargs, char **why) {
    int want = sqlite3_bind_parameter_count(stmt);
    if (want != nargs) {
        char what[96];
        snprintf(what, sizeof what, "the query has %d parameter%s but was given %d argument%s",
                 want, want == 1 ? "" : "s", nargs, nargs == 1 ? "" : "s");
        query_why(why, what, NULL);
        return -1;
    }
    for (int i = 0; i < nargs; i++) {
        const char *a = args[i] ? args[i] : "";
        const char *digits = (*a == '-' || *a == '+') ? a + 1 : a;
        char *end = NULL;
        errno = 0;
        long long v = strtoll(a, &end, 10);
        int whole = *digits >= '0' && *digits <= '9' && end != NULL && *end == '\0' && errno == 0;
        int rc = whole ? sqlite3_bind_int64(stmt, i + 1, v)
                       : sqlite3_bind_text(stmt, i + 1, a, -1, SQLITE_TRANSIENT);
        if (rc != SQLITE_OK) {
            query_why(why, "binding an argument", sqlite3_db_handle(stmt));
            return -1;
        }
    }
    return 0;
}

/* Copy ordinary UTF-8 bytes in runs. */
static int query_buf_append_text(char **buf, size_t *len, size_t *cap, const char *text, int n) {
    int start = 0;
    for (int i = 0; i < n; i++) {
        char escape[2] = {0x1D, 0};
        switch (text[i]) {
            case 0x1D: escape[1] = 'd'; break;
            case 0x1E: escape[1] = 'e'; break;
            case 0x1F: escape[1] = 'f'; break;
            case 0:    escape[1] = '0'; break;
            default: continue;
        }
        if (query_buf_append(buf, len, cap, text + start, i - start) ||
            query_buf_append(buf, len, cap, escape, 2)) return -1;
        start = i + 1;
    }
    return query_buf_append(buf, len, cap, text + start, n - start);
}

/* stone_fossil_query and stone_fossil_query_why return a NUL-terminated
 * stream. Raw 1F separates cells and raw 1E ends every row. NULL is empty.
 * In UTF-8 text (hex), 1D -> 1D 64, 1E -> 1D 65, 1F -> 1D 66, 00 -> 1D 30.
 * Other bytes pass through. App BLOBs use padded standard base64. */
static int query_read(const char *repo_path, const char *sql, const char *const *args, int nargs,
                      char **out_text, char **why, int app) {
    sqlite3 *db = read_open(repo_path, app);
    if (db == NULL) {
        query_why(why, "unable to open the repository", NULL);
        return -1;
    }

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK || stmt == NULL) {
        if (stmt == NULL && sqlite3_errcode(db) == SQLITE_OK) query_why(why, "no statement in the query", NULL);
        else query_why(why, "the query", db);
        sqlite3_close(db);
        return -1;
    }
    if (query_bind(stmt, args, nargs, why) != 0) {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return -1;
    }

    /* ...and only reads: a read-only connection still runs VACUUM INTO,
     * which writes a new file anywhere Stone may write (host-cache review). */
    /* EXPLAIN is refused too: its plan could name Stone's inner views. */
    if (app && (!sqlite3_stmt_readonly(stmt) || sqlite3_stmt_isexplain(stmt))) {
        query_why(why, "an app's query may only read", NULL);
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return -1;
    }

    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    if (buf == NULL) {
        query_why(why, "out of memory", NULL);
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return -1;
    }
    buf[0] = '\0';

    int rc;
    int failed = 0;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        int n = sqlite3_column_count(stmt);
        for (int i = 0; i < n; i++) {
            if (i > 0 && query_buf_append(&buf, &len, &cap, "\x1F", 1) != 0) {
                failed = 1;
                break;
            }
            /* An app's BLOB (an MBTiles tile, a blob's content) comes back as
             * base64: as text it was cut at its first zero byte. */
            if (app && sqlite3_column_type(stmt, i) == SQLITE_BLOB) {
                const unsigned char *bytes = (const unsigned char *)sqlite3_column_blob(stmt, i);
                if (query_buf_append_base64(&buf, &len, &cap, bytes, sqlite3_column_bytes(stmt, i)) != 0) {
                    failed = 1;
                    break;
                }
                continue;
            }
            const unsigned char *text = sqlite3_column_text(stmt, i);
            if (text != NULL &&
                query_buf_append_text(&buf, &len, &cap, (const char *)text, sqlite3_column_bytes(stmt, i)) != 0) {
                failed = 1;
                break;
            }
        }
        if (failed) break;
        if (query_buf_append(&buf, &len, &cap, "\x1E", 1) != 0) {
            failed = 1;
            break;
        }
    }

    if (failed) query_why(why, "out of memory", NULL);
    else if (rc != SQLITE_DONE) query_why(why, "the query", db);
    sqlite3_finalize(stmt);
    sqlite3_close(db);

    if (failed || rc != SQLITE_DONE) {
        free(buf);
        return -1;
    }

    *out_text = buf;
    return 0;
}

int stone_fossil_query(const char *repo_path, const char *sql, char **out_text) {
    if (repo_path == NULL || sql == NULL || out_text == NULL) return -1;
    *out_text = NULL;
    /* SQLite's log callback is process-wide: this read's errors would go into
     * a concurrent sync's output, from this thread, and read as the sync
     * failing (SQLITE_BUSY "in PRAGMA table_info(ticketchng)", "SQL: COMMIT"
     * on the phone, 2026-11-02). They come back to the caller as -1 instead. */
    stoneLogMuted = 1;
    int rc = query_read(repo_path, sql, NULL, 0, out_text, NULL, 0);
    stoneLogMuted = 0;
    return rc;
}

int stone_fossil_query_why(const char *repo_path, const char *sql, const char *const *args, int nargs,
                           char **out_text, char **why_text) {
    if (why_text != NULL) *why_text = NULL;
    if (repo_path == NULL || sql == NULL || out_text == NULL || (nargs > 0 && args == NULL)) return -1;
    *out_text = NULL;
    stoneLogMuted = 1;
    int rc = query_read(repo_path, sql, args, nargs, out_text, why_text, 1);
    stoneLogMuted = 0;
    return rc;
}

/* ------------------------------------------------------------------ */
/* An app's `fossil sql`, answered without Fossil's shell              */
/* ------------------------------------------------------------------ */
/*
 * Fossil's `sql` command can't run in this process more than a few times:
 * each run leaves one entry on Fossil's static db_protect stack, so about
 * the 11th panics with "too many db_protect() calls" and aborts the whole
 * app, and each run calls sqlite3_shutdown(), which crashes any other
 * thread reading at that moment (stone, forum b8f7b45dab: opening the
 * Console closed Stone; scripts/linux-crosslink-test.cr). So PluginHost
 * answers an app's sql import here instead: on a read-only connection of
 * its own, as stone_fossil_query, formatted as the shell formats
 * `.mode list`, `.mode json` and `.mode quote` (Fossil's default).
 */
static int shell_put_json_text(char **b, size_t *l, size_t *c, const char *s) {
    if (query_buf_append(b, l, c, "\"", 1)) return -1;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        char e[8];
        if (*p == '"' || *p == '\\') { e[0] = '\\'; e[1] = (char)*p; if (query_buf_append(b, l, c, e, 2)) return -1; }
        else if (*p < 0x20) {
            const char *named = *p == '\n' ? "\\n" : *p == '\r' ? "\\r" : *p == '\t' ? "\\t"
                              : *p == '\b' ? "\\b" : *p == '\f' ? "\\f" : NULL;
            if (named == NULL) { snprintf(e, sizeof e, "\\u%04x", *p); named = e; }
            if (query_buf_append(b, l, c, named, strlen(named))) return -1;
        } else if (query_buf_append(b, l, c, (const char *)p, 1)) return -1;
    }
    return query_buf_append(b, l, c, "\"", 1);
}

/* Fossil's SQL function content(NAME) for an app's reader: the artifact's
 * bytes, NULL when the name matches no artifact, one only by prefix, or a
 * phantom. NAME is a hash or a unique hash prefix of 4 or more hex digits
 * (Fossil's own also takes tag names; no app has asked for those). It is
 * done here, on the reader's own connection, since Fossil's content() needs
 * Fossil's globals (forum b8f7b45dab: the Console reads posts with it). */
int delta_output_size(const char *zDelta, int lenDelta);
int delta_apply(const char *zSrc, int lenSrc, const char *zDelta, int lenDelta, char *zOut);

static int shell_blob_bytes(sqlite3 *db, sqlite3_int64 rid, unsigned char **out, int *out_len) {
    sqlite3_stmt *q = NULL;
    int ok = 0;
    *out = NULL; *out_len = 0;
    if (sqlite3_prepare_v2(db, "SELECT content FROM blob WHERE rid=?1 AND size>=0", -1, &q, NULL) != SQLITE_OK)
        return 0;
    sqlite3_bind_int64(q, 1, rid);
    if (sqlite3_step(q) == SQLITE_ROW) {
        const unsigned char *z = (const unsigned char *)sqlite3_column_blob(q, 0);
        int n = sqlite3_column_bytes(q, 0);
        if (z != NULL && n >= 4) {
            /* Fossil's compressed form: the size, 4 bytes big-endian, then zlib. */
            uLongf size = ((uLongf)z[0] << 24) | ((uLongf)z[1] << 16) | ((uLongf)z[2] << 8) | z[3];
            /* A corrupt size must not ask for gigabytes, nor pass INT_MAX. */
            uLongf most = (uLongf)sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1);
            unsigned char *bytes = size <= most ? (unsigned char *)malloc(size + 1) : NULL;
            if (bytes != NULL && uncompress(bytes, &size, z + 4, (uLong)(n - 4)) == Z_OK) {
                bytes[size] = 0;
                *out = bytes; *out_len = (int)size; ok = 1;
            } else {
                free(bytes);
            }
        }
    }
    sqlite3_finalize(q);
    return ok;
}

static void shell_content(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    sqlite3 *db = sqlite3_context_db_handle(ctx);
    const char *name = (const char *)sqlite3_value_text(argv[0]);
    size_t n = name ? strlen(name) : 0;
    if (n < 4 || n > 64) return;
    char lower[65];
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (c >= 'A' && c <= 'F') c = (char)(c - 'A' + 'a');
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return;
        lower[i] = c;
    }
    lower[n] = 0;
    sqlite3_stmt *q = NULL;
    sqlite3_int64 rid = 0;
    if (sqlite3_prepare_v2(db, "SELECT rid FROM blob WHERE uuid>=?1 AND uuid<?1||'g' LIMIT 2", -1, &q, NULL) != SQLITE_OK)
        return;
    sqlite3_bind_text(q, 1, lower, -1, SQLITE_TRANSIENT);
    if (sqlite3_step(q) == SQLITE_ROW) {
        rid = sqlite3_column_int64(q, 0);
        if (sqlite3_step(q) == SQLITE_ROW) rid = 0;   /* ambiguous prefix */
    }
    sqlite3_finalize(q);
    if (rid == 0) return;
    /* The delta chain, newest first, down to a full artifact. */
    sqlite3_int64 *chain = NULL;
    int depth = 0, cap = 0;
    if (sqlite3_prepare_v2(db, "SELECT srcid FROM delta WHERE rid=?1", -1, &q, NULL) != SQLITE_OK) return;
    sqlite3_int64 at = rid;
    for (;;) {
        sqlite3_reset(q);
        sqlite3_bind_int64(q, 1, at);
        if (sqlite3_step(q) != SQLITE_ROW) break;
        if (depth == cap) {
            sqlite3_int64 *more = cap < 1000000 ? (sqlite3_int64 *)realloc(chain, sizeof *chain * (size_t)(cap = cap ? cap * 2 : 64)) : NULL;
            if (more == NULL) { free(chain); sqlite3_finalize(q); return; }
            chain = more;
        }
        chain[depth++] = at;
        at = sqlite3_column_int64(q, 0);
    }
    sqlite3_finalize(q);
    unsigned char *base = NULL;
    int base_len = 0;
    if (!shell_blob_bytes(db, at, &base, &base_len)) { free(chain); return; }
    while (depth > 0) {
        unsigned char *delta = NULL;
        int delta_len = 0;
        if (!shell_blob_bytes(db, chain[--depth], &delta, &delta_len)) { free(base); free(chain); return; }
        int size = delta_output_size((const char *)delta, delta_len);
        char *next = size >= 0 && size <= sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1) ? (char *)malloc((size_t)size + 1) : NULL;
        int got = next ? delta_apply((const char *)base, base_len, (const char *)delta, delta_len, next) : -1;
        free(delta);
        free(base);
        if (got < 0) { free(next); free(chain); return; }
        base = (unsigned char *)next; base_len = got;
    }
    free(chain);
    sqlite3_result_blob(ctx, base, base_len, free);
}

static int shell_put_quoted(char **b, size_t *l, size_t *c, const char *s) {
    if (query_buf_append(b, l, c, "'", 1)) return -1;
    for (const char *p = s; *p; p++) {
        if (*p == '\'' && query_buf_append(b, l, c, "'", 1)) return -1;
        if (query_buf_append(b, l, c, p, 1)) return -1;
    }
    return query_buf_append(b, l, c, "'", 1);
}

int stone_fossil_query_shell(const char *repo_path, const char *sql, const char *mode,
                             char **out_text) {
    if (repo_path == NULL || sql == NULL || mode == NULL || out_text == NULL) return -1;
    *out_text = NULL;
    int json = strcmp(mode, "json") == 0, list = strcmp(mode, "list") == 0;
    if (!json && !list && strcmp(mode, "quote") != 0) {
        *out_text = strdup("Error: Stone answers an app's sql in .mode list, json or quote only");
        return -1;
    }
    stoneLogMuted = 1;
    sqlite3 *db = read_open(repo_path, 1);
    if (db == NULL) {
        stoneLogMuted = 0;
        *out_text = strdup("Error: unable to open the repository");
        return -1;
    }
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    int failed = buf == NULL;
    if (buf) buf[0] = '\0';
    const char *next = sql;
    char *error = NULL;
    while (!failed && next && *next) {
        sqlite3_stmt *stmt = NULL;
        const char *tail = NULL;
        if (sqlite3_prepare_v2(db, next, -1, &stmt, &tail) != SQLITE_OK) {
            error = sqlite3_mprintf("Error: %s", sqlite3_errmsg(db));
            break;
        }
        next = tail;
        if (stmt == NULL) continue;   /* only whitespace or a comment was left */
        /* VACUUM INTO writes files (host-cache review); EXPLAIN could name Stone's inner views. */
        if (!sqlite3_stmt_readonly(stmt) || sqlite3_stmt_isexplain(stmt)) {
            error = sqlite3_mprintf("Error: an app's sql may only read");
            sqlite3_finalize(stmt);
            break;
        }
        int rows = 0, rc = SQLITE_DONE;
        while (!failed && (rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            int n = sqlite3_column_count(stmt);
            if (json) failed |= query_buf_append(&buf, &len, &cap, rows ? ",\n{" : "[{", rows ? 3 : 2);
            for (int i = 0; i < n && !failed; i++) {
                int type = sqlite3_column_type(stmt, i);
                const char *text = (const char *)sqlite3_column_text(stmt, i);
                char *real = NULL;   /* the shell prints REALs with %!.20g */
                if (type == SQLITE_FLOAT && !list) real = sqlite3_mprintf("%!.20g", sqlite3_column_double(stmt, i));
                if (real) text = real;
                if (text == NULL) text = "";
                if (i > 0) failed |= query_buf_append(&buf, &len, &cap, json || !list ? "," : "|", 1);
                if (json) {
                    const char *name = sqlite3_column_name(stmt, i);
                    failed |= shell_put_json_text(&buf, &len, &cap, name ? name : "");
                    failed |= query_buf_append(&buf, &len, &cap, ":", 1);
                    if (type == SQLITE_NULL) failed |= query_buf_append(&buf, &len, &cap, "null", 4);
                    else if (type == SQLITE_INTEGER || type == SQLITE_FLOAT)
                        failed |= query_buf_append(&buf, &len, &cap, text, strlen(text));
                    else failed |= shell_put_json_text(&buf, &len, &cap, text ? text : "");
                } else if (list) {
                    if (text) failed |= query_buf_append(&buf, &len, &cap, text, strlen(text));
                } else {
                    if (type == SQLITE_NULL) failed |= query_buf_append(&buf, &len, &cap, "NULL", 4);
                    else if (type == SQLITE_INTEGER || type == SQLITE_FLOAT)
                        failed |= query_buf_append(&buf, &len, &cap, text, strlen(text));
                    else failed |= shell_put_quoted(&buf, &len, &cap, text ? text : "");
                }
                sqlite3_free(real);
            }
            if (json) failed |= query_buf_append(&buf, &len, &cap, "}", 1);
            else failed |= query_buf_append(&buf, &len, &cap, "\n", 1);
            rows++;
        }
        if (!failed && rc != SQLITE_DONE) error = sqlite3_mprintf("Error: %s", sqlite3_errmsg(db));
        if (json && rows) failed |= query_buf_append(&buf, &len, &cap, "]\n", 2);
        sqlite3_finalize(stmt);
        if (error) break;
    }
    sqlite3_close(db);
    stoneLogMuted = 0;
    if (failed || error) {
        free(buf);
        *out_text = strdup(error ? error : "Error: out of memory");
        sqlite3_free(error);
        return -1;
    }
    *out_text = buf;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Cards (the console's card/NAME definitions)                         */
/* ------------------------------------------------------------------ */
/*
 * The same meaning as OCX's src/ocx/fossil/cards.cr and
 * src/ocx/commands/cards.cr (ollama check-in 973aca3f4c), checked against
 * its shared examples by scripts/linux-cards-driver.c. All JSON is read and
 * written by SQLite's own JSON functions, on an in-memory connection; each
 * repository is read on its own read-only connection, as in
 * stone_fossil_query.
 */

#define CARD_WRITTEN "%Y-%m-%dT%H:%M:%SZ"
/* The same, inside a sqlite3_mprintf format. */
#define CARD_WRITTEN_F "%%Y-%%m-%%dT%%H:%%M:%%SZ"
#define CARD_MAX_KEYS 64

/* The first column of the first row of `sql`, or NULL (no row, a NULL
 * value, or an error). Free with sqlite3_free. */
static char *card_scalar(sqlite3 *db, const char *sql) {
    sqlite3_stmt *stmt = NULL;
    char *out = NULL;
    if (sql == NULL || sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) return NULL;
    if (sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL)
        out = sqlite3_mprintf("%s", (const char *)sqlite3_column_text(stmt, 0));
    sqlite3_finalize(stmt);
    return out;
}

/* `path` of the definition when its JSON type is `type` ("text",
 * "integer", "array", "object", or "boolean" for true/false), else NULL.
 * Objects and arrays come back as JSON text. Free with sqlite3_free. */
static char *card_def(sqlite3 *w, const char *def, const char *path, const char *type) {
    sqlite3_stmt *stmt = NULL;
    char *out = NULL;
    const char *sql = "SELECT CASE WHEN ?3 = 'boolean' THEN json_type(?1, ?2) IN ('true','false')"
                      " ELSE json_type(?1, ?2) = ?3 END, json_extract(?1, ?2)";
    if (sqlite3_prepare_v2(w, sql, -1, &stmt, NULL) != SQLITE_OK) return NULL;
    sqlite3_bind_text(stmt, 1, def, -1, SQLITE_STATIC);
    sqlite3_bind_text(stmt, 2, path, -1, SQLITE_STATIC);
    sqlite3_bind_text(stmt, 3, type, -1, SQLITE_STATIC);
    if (sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 1)
        out = sqlite3_mprintf("%s", sqlite3_column_type(stmt, 1) == SQLITE_NULL
                                        ? "" : (const char *)sqlite3_column_text(stmt, 1));
    sqlite3_finalize(stmt);
    return out;
}

static int card_is_word(const char *s) {
    if (s == NULL || *s == '\0') return 0;
    for (; *s; s++) if (!((*s >= 'a' && *s <= 'z') || *s == '_')) return 0;
    return 1;
}

/* A field name -> SQL expression map, in insertion order. */
typedef struct {
    int n;
    char *key[CARD_MAX_KEYS];
    char *expr[CARD_MAX_KEYS];
} card_map;

static void card_map_set(card_map *m, const char *key, char *expr) {
    for (int i = 0; i < m->n; i++) {
        if (strcmp(m->key[i], key) == 0) {
            sqlite3_free(m->expr[i]);
            m->expr[i] = expr;
            return;
        }
    }
    if (m->n == CARD_MAX_KEYS) { sqlite3_free(expr); return; }
    m->key[m->n] = sqlite3_mprintf("%s", key);
    m->expr[m->n++] = expr;
}

static const char *card_map_get(const card_map *m, const char *key) {
    for (int i = 0; i < m->n; i++) if (strcmp(m->key[i], key) == 0) return m->expr[i];
    return NULL;
}

static void card_map_free(card_map *m) {
    for (int i = 0; i < m->n; i++) { sqlite3_free(m->key[i]); sqlite3_free(m->expr[i]); }
    m->n = 0;
}

static int card_has(char *const list[], int n, const char *key) {
    for (int i = 0; i < n; i++) if (strcmp(list[i], key) == 0) return 1;
    return 0;
}

/* One repository's matching items as a JSON array (sqlite3_free), "[]" when
 * it has none or lacks a table or column; its newest dated event goes to
 * *as_of. NULL when the repository can't be read. */
static char *card_repo_rows(const char *repo_path, const char *kind, const char *tag,
                            const char *value, const char *login, sqlite3_int64 seconds,
                            const char *now, char *const fields[], int nfields, char **as_of) {
    sqlite3 *db = read_open(repo_path, 0);
    if (db == NULL) return NULL;
    char *out = NULL;
    card_map source = {0};
    char *columns[CARD_MAX_KEYS];
    int ncolumns = 0;
    const char *table = strcmp(kind, "tickets") == 0 ? "ticket"
                      : strcmp(kind, "checkins_tagged") == 0 ? "event" : "forumpost";

    *as_of = card_scalar(db, "SELECT strftime('" CARD_WRITTEN "', max(mtime)) FROM event WHERE type IN ('ci','f','t')");
    char *project = card_scalar(db, "SELECT value FROM config WHERE name='project-name'");
    if (project == NULL) project = sqlite3_mprintf("");

    sqlite3_stmt *stmt = NULL;
    char *sql = sqlite3_mprintf("SELECT name FROM pragma_table_info(%Q)", table);
    /* A missing table has no rows here; a locked file is an error, and must
     * not read as "no items". */
    int step = SQLITE_ERROR;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        while ((step = sqlite3_step(stmt)) == SQLITE_ROW && ncolumns < CARD_MAX_KEYS)
            columns[ncolumns++] = sqlite3_mprintf("%s", (const char *)sqlite3_column_text(stmt, 0));
    }
    sqlite3_finalize(stmt);
    sqlite3_free(sql);
    if (step != SQLITE_DONE && step != SQLITE_ROW) {
        sqlite3_free(project);
        for (int i = 0; i < ncolumns; i++) sqlite3_free(columns[i]);
        sqlite3_close(db);
        sqlite3_free(*as_of);
        *as_of = NULL;
        return NULL;
    }

    int none = ncolumns == 0;
    if (!none && strcmp(kind, "tickets") == 0) {
        for (int i = 0; i < nfields && !none; i++) {
            const char *f = fields[i];
            if (!card_has(columns, ncolumns, f) && strcmp(f, "time") && strcmp(f, "hash")
                && strcmp(f, "project") && strcmp(f, "user")) none = 1;
        }
    }

    char *base = NULL, *where = NULL;
    if (!none) {
        card_map_set(&source, "project", sqlite3_mprintf("%Q", project));
        if (strcmp(kind, "posts_tagged") == 0 || strcmp(kind, "threads_active_within") == 0) {
            card_map_set(&source, "title", sqlite3_mprintf("substr(e.comment, instr(e.comment, ':') + 2)"));
            card_map_set(&source, "user", sqlite3_mprintf("e.user"));
            card_map_set(&source, "time", sqlite3_mprintf("strftime('" CARD_WRITTEN_F "', f.fmtime)"));
            card_map_set(&source, "hash", sqlite3_mprintf("b.uuid"));
            if (strcmp(kind, "posts_tagged") == 0) {
                base = sqlite3_mprintf("FROM forumpost f JOIN blob b ON b.rid=f.fpid JOIN event e ON e.objid=f.fpid "
                                       "JOIN tagxref x ON x.rid=f.fpid AND x.tagtype>0 JOIN tag t ON t.tagid=x.tagid ");
                where = sqlite3_mprintf("t.tagname=%Q AND coalesce(x.value,'')=%Q", tag, value ? value : "");
                if (login) {
                    char *more = sqlite3_mprintf("%s AND NOT EXISTS (SELECT 1 FROM forumpost later JOIN event le "
                        "ON le.objid=later.fpid WHERE later.froot=f.froot AND later.fmtime>f.fmtime AND le.user=%Q)",
                        where, login);
                    sqlite3_free(where);
                    where = more;
                }
            } else {
                base = sqlite3_mprintf("FROM forumpost f JOIN blob b ON b.rid=f.fpid JOIN event e ON e.objid=f.fpid ");
                where = sqlite3_mprintf("f.fmtime=(SELECT max(n.fmtime) FROM forumpost n WHERE n.froot=f.froot) "
                    "AND f.fmtime BETWEEN julianday(strftime('" CARD_WRITTEN_F "', %Q, '-%lld seconds')) "
                    "AND julianday(strftime('" CARD_WRITTEN_F "', %Q))", now, (long long)seconds, now);
            }
        } else if (strcmp(kind, "checkins_tagged") == 0) {
            base = sqlite3_mprintf("FROM event e JOIN blob b ON b.rid=e.objid JOIN tagxref x ON x.rid=e.objid "
                                   "AND x.tagtype>0 JOIN tag t ON t.tagid=x.tagid ");
            card_map_set(&source, "title", sqlite3_mprintf("coalesce(e.ecomment,e.comment)"));
            card_map_set(&source, "user", sqlite3_mprintf("e.user"));
            card_map_set(&source, "time", sqlite3_mprintf("strftime('" CARD_WRITTEN_F "', e.mtime)"));
            card_map_set(&source, "hash", sqlite3_mprintf("b.uuid"));
            where = sqlite3_mprintf("e.type='ci' AND t.tagname=%Q", tag);
        } else {
            base = sqlite3_mprintf("FROM ticket k ");
            card_map_set(&source, "title", sqlite3_mprintf("k.title"));
            card_map_set(&source, "user", sqlite3_mprintf("''"));
            card_map_set(&source, "time", sqlite3_mprintf("strftime('" CARD_WRITTEN_F "', k.tkt_mtime)"));
            card_map_set(&source, "hash", sqlite3_mprintf("k.tkt_uuid"));
            for (int i = 0; i < ncolumns; i++)
                if (card_is_word(columns[i])) card_map_set(&source, columns[i], sqlite3_mprintf("k.%s", columns[i]));
            where = sqlite3_mprintf("k.type=%Q AND k.status NOT IN ('Closed','Fixed','Resolved')", value ? value : "");
        }
        for (int i = 0; i < nfields; i++) if (card_map_get(&source, fields[i]) == NULL) none = 1;
    }

    if (none) {
        out = sqlite3_mprintf("[]");
    } else {
        /* shown: the fields, then project, title, time and hash, each once */
        static const char *const extra[] = {"project", "title", "time", "hash"};
        char *shown[CARD_MAX_KEYS + 4];
        int nshown = 0;
        for (int i = 0; i < nfields; i++)
            if (!card_has(shown, nshown, fields[i])) shown[nshown++] = fields[i];
        for (int i = 0; i < 4; i++)
            if (!card_has(shown, nshown, extra[i])) shown[nshown++] = (char *)extra[i];
        sqlite3_str *pairs = sqlite3_str_new(NULL);
        for (int i = 0; i < nshown; i++)
            sqlite3_str_appendf(pairs, "%s%Q, coalesce(CAST(%s AS TEXT),'')", i ? "," : "",
                                shown[i], card_map_get(&source, shown[i]));
        char *p = sqlite3_str_finish(pairs);
        char *q = sqlite3_mprintf("SELECT json_group_array(json(item)) FROM "
                                  "(SELECT json_object(%s) AS item %s WHERE %s)", p, base, where);
        out = card_scalar(db, q);
        sqlite3_free(p);
        sqlite3_free(q);
    }

    sqlite3_free(base);
    sqlite3_free(where);
    sqlite3_free(project);
    card_map_free(&source);
    for (int i = 0; i < ncolumns; i++) sqlite3_free(columns[i]);
    sqlite3_close(db);
    return out;
}

/* Run `sql` on w with up to four bound texts (NULL binds NULL). */
static int card_exec(sqlite3 *w, const char *sql, const char *a, const char *b, const char *c, const char *d) {
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(w, sql, -1, &stmt, NULL) != SQLITE_OK) return -1;
    const char *args[4] = {a, b, c, d};
    for (int i = 0; i < 4 && i < sqlite3_bind_parameter_count(stmt); i++)
        if (args[i]) sqlite3_bind_text(stmt, i + 1, args[i], -1, SQLITE_STATIC);
    int rc;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {}
    sqlite3_finalize(stmt);
    return rc == SQLITE_DONE ? 0 : -1;
}

/* Like card_exec, returning the first column of the first row. */
static char *card_value(sqlite3 *w, const char *sql, const char *a, const char *b) {
    sqlite3_stmt *stmt = NULL;
    char *out = NULL;
    if (sqlite3_prepare_v2(w, sql, -1, &stmt, NULL) != SQLITE_OK) return NULL;
    if (a && sqlite3_bind_parameter_count(stmt) >= 1) sqlite3_bind_text(stmt, 1, a, -1, SQLITE_STATIC);
    if (b && sqlite3_bind_parameter_count(stmt) >= 2) sqlite3_bind_text(stmt, 2, b, -1, SQLITE_STATIC);
    if (sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL)
        out = sqlite3_mprintf("%s", (const char *)sqlite3_column_text(stmt, 0));
    sqlite3_finalize(stmt);
    return out;
}

static int card_answer(const char *const repo_paths[], int repo_count, const char *project,
                       const char *name, const char *definition_json, const char *viewer,
                       const char *now, char **out_json);

int stone_fossil_card(const char *const repo_paths[], int repo_count, const char *project,
                      const char *name, const char *definition_json, const char *viewer,
                      const char *now, char **out_json) {
    /* As in stone_fossil_query: a card's read errors go to its caller, never
     * through Fossil's logger into a concurrent sync's output. */
    stoneLogMuted = 1;
    int rc = card_answer(repo_paths, repo_count, project, name, definition_json, viewer, now, out_json);
    stoneLogMuted = 0;
    return rc;
}

static int card_answer(const char *const repo_paths[], int repo_count, const char *project,
                       const char *name, const char *definition_json, const char *viewer,
                       const char *now, char **out_json) {
    if (repo_paths == NULL || repo_count < 0 || project == NULL || name == NULL
        || definition_json == NULL || viewer == NULL || now == NULL || out_json == NULL) return -1;
    *out_json = NULL;

    sqlite3 *w = NULL;
    if (sqlite3_open_v2(":memory:", &w, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        if (w) sqlite3_close(w);
        return -1;
    }
    int rc = -2;
    const char *def = definition_json;
    char *fields[CARD_MAX_KEYS];
    int nfields = 0;
    char *title = card_def(w, def, "$.title", "text");
    char *fields_json = card_def(w, def, "$.fields", "array");
    char *order = card_def(w, def, "$.order", "text");
    char *limit = card_def(w, def, "$.limit", "integer");
    char *say = card_def(w, def, "$.say", "text");
    char *say_none = card_def(w, def, "$.say_none", "text");
    char *posts = card_def(w, def, "$.find.posts_tagged", "text");
    char *checkins = card_def(w, def, "$.find.checkins_tagged", "text");
    char *tickets = card_def(w, def, "$.find.tickets", "object");
    char *ttype = card_def(w, def, "$.find.tickets.type", "text");
    char *topen = card_def(w, def, "$.find.tickets.open", "boolean");
    char *within = card_def(w, def, "$.find.threads_active_within", "integer");
    char *value = card_def(w, def, "$.find.value", "text");
    char *unanswered = card_def(w, def, "$.find.unanswered_by", "text");
    char *as_of = NULL, *items = NULL, *sentence = NULL;

    int kinds = (posts != NULL) + (checkins != NULL) + (tickets != NULL) + (within != NULL);
    if (title == NULL || fields_json == NULL || order == NULL || limit == NULL || say == NULL
        || say_none == NULL || kinds != 1 || (tickets && (ttype == NULL || topen == NULL)))
        goto done;

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(w, "SELECT value, type FROM json_each(?1)", -1, &stmt, NULL) != SQLITE_OK) goto done;
    sqlite3_bind_text(stmt, 1, fields_json, -1, SQLITE_STATIC);
    int bad = 0;
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        if (strcmp((const char *)sqlite3_column_text(stmt, 1), "text") != 0 || nfields == CARD_MAX_KEYS) { bad = 1; break; }
        fields[nfields++] = sqlite3_mprintf("%s", (const char *)sqlite3_column_text(stmt, 0));
    }
    sqlite3_finalize(stmt);
    if (bad) goto done;

    rc = -1;
    const char *kind = posts ? "posts_tagged" : checkins ? "checkins_tagged" : tickets ? "tickets" : "threads_active_within";
    const char *find_value = value ? (strcmp(value, "$viewer") == 0 ? viewer : value) : (tickets ? ttype : NULL);
    const char *login = unanswered ? (strcmp(unanswered, "$viewer") == 0 ? viewer : unanswered) : NULL;
    sqlite3_int64 seconds = within ? (sqlite3_int64)strtoll(within, NULL, 10) : 0;

    if (card_exec(w, "CREATE TEMP TABLE item(j TEXT)", NULL, NULL, NULL, NULL) != 0) goto done;
    for (int i = 0; i < repo_count; i++) {
        char *repo_as_of = NULL;
        char *rows = card_repo_rows(repo_paths[i], kind, posts ? posts : checkins, find_value, login,
                                    seconds, now, fields, nfields, &repo_as_of);
        if (rows == NULL) { sqlite3_free(repo_as_of); goto done; }
        int ok = card_exec(w, "INSERT INTO item SELECT value FROM json_each(?1)", rows, NULL, NULL, NULL);
        sqlite3_free(rows);
        if (repo_as_of && (as_of == NULL || strcmp(repo_as_of, as_of) > 0)) {
            sqlite3_free(as_of);
            as_of = repo_as_of;
        } else {
            sqlite3_free(repo_as_of);
        }
        if (ok != 0) goto done;
    }

    const char *dir = strcmp(order, "newest") == 0 ? "DESC" : "ASC";
    char *sel = sqlite3_mprintf("CREATE TEMP TABLE sel AS SELECT j FROM item ORDER BY "
        "json_extract(j,'$.time') %s, json_extract(j,'$.hash') %s, json_extract(j,'$.project') %s "
        "LIMIT max(%s, 0)", dir, dir, dir, limit);
    int ok = card_exec(w, sel, NULL, NULL, NULL, NULL);
    sqlite3_free(sel);
    if (ok != 0) goto done;
    char *count = card_value(w, "SELECT count(*) FROM item", NULL, NULL);
    items = card_value(w, "SELECT json_group_array(json(x)) FROM (SELECT (SELECT json_group_object(key, value) "
        "FROM json_each(s.j) WHERE key IN (SELECT value FROM json_each(?1)) OR key = 'project') AS x "
        "FROM sel s ORDER BY s.rowid)", fields_json, NULL);
    char *first = card_value(w, "SELECT j FROM sel ORDER BY rowid LIMIT 1", NULL, NULL);
    if (count == NULL || items == NULL) { sqlite3_free(count); sqlite3_free(first); goto done; }

    if (first == NULL) {
        sentence = sqlite3_mprintf("%s", say_none);
    } else {
        /* {count}, {titles} joined by "; ", and {FIELD} of the first item,
         * whose own keys win, as OCX merges them; anything else is left. */
        sqlite3_str *s = sqlite3_str_new(NULL);
        for (const char *p = say; *p; ) {
            const char *q = p + 1;
            if (*p == '{') while ((*q >= 'a' && *q <= 'z') || *q == '_') q++;
            if (*p == '{' && q > p + 1 && *q == '}') {
                char *key = sqlite3_mprintf("%.*s", (int)(q - p - 1), p + 1);
                char *path = sqlite3_mprintf("$.\"%s\"", key);
                char *v = card_value(w, "SELECT CASE WHEN json_type(?1, ?2) IS NOT NULL "
                                        "THEN CAST(json_extract(?1, ?2) AS TEXT) END", first, path);
                if (v == NULL && strcmp(key, "count") == 0) v = sqlite3_mprintf("%s", count);
                if (v == NULL && strcmp(key, "titles") == 0)
                    v = card_value(w, "SELECT coalesce(group_concat(t, '; '), '') FROM (SELECT "
                                      "coalesce(json_extract(j,'$.title'),'') AS t FROM sel ORDER BY rowid)", NULL, NULL);
                if (v) sqlite3_str_appendall(s, v);
                else sqlite3_str_append(s, p, (int)(q - p + 1));
                sqlite3_free(v);
                sqlite3_free(path);
                sqlite3_free(key);
                p = q + 1;
            } else {
                sqlite3_str_append(s, p, 1);
                p++;
            }
        }
        sentence = sqlite3_str_finish(s);
    }

    sqlite3_stmt *o = NULL;
    if (sentence && sqlite3_prepare_v2(w, "SELECT json_object('project', ?7, 'name', ?1, 'title', ?2, 'as_of', ?3, "
            "'count', CAST(?4 AS INTEGER), 'say', ?5, 'items', json(?6))", -1, &o, NULL) == SQLITE_OK) {
        sqlite3_bind_text(o, 1, name, -1, SQLITE_STATIC);
        sqlite3_bind_text(o, 2, title, -1, SQLITE_STATIC);
        if (as_of) sqlite3_bind_text(o, 3, as_of, -1, SQLITE_STATIC);
        sqlite3_bind_text(o, 4, count, -1, SQLITE_STATIC);
        sqlite3_bind_text(o, 5, sentence, -1, SQLITE_STATIC);
        sqlite3_bind_text(o, 6, items, -1, SQLITE_STATIC);
        sqlite3_bind_text(o, 7, project, -1, SQLITE_STATIC);
        if (sqlite3_step(o) == SQLITE_ROW) {
            const char *text = (const char *)sqlite3_column_text(o, 0);
            size_t len = strlen(text) + 1;
            *out_json = (char *)malloc(len);
            if (*out_json) { memcpy(*out_json, text, len); rc = 0; }
        }
    }
    sqlite3_finalize(o);
    sqlite3_free(count);
    sqlite3_free(first);

done:
    for (int i = 0; i < nfields; i++) sqlite3_free(fields[i]);
    sqlite3_free(title); sqlite3_free(fields_json); sqlite3_free(order); sqlite3_free(limit);
    sqlite3_free(say); sqlite3_free(say_none); sqlite3_free(posts); sqlite3_free(checkins);
    sqlite3_free(tickets); sqlite3_free(ttype); sqlite3_free(topen); sqlite3_free(within);
    sqlite3_free(value); sqlite3_free(unanswered); sqlite3_free(as_of); sqlite3_free(items);
    sqlite3_free(sentence);
    sqlite3_close(w);
    return rc;
}

/* ------------------------------------------------------------------ */
/* SHA3-256 of a file, for the host cache                             */
/* ------------------------------------------------------------------ */
/* FIPS 202 SHA3-256 (Keccak-f[1600], rate 136 bytes), on a context of its
 * own: Fossil's incremental SHA3 is one global context, which would need
 * the Fossil lock for the whole file and stall every Fossil command and
 * the download queue behind a large map file (host-cache review). Checked
 * against the FIPS vectors by scripts/linux-query-driver.c. */
static const uint64_t stone_keccak_rc[24] = {
    0x0000000000000001ULL, 0x0000000000008082ULL, 0x800000000000808aULL, 0x8000000080008000ULL,
    0x000000000000808bULL, 0x0000000080000001ULL, 0x8000000080008081ULL, 0x8000000000008009ULL,
    0x000000000000008aULL, 0x0000000000000088ULL, 0x0000000080008009ULL, 0x000000008000000aULL,
    0x000000008000808bULL, 0x800000000000008bULL, 0x8000000000008089ULL, 0x8000000000008003ULL,
    0x8000000000008002ULL, 0x8000000000000080ULL, 0x000000000000800aULL, 0x800000008000000aULL,
    0x8000000080008081ULL, 0x8000000000008080ULL, 0x0000000080000001ULL, 0x8000000080008008ULL,
};
static const int stone_keccak_rot[24] = { 1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44 };
static const int stone_keccak_pi[24] = { 10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1 };
#define STONE_ROTL64(x, n) (((x) << (n)) | ((x) >> (64 - (n))))

static void stone_keccakf(uint64_t st[25]) {
    uint64_t bc[5], t;
    for (int round = 0; round < 24; round++) {
        for (int i = 0; i < 5; i++) bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
        for (int i = 0; i < 5; i++) {
            t = bc[(i + 4) % 5] ^ STONE_ROTL64(bc[(i + 1) % 5], 1);
            for (int j = 0; j < 25; j += 5) st[j + i] ^= t;
        }
        t = st[1];
        for (int i = 0; i < 24; i++) {
            int j = stone_keccak_pi[i];
            bc[0] = st[j];
            st[j] = STONE_ROTL64(t, stone_keccak_rot[i]);
            t = bc[0];
        }
        for (int j = 0; j < 25; j += 5) {
            for (int i = 0; i < 5; i++) bc[i] = st[j + i];
            for (int i = 0; i < 5; i++) st[j + i] ^= (~bc[(i + 1) % 5]) & bc[(i + 2) % 5];
        }
        st[0] ^= stone_keccak_rc[round];
    }
}

int stone_fossil_sha3_file(const char *path, char out_hex[65]) {
    if (path == NULL || out_hex == NULL) return -1;
    out_hex[0] = '\0';
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    unsigned char *buffer = (unsigned char *)malloc(1 << 16);
    if (buffer == NULL) { close(fd); return -1; }
    enum { RATE = 136 };
    uint64_t st[25];
    memset(st, 0, sizeof st);
    int pt = 0, rc = 0;
    for (;;) {
        ssize_t n = read(fd, buffer, 1 << 16);
        if (n < 0) { if (errno == EINTR) continue; rc = -1; break; }
        if (n == 0) break;
        for (ssize_t k = 0; k < n; k++) {
            st[pt / 8] ^= (uint64_t)buffer[k] << (8 * (pt % 8));
            if (++pt == RATE) { stone_keccakf(st); pt = 0; }
        }
    }
    free(buffer);
    close(fd);
    if (rc != 0) return -1;
    st[pt / 8] ^= (uint64_t)0x06 << (8 * (pt % 8));
    st[(RATE - 1) / 8] ^= (uint64_t)0x80 << (8 * ((RATE - 1) % 8));
    stone_keccakf(st);
    static const char digits[] = "0123456789abcdef";
    for (int k = 0; k < 32; k++) {
        unsigned b = (unsigned)((st[k / 8] >> (8 * (k % 8))) & 0xff);
        out_hex[2 * k] = digits[b >> 4];
        out_hex[2 * k + 1] = digits[b & 15];
    }
    out_hex[64] = '\0';
    return 0;
}
