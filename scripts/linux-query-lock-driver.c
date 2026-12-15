/*
 * linux-query-lock-driver.c -- runs stone_fossil_query on four threads while
 * the main thread keeps writing with Fossil itself, the way the app reads a
 * clone while a sync commits to it. Before the fix, a read landing in a COMMIT
 * failed at once, and SQLite's process-wide log put its error in the writer's
 * output, so a sync that worked was shown as failed on the phone:
 *   SQLITE_BUSY(5): database is locked in "PRAGMA table_info(ticketchng)"
 *   SQL: COMMIT
 * Exits nonzero if a write fails, if any write's output holds an SQLITE_
 * error, if a card answers wrong, or if a read fails before waiting out the
 * busy timeout (the bug above). With GAP_MS > 0, a pause between writes as
 * between a sync's round trips, any failed read fails the run. With no gap,
 * back-to-back writes can starve a reader past the timeout on a loaded host
 * (Dec 14: none of ~9,600 reads failed with 50 ms gaps; 3 to 6 of ~45 did
 * back to back, at the same load of 8 to 9), so such a read may fail, but
 * only after waiting it out. Each failure is printed with its wait, its
 * error and the host's load. Half the reads are a card (stone_fossil_card),
 * which must find the one check-in tagged card-probe every time.
 * Usage: linux-query-lock-driver <scratch-repo.fossil> <seconds> [GAP_MS].
 * It adds tags to the repository, so give it a copy.
 */
#include "StoneFossil.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* StoneFossil.c's STONE_QUERY_BUSY_MS: how long a read waits out a write. */
#define STONE_QUERY_BUSY_MS_FOR_TEST 2000

static const char *repo;
static volatile int stop = 0;
static long reads = 0, failed_reads = 0, cards = 0, failed_cards = 0;
/* Failures that didn't wait out the busy timeout (the bug this driver is
 * for), and cards that answered wrong. */
static long fast_failures = 0;
/* Longest wait of a read or card that succeeded, and of a write, in ms. */
static long longest_ok_ms = 0, longest_write_ms = 0;
static pthread_mutex_t report_lock = PTHREAD_MUTEX_INITIALIZER;

static const char *card_def =
    "{\"title\":\"Probe\",\"find\":{\"checkins_tagged\":\"card-probe\"},"
    "\"fields\":[\"title\",\"hash\"],\"order\":\"newest\",\"limit\":10,"
    "\"say\":\"{count}\",\"say_none\":\"none\"}";

static long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000L + t.tv_nsec / 1000000L;
}

/* The 1-minute load average, as /proc/loadavg gives it. */
static double load_now(void) {
    double load = -1;
    FILE *f = fopen("/proc/loadavg", "r");
    if (f) { if (fscanf(f, "%lf", &load) != 1) load = -1; fclose(f); }
    return load;
}

