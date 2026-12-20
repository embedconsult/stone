/*
 * linux-query-driver.c -- exercises stone_fossil_query() (ticket
 * f0c612c027), the read-only bridge entry MaintainerRequestScanner now uses
 * instead of opening a .fossil file through a second, independent SQLite
 * library. Checks:
 *
 *   1. A freshly-inited repo's `ticket` table is visible (the query really
 *      runs against Fossil's own bundled SQLite, on a real .fossil file).
 *   2. Multi-column rows are separated correctly (Unit Separator 0x1F
 *      between columns) and NULL comes back as an empty field.
 *   3. Multiple rows are separated correctly (Record Separator 0x1E between
 *      rows) even when a column's own text value contains an embedded
 *      '\n' -- the reason '\n'/'\t' were rejected as delimiters in favor of
 *      0x1E/0x1F: ticket titles/comments can legitimately contain them.
 *   4. A bad query / nonexistent file returns nonzero, not a crash.
 */
#include "StoneFossil.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures = 0;

static void expect_eq_str(const char *label, const char *got, const char *want) {
    int ok = (got != NULL && want != NULL && strcmp(got, want) == 0);
    printf("%s: %s\n", ok ? "PASS" : "FAIL", label);
    if (!ok) {
        printf("   got:  %s\n", got ? got : "(null)");
        printf("   want: %s\n", want ? want : "(null)");
        failures++;
    }
}

