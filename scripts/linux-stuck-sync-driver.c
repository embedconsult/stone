/*
 * linux-stuck-sync-driver.c -- a sync whose server never answers must end
 * (stone, forum bf03cfb54e: syncs spun for hours after the phone changed
 * networks, and the Hang Log showed nothing).
 *
 * The "server" is stone_fossil_silent_listener(), as Verify This Build
 * uses: a listening socket that never accepts: the kernel
 * completes the connection, takes Fossil's request into its buffer, and no
 * reply ever comes, so Fossil's recv() waits with no data -- the same wait
 * as a connection left behind by a network change.
 *
 * Passes when the sync, given a 3 s stall limit, ends within 10 s,
 * completes no round-trip, and its output carries the bridge's
 * "Stone ended this sync:" line.
 * alarm() fails the test instead of letting it hang.
 */
#include "StoneFossil.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <workdir>\n", argv[0]);
        return 2;
    }
    alarm(30);

    char repo[1024];
    snprintf(repo, sizeof(repo), "%s/stuck-client.fossil", argv[1]);
    char *out = NULL;
    const char *init[] = {"init", repo};
    if (stone_fossil_run(2, init, &out) != 0) { printf("init failed:\n%s\n", out); return 1; }
    free(out); out = NULL;

    int port = 0;
    if (stone_fossil_silent_listener(&port) < 0) {
        perror("silent server");
        return 1;
    }
    char url[128];
    snprintf(url, sizeof(url), "http://stone:x@127.0.0.1:%d/", port);

    time_t started = time(NULL);
    const char *sync[] = {"sync", url, "-R", repo};
    int rc = stone_fossil_run_idle(4, sync, &out, 3);
    long took = (long)(time(NULL) - started);
    printf("== sync against a silent server -> rc=%d after %ld s ==\n%s\n", rc, took,
           out ? out : "(no output)");

    /* Fossil exits 0 from a sync whose server never replied; its output
     * says "Round-trips: 0", which RepoStore reads as a failure. */
    int ok = took <= 10 && out && strstr(out, "Stone ended this sync:")
             && (strstr(out, " for 3 s") || strstr(out, " for 4 s"))
             && strstr(out, "Round-trips: 0");
    free(out);
    printf(ok ? "PASS: a sync with no data ended and said why.\n"
              : "FAIL: the sync did not end as a reported stall.\n");
    return ok ? 0 : 1;
}
