#ifndef STONE_FOSSIL_H
#define STONE_FOSSIL_H

/*
 * StoneFossil — the one and only bridge between the Swift app and the
 * vendored Fossil C core.
 *
 * Design contract (kept deliberately tiny to prevent coupling):
 *   - All entry points run Fossil's own `fossil_main()`, which fully resets
 *     global state on every call (it does `memset(&g,0,sizeof(g))`), so each
 *     invocation is independent.
 *   - Every call into Fossil is serialized behind one internal lock, because
 *     Fossil uses process-global state. stone_fossil_query is not: it opens
 *     its own read-only connection and may run on any thread, alongside
 *     Fossil and other queries. That is safe because the vendored SQLite is
 *     built multi-threaded (SQLITE_THREADSAFE=2); with 0 it crashed.
 */

#ifdef __cplusplus
extern "C" {
#endif

/* Pair on one thread. Calls on that thread can enter recursively. */
void stone_fossil_hold(void);
void stone_fossil_release(void);
/* Owned copies (free both), NULL when absent. since is Unix time. */
void stone_fossil_current(char **verb, char **repo, double *since);

/*
 * Run an arbitrary Fossil command in-process (e.g. "clone", "init", "sync").
 *
 *   argv  : the command and its arguments, WITHOUT a leading "fossil"
 *           (e.g. {"sync", "https://example.com/repo", "-R", "/path.fossil"}).
 *   out_text : on return, receives a newly malloc()'d, NUL-terminated string
 *              containing captured stdout+stderr. Caller must free() it.
 *              May be NULL if the caller does not want the output.
 *
 * Returns 0 on success, non-zero on failure.
 */
int stone_fossil_run(int argc, const char *const argv[], char **out_text);

/*
 * stone_fossil_run, with this run's own stall limit: a sync, pull, push,
 * clone or configuration command whose connection moves no data for
 * idle_seconds is ended, and its output gets a line starting
 * "Stone ended this sync:" (forum bf03cfb54e). stone_fossil_run uses the
 * default of 60 s (idle_seconds <= 0). Verify This Build passes 3.
 */
int stone_fossil_run_idle(int argc, const char *const argv[], char **out_text,
                          int idle_seconds);

/*
 * Set the user identity Fossil uses to attribute clone/commit/sync operations.
 * Overrides the built-in default ("stone"). Pass a non-empty, NUL-terminated
 * name. Safe to call at any time; takes effect on the next Fossil invocation.
 */
void stone_fossil_set_user(const char *user);

/*
 * Point Fossil/OpenSSL at a CA certificate bundle (PEM) for verifying https
 * remotes. iOS has no OpenSSL-readable trust store, so the app passes the path
 * to its bundled cacert.pem. Fossil checks the SSL_CERT_FILE environment
 * variable first, so this simply sets it. Takes effect on the next call.
 */
void stone_fossil_set_ca_file(const char *path);

/*
 * Tell Fossil where to keep its global configuration database (~/.fossil).
 * On iOS the system sets HOME to the app's sandbox container root, which is
 * read-only, so Fossil's home-directory resolution fails ("home directory
 * must be writeable"). Fossil checks FOSSIL_HOME first, so the app passes a
 * writable directory (its Application Support dir) and this sets it. Pass a
 * non-empty, NUL-terminated path. Takes effect on the next call.
 */
void stone_fossil_set_home(const char *path);

/*
 * Start an in-process HTTP server bound to 127.0.0.1 on an OS-assigned port,
 * serving the given .fossil repository's web UI with full local access.
 *
 *   repo_path : absolute path to a .fossil repository file.
 *   out_port  : receives the chosen TCP port on success.
 *
 * The server runs on a background thread; each connection is handled on its
 * own short-lived thread so an idle/slow socket can't block others, while the
 * underlying Fossil work stays serialized internally.
 * Returns 0 on success, non-zero on failure.
 */
int stone_fossil_server_start(const char *repo_path, int *out_port);

/*
 * Retarget the already-running server at a different repository, without
 * restarting the socket (the port stays the same). Because each request is
 * served by a fresh `fossil http <repo>` invocation, switching repos is just a
 * matter of swapping the path the next request will use.
 *
 *   repo_path : absolute path to a .fossil repository file.
 *
 * Returns 0 on success, non-zero if no server is running or on failure.
 */
int stone_fossil_server_set_repo(const char *repo_path);

/* Stop the running server, if any. Safe to call when none is running. */
void stone_fossil_server_stop(void);

/*
 * Run a read-only SQL query against a Fossil repository's underlying SQLite
 * file, using Fossil's own bundled SQLite -- the exact same library instance
 * `fossil_main()` uses internally, never a second, independent one. (Ticket
 * f0c612c027: a caller that opened the .fossil file itself through a
 * different SQLite library -- e.g. iOS's system libsqlite3 -- put two
 * SQLite implementations' authorizer/protection state in the same process,
 * which made Fossil's own post-sync `DELETE FROM unsent` fail with
 * SQLITE_AUTH.)
 *
 *   repo_path : absolute path to the .fossil (SQLite) file to query.
 *   sql       : a single SELECT/PRAGMA statement. Caller-controlled only
 *               (never end-user input) -- no parameter binding is offered.
 *   out_text  : on success, a newly malloc()'d NUL-terminated string, with
 *               raw 1F between cells and raw 1E after every row (hex).
 *               UTF-8 text escapes 1D -> 1D 64, 1E -> 1D 65, 1F -> 1D 66,
 *               00 -> 1D 30. Other bytes pass through. NULL is empty.
 *               One empty cell gives 1E, no rows gives "". Caller frees it.
 *
 * Returns 0 on success (the query ran, however many rows it returned),
 * non-zero if the database could not be opened read-only or the statement
 * failed to prepare/step.
 */
int stone_fossil_query(const char *repo_path, const char *sql, char **out_text);

/*
 * stone_fossil_query with the same framing and escapes for an app's SQL:
 * one read-only statement on that
 * file alone (no ATTACH, no VACUUM INTO or other writes), a BLOB column as
 * padded standard base64 (wasm-host.md's binary values), saying why it failed: on failure (-1) *why_text gets
 * a malloc'd "Error: ..." line with SQLite's own message, such as
 * "Error: the query: no such table: x", for the caller to free(); on
 * success it is NULL. An app's query import answers with it
 * ({"error": ...}), so a failed query isn't read as no rows (swk-ai
 * tools/wasm/stone-query-error.md at f1e7a7aa84). args (nargs of them)
 * are bound by SQLite to the query's parameters (?, ?NNN, :name, @name,
 * $name): a whole number as an integer, anything else as text. A count
 * that differs from the query's parameters fails, naming both counts.
 * Fossil's content() is available, as in stone_fossil_query_shell.
 * Both app reads leave out private artifacts (forum posts awaiting
 * moderation) and shunned ones, and refuse any value read from the private
 * and shun tables, or from an artifact table past Stone's view of it.
 */
int stone_fossil_query_why(const char *repo_path, const char *sql, const char *const *args, int nargs,
                           char **out_text, char **why_text);

/*
 * An app's `fossil sql`, answered without running Fossil's shell (forum
 * b8f7b45dab: Fossil's sql command aborts the app after about ten runs in
 * process). Runs each statement in `sql` on a read-only connection of its
 * own, as stone_fossil_query, and formats the rows as the SQLite shell's
 * mode `mode` does: "list", "json" or "quote" (Fossil sql's default).
 * Returns 0 with the output in *out_text, or -1 with an "Error: ..." line
 * there. Either way the caller free()s *out_text.
 */
int stone_fossil_query_shell(const char *repo_path, const char *sql, const char *mode,
                             char **out_text);

/*
 * Answer one console card: the JSON of a card/NAME wiki page, read across
 * every clone named, as OCX's `card` tool answers it (ollama, "Console
 * plan", "Cards: data, not code"; scripts/linux-cards-driver.c checks it
 * against OCX's shared examples). Like stone_fossil_query, it opens each
 * repository read-only on its own connection, outside the Fossil lock.
 *
 *   repo_paths, repo_count : the .fossil files to read, each item tagged
 *                            with its repository's project-name.
 *   project         : the project-name of the clone holding the page, echoed
 *                     in the answer.
 *   name            : the card's name after card/, echoed in the answer.
 *   definition_json : the page's text.
 *   viewer          : the login that "$viewer" stands for.
 *   now             : the clock for time spans, RFC 3339 (UTC "Z").
 *   out_json        : on success, a malloc()'d JSON object {project, name,
 *                     title, as_of, count, say, items}; caller must free() it.
 *
 * A missing table or column gives zero items, not an error. Returns 0 on
 * success, -2 when the definition isn't a card (not exactly one find, or a
 * key missing or of the wrong type), and -1 when a repository can't be read
 * or a query fails.
 */
int stone_fossil_card(const char *const repo_paths[], int repo_count, const char *project,
                      const char *name, const char *definition_json, const char *viewer,
                      const char *now, char **out_json);

/*
 * Open a server that never answers, for Verify This Build's stalled-sync
 * check (forum bf03cfb54e): a loopback socket that listens and never
 * accepts, so a sync's request is taken and no reply ever comes. Sets
 * *out_port and returns the socket, which the caller close()s, or -1.
 */
int stone_fossil_silent_listener(int *out_port);

/*
 * The SHA3-256 of the file at `path`, as 64 lowercase hex digits and a NUL
 * in out_hex: how the host cache (ocx_host_v1 `cache`) checks a download
 * against the sha3 a media record names before keeping it. Its own SHA3
 * (FIPS 202), so it takes no lock. Returns 0, or -1 if the file can't be
 * read.
 */
int stone_fossil_sha3_file(const char *path, char out_hex[65]);

#ifdef __cplusplus
}
#endif

#endif /* STONE_FOSSIL_H */