static void expect_eq_int(const char *label, int got, int want) {
    int ok = (got == want);
    printf("%s: %s (got %d, want %d)\n", ok ? "PASS" : "FAIL", label, got, want);
    if (!ok) failures++;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <workdir>\n", argv[0]);
        return 2;
    }
    const char *workdir = argv[1];
    char repo_path[4096];
    snprintf(repo_path, sizeof(repo_path), "%s/query-test.fossil", workdir);

    {
        char *out = NULL;
        const char *init_argv[] = {"init", repo_path};
        int rc = stone_fossil_run(2, init_argv, &out);
        printf("== init -> rc=%d ==\n%s\n", rc, out ? out : "");
        free(out);
        if (rc != 0) return 1;
    }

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
        char *out = NULL;
        int rc = stone_fossil_query(repo_path, framing[i].sql, &out);
        expect_eq_int(framing[i].sql, rc, 0);
        expect_eq_str(framing[i].sql, out, framing[i].bytes);
        free(out);
    }

    /* 1. The ticket table exists on a stock init. */
    {
        char *out = NULL;
        int rc = stone_fossil_query(repo_path,
            "SELECT name FROM sqlite_master WHERE type='table' AND name='ticket'", &out);
        expect_eq_int("query ticket table exists: rc", rc, 0);
        expect_eq_str("query ticket table exists: rows", out, "ticket\x1E");
        free(out);
    }

    /* 2. Multi-column rows: Unit Separator between columns, NULL -> "". */
    {
        char *out = NULL;
        int rc = stone_fossil_query(repo_path, "SELECT 'a', NULL, 'c'", &out);
        expect_eq_int("multi-column row: rc", rc, 0);
        expect_eq_str("multi-column row: fields", out, "a\x1F" "\x1F" "c\x1E");
        free(out);
    }

    /* 3. Multiple rows, one column value containing an embedded '\n' --
     * must not be mistaken for a row boundary. */
    {
        char *out = NULL;
        int rc = stone_fossil_query(workdir[0] ? repo_path : repo_path,
            "SELECT 'line1' || char(10) || 'line2' UNION ALL SELECT 'second row'", &out);
        expect_eq_int("embedded newline: rc", rc, 0);
        expect_eq_str("embedded newline: rows", out, "line1\nline2\x1Esecond row\x1E");
        free(out);
    }

    /* 4. Bad query fails cleanly (nonzero, no crash, out_text untouched). */
    {
        char *out = (char *)0x1; /* sentinel: must be reset to NULL on failure */
        int rc = stone_fossil_query(repo_path, "SELECT * FROM no_such_table", &out);
        expect_eq_int("bad query: rc is nonzero", rc != 0, 1);
        expect_eq_int("bad query: out_text reset to NULL", out == NULL, 1);
    }

    /* 5. Nonexistent file fails cleanly. "SELECT 1" is a literal that never
     * touches the database file, so with SQLITE_OPEN_READONLY sqlite3 defers
     * opening the file until the first page read and sqlite3_open_v2()/
     * prepare_v2()/step() all silently succeed even though the file doesn't
     * exist. Query a real table instead (as the production callers do) so
     * the missing page actually forces the open to fail. The path itself
     * must be guaranteed-unique too: a fixed literal like "/nonexistent/..."
     * can collide with an unrelated leftover file on a shared host, which
     * would make this case pass for the wrong reason (or fail to catch a
     * regression). mkstemp() a real file, then remove it, so the path is
     * unique and known-absent at query time. */
    {
        char bad_path[4096];
        snprintf(bad_path, sizeof(bad_path), "%s/nonexistent-XXXXXX", workdir);
        int fd = mkstemp(bad_path);
        if (fd < 0) {
            perror("mkstemp");
            return 2;
        }
        close(fd);
        if (unlink(bad_path) != 0) {
            perror("unlink");
            return 2;
        }

        char *out = (char *)0x1;
        int rc = stone_fossil_query(bad_path,
            "SELECT name FROM sqlite_master WHERE type='table' AND name='ticket'", &out);
        expect_eq_int("bad path: rc is nonzero", rc != 0, 1);
        expect_eq_int("bad path: out_text reset to NULL", out == NULL, 1);

        /* 5b. The same, with the reason (stone_fossil_query_why). */
        char *why = (char *)0x1;
        out = (char *)0x1;
        rc = stone_fossil_query_why(bad_path,
            "SELECT name FROM sqlite_master WHERE type='table' AND name='ticket'", NULL, 0, &out, &why);
        expect_eq_int("bad path, why: rc is nonzero", rc != 0, 1);
        expect_eq_int("bad path, why: out_text NULL", out == NULL, 1);
        expect_eq_int("bad path, why: says Error:", why != NULL && strncmp(why, "Error: ", 7) == 0, 1);
        printf("      (%s)\n", why ? why : "(null)");
        free(why);
    }

    /* 6. An app's query import answers a failed query with its reason, not
     * as no rows (swk-ai tools/wasm/stone-query-error.md at f1e7a7aa84):
     * stone_fossil_query_why gives SQLite's message, and nothing on success. */
    {
        char *out = (char *)0x1, *why = (char *)0x1;
        int rc = stone_fossil_query_why(repo_path, "SELECT * FROM no_such_table", NULL, 0, &out, &why);
        expect_eq_int("why, bad query: rc is nonzero", rc != 0, 1);
        expect_eq_int("why, bad query: out_text NULL", out == NULL, 1);
        expect_eq_str("why, bad query: the reason", why, "Error: the query: no such table: no_such_table");
        free(why);

        out = (char *)0x1; why = (char *)0x1;
        rc = stone_fossil_query_why(repo_path, "  ", NULL, 0, &out, &why);
        expect_eq_int("why, no statement: rc is nonzero", rc != 0, 1);
        expect_eq_str("why, no statement: the reason", why, "Error: no statement in the query");
        free(why);

        out = NULL; why = (char *)0x1;
        rc = stone_fossil_query_why(repo_path, "SELECT 'a', NULL WHERE 0", NULL, 0, &out, &why);
        expect_eq_int("why, no rows: rc", rc, 0);
        expect_eq_str("why, no rows: rows", out, "");
        expect_eq_int("why, no rows: no reason", why == NULL, 1);
        free(out);

        out = NULL; why = (char *)0x1;
        rc = stone_fossil_query_why(repo_path, "SELECT x'00ff10', x'', x'61', x'6162', 'x'", NULL, 0, &out, &why);
        expect_eq_int("why, blobs: rc", rc, 0);
        expect_eq_str("why, blobs come back as base64", out, "AP8Q\x1F" "\x1F" "YQ==\x1F" "YWI=\x1F" "x\x1E");
        free(out);

        out = NULL; why = (char *)0x1;
        rc = stone_fossil_query_why(repo_path, "SELECT 'a', NULL, 'c'", NULL, 0, &out, &why);
        expect_eq_int("why, a row: rc", rc, 0);
        expect_eq_str("why, a row: fields", out, "a\x1F" "\x1F" "c\x1E");
        expect_eq_int("why, a row: no reason", why == NULL, 1);
        free(out);
    }

    /* 6b. An app's SQL only reads its one file (host-cache review: a
     * read-only connection still runs VACUUM INTO, writing a new file). */
    {
        char target[4096];
        snprintf(target, sizeof(target), "%s/vacuum-into.db", workdir);
        unlink(target);
        char sql[4300];
        snprintf(sql, sizeof(sql), "VACUUM INTO '%s'", target);
        char *out = NULL, *why = NULL;
        int rc = stone_fossil_query_why(repo_path, sql, NULL, 0, &out, &why);
        expect_eq_int("app query, VACUUM INTO: refused", rc != 0, 1);
        expect_eq_int("app query, VACUUM INTO: no file written", access(target, F_OK) != 0, 1);
        printf("      (%s)\n", why ? why : "(null)");
        free(why); why = NULL;
        rc = stone_fossil_query_why(repo_path, "ATTACH 'x.db' AS x", NULL, 0, &out, &why);
        expect_eq_int("app query, ATTACH: refused", rc != 0, 1);
        free(why); why = NULL;
        rc = stone_fossil_query_why(repo_path, "INSERT INTO config VALUES('x','y',0)", NULL, 0, &out, &why);
        expect_eq_int("app query, INSERT: refused", rc != 0, 1);
        free(why); why = NULL;
        rc = stone_fossil_query_shell(repo_path, sql, "list", &out);
        expect_eq_int("app fossil sql, VACUUM INTO: refused", rc != 0, 1);
        expect_eq_int("app fossil sql, VACUUM INTO: no file written", access(target, F_OK) != 0, 1);
        printf("      (%s)\n", out ? out : "(null)");
        free(out); out = NULL;
        rc = stone_fossil_query_shell(repo_path, "SELECT 1; SELECT 2", "list", &out);
        expect_eq_int("app fossil sql, reads still answer", rc, 0);
        free(out);
    }

    /* 6c. An app's arguments are bound by SQLite itself, so every parameter
     * form means what SQLite says ("?1" bound to "3" used to be spliced as
     * "31": social-badge's LIMIT fetched 31 posts instead of 3). A whole
     * number binds as an integer, anything else as text; a count that
     * differs from the query's parameters fails, naming both counts. */
    {
        struct { const char *label, *sql; const char *args[3]; int nargs; const char *want; } cases[] = {
            {"bind: bare ? in order", "SELECT ?, ?", {"3", "x"}, 2, "3\x1Fx\x1E"},
            {"bind: 3 arguments for 4 parameters refused", "SELECT typeof(?), typeof(?), typeof(?), typeof(?)",
             {"-7", "1e3", "99999999999999999999"}, 3, NULL},
            {"bind: ?1 twice", "SELECT ?1 + ?1", {"3"}, 1, "6\x1E"},
            {"bind: social-badge's LIMIT CAST(?1 AS INTEGER)",
             "SELECT v FROM (SELECT 1 AS v UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4) LIMIT CAST(?1 AS INTEGER)",
             {"3"}, 1, "1\x1E" "2\x1E" "3\x1E"},
            {"bind: :name", "SELECT :n || '!'", {"hi"}, 1, "hi!\x1E"},
            {"bind: @name and $name", "SELECT @a || $b", {"x", "y"}, 2, "xy\x1E"},
            {"bind: ? inside quotes is text", "SELECT '?1', ?", {"z"}, 1, "?1\x1Fz\x1E"},
            {"bind: text keeps quotes", "SELECT ?", {"it's"}, 1, "it's\x1E"},
        };
        for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
            char *out = NULL, *why = NULL;
            int rc = stone_fossil_query_why(repo_path, cases[i].sql, cases[i].args, cases[i].nargs, &out, &why);
            if (cases[i].want == NULL) {
                /* A count mismatch: it must fail. */
                expect_eq_int(cases[i].label, rc != 0, 1);
            } else {
                expect_eq_int(cases[i].label, rc, 0);
                expect_eq_str(cases[i].label, out, cases[i].want);
            }
            free(out); free(why);
        }

        const char *types[] = {"-7", "+7", "1e3", "99999999999999999999", ""};
        char *out = NULL, *why = NULL;
        int rc = stone_fossil_query_why(repo_path, "SELECT typeof(?), typeof(?), typeof(?), typeof(?), typeof(?)",
                                        types, 5, &out, &why);
        expect_eq_int("bind types: rc", rc, 0);
        expect_eq_str("bind types: -7 +7 integer; 1e3, too big, empty text", out,
                      "integer\x1Finteger\x1Ftext\x1Ftext\x1Ftext\x1E");
        free(out); free(why); out = NULL; why = NULL;

        const char *one[] = {"1"};
        rc = stone_fossil_query_why(repo_path, "SELECT ?, ?", one, 1, &out, &why);
        expect_eq_int("bind: too few arguments refused", rc != 0, 1);
        expect_eq_str("bind: too few names both counts", why, "Error: the query has 2 parameters but was given 1 argument");
        free(why); why = NULL;
        rc = stone_fossil_query_why(repo_path, "SELECT 1", one, 1, &out, &why);
        expect_eq_str("bind: too many names both counts", why, "Error: the query has 0 parameters but was given 1 argument");
        free(why); why = NULL;
        rc = stone_fossil_query_why(repo_path, "SELECT ?", NULL, 0, &out, &why);
        expect_eq_str("bind: none given names both counts", why, "Error: the query has 1 parameter but was given 0 arguments");
        free(why); why = NULL;

        /* Fossil's content() on an app query, as on its fossil sql. */
        rc = stone_fossil_query_why(repo_path,
            "SELECT substr(CAST(content(uuid) AS TEXT), 1, 2) FROM blob WHERE rid=(SELECT objid FROM event WHERE type='ci' LIMIT 1)",
            NULL, 0, &out, &why);
        expect_eq_int("content() on an app query: rc", rc, 0);
        expect_eq_str("content() on an app query: a check-in (its C card first)", out, "C \x1E");
        if (why) printf("      (%s)\n", why);
        free(out); free(why);
    }

    /* 7. stone_fossil_sha3_file, which the host cache checks downloads with
     * (stone run 92e392368a): FIPS 202 SHA3-256 vectors, and a file larger
     * than one 64 KiB read. */
    {
        char path[4096], hex[65];
        snprintf(path, sizeof(path), "%s/sha3-XXXXXX", workdir);
        int fd = mkstemp(path);
        if (fd < 0) { perror("mkstemp"); return 2; }
        int rc = stone_fossil_sha3_file(path, hex);
        expect_eq_int("sha3 of an empty file: rc", rc, 0);
        expect_eq_str("sha3 of an empty file", hex,
                      "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a");
        if (write(fd, "abc", 3) != 3) return 2;
        rc = stone_fossil_sha3_file(path, hex);
        expect_eq_str("sha3 of \"abc\"", hex,
                      "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532");
        /* "a" one million times, the standard long-message vector. */
        if (ftruncate(fd, 0) != 0 || lseek(fd, 0, SEEK_SET) != 0) return 2;
        char a[1000];
        memset(a, 'a', sizeof a);
        for (int i = 0; i < 1000; i++) if (write(fd, a, sizeof a) != (ssize_t)sizeof a) return 2;
        rc = stone_fossil_sha3_file(path, hex);
        expect_eq_str("sha3 of a million \"a\"", hex,
                      "5c8875ae474a3634ba4fd55ec85bffd661f32aca75c6d699d0cdcb6c115891c1");
        close(fd);
        unlink(path);
        rc = stone_fossil_sha3_file(path, hex);
        expect_eq_int("sha3 of a missing file: rc is nonzero", rc != 0, 1);
    }

    if (failures == 0) {
        printf("\nALL PASS\n");
        return 0;
    }
    printf("\n%d FAILURE(S)\n", failures);
    return 1;
}