static void longest(long *slot, long ms) {
    long seen = __atomic_load_n(slot, __ATOMIC_RELAXED);
    while (ms > seen && !__atomic_compare_exchange_n(slot, &seen, ms, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

/* Every failure is kept: what failed, how long it waited, SQLite's (or the
 * card's) answer, and the host's load then. Printed after the run, since
 * stone_fossil_run captures this process's output while Fossil runs. */
static char reports[16384];
static void report(const char *what, long waited, const char *why) {
    if (waited < STONE_QUERY_BUSY_MS_FOR_TEST) __atomic_add_fetch(&fast_failures, 1, __ATOMIC_RELAXED);
    char line[512];
    snprintf(line, sizeof line, "FAILED %s after %ld ms (busy timeout %d ms), load %.2f: %.300s\n", what, waited,
             STONE_QUERY_BUSY_MS_FOR_TEST, load_now(), why && *why ? why : "(no message)");
    pthread_mutex_lock(&report_lock);
    if (strlen(reports) + strlen(line) < sizeof reports) strcat(reports, line); /* whole lines only */
    pthread_mutex_unlock(&report_lock);
}

static void *reader(void *unused) {
    (void)unused;
    while (!stop) {
        char *out = NULL, *why = NULL;
        long start = now_ms();
        int rc = stone_fossil_query_why(repo, "PRAGMA table_info(ticketchng)", NULL, 0, &out, &why);
        long waited = now_ms() - start;
        if (rc != 0) {
            __atomic_add_fetch(&failed_reads, 1, __ATOMIC_RELAXED);
            report("read", waited, why);
        } else longest(&longest_ok_ms, waited);
        free(out);
        free(why);
        out = NULL;
        const char *repos[] = {repo};
        start = now_ms();
        rc = stone_fossil_card(repos, 1, "probe", "probe", card_def, "stone", "2030-01-01T00:00:00Z", &out);
        waited = now_ms() - start;
        if (rc != 0 || out == NULL || strstr(out, "\"count\":1,") == NULL) {
            __atomic_add_fetch(&failed_cards, 1, __ATOMIC_RELAXED);
            /* An answer that isn't the one card-probe check-in is wrong at any wait. */
            if (rc == 0) __atomic_add_fetch(&fast_failures, 1, __ATOMIC_RELAXED);
            report(rc == 0 ? "card (wrong answer)" : "card", waited, out);
        } else longest(&longest_ok_ms, waited);
        free(out);
        __atomic_add_fetch(&cards, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&reads, 1, __ATOMIC_RELAXED);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc != 3 && argc != 4) {
        fprintf(stderr, "usage: %s REPO SECONDS [GAP_MS]\n", argv[0]);
        return 2;
    }
    repo = argv[1];
    /* A pause between writes, as a sync has between round trips (0: none). */
    long gap_ms = argc == 4 ? atol(argv[3]) : 0;
    time_t end = time(NULL) + atoi(argv[2]);
    const char *probe[] = {"tag", "add", "--raw", "card-probe", "trunk", "-R", repo};
    char *probe_out = NULL;
    if (stone_fossil_run(7, probe, &probe_out) != 0) {
        fprintf(stderr, "could not tag card-probe: %s\n", probe_out ? probe_out : "");
        return 1;
    }
    free(probe_out);
    pthread_t threads[4];
    for (int i = 0; i < 4; i++) pthread_create(&threads[i], NULL, reader, NULL);

    long writes = 0, failed_writes = 0, leaked = 0;
    char *sample = NULL;
    while (time(NULL) < end) {
        char name[64];
        snprintf(name, sizeof name, "lock-%ld", writes);
        const char *args[] = {"tag", "add", "--raw", name, "trunk", "-R", repo};
        char *out = NULL;
        long start = now_ms();
        if (stone_fossil_run(7, args, &out) != 0) failed_writes++;
        longest(&longest_write_ms, now_ms() - start);
        if (out != NULL && strstr(out, "SQLITE_") != NULL) {
            leaked++;
            if (sample == NULL) sample = strdup(out);
        }
        free(out);
        writes++;
        if (gap_ms > 0) usleep((useconds_t)gap_ms * 1000);
    }
    stop = 1;
    for (int i = 0; i < 4; i++) pthread_join(threads[i], NULL);

    printf("writes=%ld failed=%ld with_sqlite_error=%ld reads=%ld failed=%ld cards=%ld failed=%ld"
           " longest_ok_wait=%ldms longest_write=%ldms load=%.2f\n",
           writes, failed_writes, leaked, reads, failed_reads, cards, failed_cards,
           longest_ok_ms, longest_write_ms, load_now());
    fputs(reports, stdout);
    if (sample != NULL) printf("first such output:\n%s\n", sample);
    free(sample);
    /* With a gap between writes (as between a sync's round trips) every read
     * must succeed. Back to back, writes can starve a reader past the busy
     * timeout; such a read may fail, but only after waiting it out. */
    int starved_ok = gap_ms == 0 && fast_failures == 0;
    printf("fast_failures=%ld (a read that failed before %d ms)\n", fast_failures, STONE_QUERY_BUSY_MS_FOR_TEST);
    return (failed_writes || leaked || writes == 0 || fast_failures
            || ((failed_reads || failed_cards) && !starved_ok)) ? 1 : 0;
}
