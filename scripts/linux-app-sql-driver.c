/*
 * linux-app-sql-driver.c -- an app's `fossil sql` must not end Stone (stone,
 * forum b8f7b45dab: opening the Console closed the app).
 *
 * Fossil's own sql command, run in process as PluginHost.fossil ran the
 * Console's imports, aborts after about ten runs ("too many db_protect()
 * calls") and crashes readers on other threads (its sqlite3_shutdown()).
 * Stone now answers an app's sql with stone_fossil_query_shell.
 *
 *   driver print REPO MODE SQL     prints stone_fossil_query_shell's answer,
 *                                  for linux-crosslink-test.cr to compare with
 *                                  the Fossil CLI's
 *   driver query REPO SQL          stone_fossil_query_why's rows (an app's
 *                                  console_host.query), or its Error: line
 *   driver own REPO SQL            stone_fossil_query's rows (Stone's own read)
 *   driver markdown REPO FILE N  Fossil's markdown render of FILE, N times
 *   driver stress REPO SECONDS     the Console's two imports in a loop
 *                                  while 4 threads read the repository
 */
#include "StoneFossil.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const char *repo;
static volatile int stop_ = 0;
static long reads = 0, failed_reads = 0;

static void *reader(void *a) {
    (void)a;
    while (!stop_) {
        char *out = NULL;
        if (stone_fossil_query(repo, "SELECT count(*) FROM blob", &out) != 0)
            __sync_fetch_and_add(&failed_reads, 1);
        __sync_fetch_and_add(&reads, 1);
        free(out);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc == 5 && !strcmp(argv[1], "print")) {
        char *out = NULL;
        int rc = stone_fossil_query_shell(argv[2], argv[4], argv[3], &out);
        fputs(out ? out : "", stdout);
        free(out);
        return rc == 0 ? 0 : 1;
    }
    if (argc == 4 && (!strcmp(argv[1], "query") || !strcmp(argv[1], "own"))) {
        /* An app's console_host.query (query), or Stone's own read (own),
         * rows as lines of fields split by "|". */
        char *out = NULL, *why = NULL;
        int rc = !strcmp(argv[1], "query") ? stone_fossil_query_why(argv[2], argv[3], NULL, 0, &out, &why)
                                           : stone_fossil_query(argv[2], argv[3], &out);
        for (char *p = out; p && *p; p++) putchar(*p == '\x1E' ? '\n' : *p == '\x1F' ? '|' : *p);
        if (why) puts(why);
        free(out);
        free(why);
        return rc == 0 ? 0 : 1;
    }
    if (argc == 5 && !strcmp(argv[1], "markdown")) {
        /* The Console's other import with input: Fossil's markdown render of
         * a file, in process, N times; each must render and none may abort. */
        int n = atoi(argv[4]), good = 0;
        for (int i = 0; i < n; i++) {
            char *args[] = {"test-markdown-render", "--safe", argv[3], "-R", argv[2], NULL};
            char *out = NULL;
            int rc = stone_fossil_run(5, args, &out);
            if (rc == 0 && out && strstr(out, "<a href=")) good++;
            else if (i == 0) fprintf(stderr, "rc %d: %.300s\n", rc, out ? out : "");
            free(out);
        }
        printf("%d of %d markdown renders in process answered\n", good, n);
        return good == n ? 0 : 1;
    }
    if (argc != 4 || strcmp(argv[1], "stress") != 0) {
        fprintf(stderr, "usage: %s print REPO MODE SQL | markdown REPO FILE N | stress REPO SECONDS\n", argv[0]);
        return 2;
    }
    repo = argv[2];
    /* Check the app reply before the driver's printable separator conversion. */
    const struct { const char *sql, *bytes; } framing[] = {
        {"SELECT 'a'||char(31)||'b', 'c'||char(30)||'d'", "a\x1D" "fb\x1F" "c\x1D" "ed\x1E"},
        {"SELECT CAST(x'410042' AS TEXT)", "A\x1D" "0B\x1E"},
        {"SELECT char(29)", "\x1D" "d\x1E"},
        {"SELECT ''", "\x1E"},
        {"SELECT NULL", "\x1E"},
        /* An empty one-cell row between others (wasm-runtime). */
        {"SELECT 'x' UNION ALL SELECT '' UNION ALL SELECT 'y'", "x\x1E\x1Ey\x1E"},
    };
    for (size_t i = 0; i < sizeof framing / sizeof framing[0]; i++) {
        char *out = NULL, *why = NULL;
        int rc = stone_fossil_query_why(repo, framing[i].sql, NULL, 0, &out, &why);
        int ok = rc == 0 && !why && out && !strcmp(out, framing[i].bytes);
        if (!ok) fprintf(stderr, "FAIL: %s: %s\n", framing[i].sql, why ? why : "unexpected query bytes");
        free(out);
        free(why);
        if (!ok) return 1;
    }
    pthread_t t[4];
    for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, reader, NULL);
    time_t end = time(NULL) + atoi(argv[3]);
    long runs = 0, bad = 0;
    while (time(NULL) < end) {
        char *out = NULL;
        if (stone_fossil_query_shell(repo, "SELECT value FROM config WHERE name='project-code';", "json", &out) != 0
            || !strstr(out, "\"value\"")) bad++;
        free(out); out = NULL;
        if (stone_fossil_query_shell(repo, "SELECT cap FROM user WHERE login='stone';", "list", &out) != 0
            || strlen(out) < 2) bad++;
        free(out);
        runs++;
        /* Fossil commands still run alongside, as a sync would. */
        if (runs % 50 == 0) {
            const char *info[] = {"info", "-R", repo};
            char *o = NULL;
            stone_fossil_run(3, info, &o);
            free(o);
        }
    }
    stop_ = 1;
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    printf("%ld rounds of the Console's two sql imports (%ld wrong), %ld reads alongside (%ld failed)\n",
           runs, bad, reads, failed_reads);
    if (bad == 0 && failed_reads == 0 && runs > 20) {
        printf("PASS: Stone is still running, and every answer read the repository.\n");
        return 0;
    }
    printf("FAIL\n");
    return 1;
}
