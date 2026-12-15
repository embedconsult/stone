# Builds the StoneFossil.c bridge the iOS app embeds against a native Linux
# build of the vendored Fossil core (same source tree, same -Dexit=stone_exit
# embedding flags), then runs its C drivers. Run from the clone root after
# scripts/gen-fossil-sources.sh:
#   crystal run scripts/linux-crosslink-test.cr
# Exit 0 and a last line "linux-crosslink-test: PASS" only when every step
# passed. Each driver's comments say why its step is there:
#
#   linux-crosslink-test-driver.c      ticket 3a4b6c6bb8 (SIGABRT in
#     manifest_crosslink_begin on a session's second sync): begin() and
#     db_force_rollback() without the paired end(), as any fossil_fatal()
#     mid-crosslink leaves it, then ordinary invocations afterward.
#   linux-crosslink-realsync-driver.c  the real `sync` against a loopback
#     server in another process, once with a wrong password, twice right.
#   linux-ticket-cache-driver.c        ticket 11018cb484: the per-process
#     ticket-field cache across two repositories with different schemas.
#   linux-query-driver.c               stone_fossil_query (ticket f0c612c027)
#     and the app query's binding and content().
#   linux-mainmenu-driver.c            each repository's pages show its own
#     main menu (forum 405152d5b2).
#   linux-cards-driver.c               stone_fossil_card against OCX's
#     examples in scripts/card-examples, before and after `fossil rebuild`.
#   linux-query-stress-driver.c, linux-query-lock-driver.c   reads on other
#     threads while Fossil runs and writes.
#   linux-stuck-sync-driver.c          a sync with no data from its server
#     ends and says why (forum bf03cfb54e).
#   linux-app-sql-driver.c             an app's fossil sql is answered as
#     Fossil's shell answers it, without the shell (forum b8f7b45dab).
require "digest/md5"
require "file_utils"

SRC    = "vendor/fossil-src-2.26"
BRIDGE = "ios/FossilBridge"
WORK   = File.expand_path("build/linux-crosslink-test")
OBJ    = "#{WORK}/obj"
LIB    = "#{WORK}/libfossil_linux.a"
# The standalone CLI gen-fossil-sources.sh's make leaves: one-shot setup
# commands that exit normally need no embedding.
FOSSIL = File.expand_path("#{SRC}/fossil")
CC     = "clang"
# Fossil's CLI wants a user; this sandbox has none (StoneFossil.c seeds one
# for embedded calls, the CLI doesn't).
ENV["USER"] = "stone"

abort "Generated sources missing: run scripts/gen-fossil-sources.sh first." unless
  File.exists?("#{SRC}/bld/page_index.h") && File.exists?("#{SRC}/autoconfig.h")
abort "scripts/fossil-inprocess.patch isn't applied to #{SRC}: run scripts/gen-fossil-sources.sh." unless
  File.read("#{SRC}/src/cgi.c").includes?("STONE:")

# Flag groups as in src/main.mk.
SQLITE = %w(-DNDEBUG=1 -DSQLITE_DQS=0 -DSQLITE_THREADSAFE=2 -DSQLITE_DEFAULT_MEMSTATUS=0
  -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS -DSQLITE_OMIT_DECLTYPE
  -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_PROGRESS_CALLBACK -DSQLITE_OMIT_SHARED_CACHE
  -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_MAX_EXPR_DEPTH=0 -DSQLITE_ENABLE_LOCKING_STYLE=0
  -DSQLITE_DEFAULT_FILE_FORMAT=4 -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_EXPLAIN_COMMENTS
  -DSQLITE_ENABLE_FTS4 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_STMTVTAB
  -DSQLITE_HAVE_ZLIB -DSQLITE_ENABLE_DBPAGE_VTAB -DSQLITE_TRUSTED_SCHEMA=0 -DHAVE_USLEEP)
SHELL = SQLITE + %w(-Dmain=sqlite3_shell -DSQLITE_SHELL_IS_UTF8=1 -DSQLITE_OMIT_LOAD_EXTENSION=1
  -DUSE_SYSTEM_SQLITE=0 -DSQLITE_SHELL_DBNAME_PROC=sqlcmd_get_dbname -DSQLITE_SHELL_INIT_PROC=sqlcmd_init_proc)
PIKCHR = %w(-DPIKCHR_TOKEN_LIMIT=10000)
# -Dexit=stone_exit: Fossil's per-request exit() becomes the bridge's
# longjmp, the flag the iOS build uses, so this tests the real embedding.
FOSSIL_FLAGS = %w(-DFOSSIL_ENABLE_JSON -DFOSSIL_DYNAMIC_BUILD=1 -DHAVE_AUTOCONFIG_H -Dexit=stone_exit)
COMMON       = %w(-g -Os -fno-common -w) + ["#{SRC}", "#{SRC}/src", "#{SRC}/extsrc", "#{SRC}/bld", BRIDGE].map { |d| "-I#{d}" }
LIBS         = %w(-lz -ldl -lpthread -lm)

def run!(cmd, args, input : String? = nil, chdir : String? = nil, quiet = false)
  status = Process.run(cmd, args, input: IO::Memory.new(input || ""),
    output: quiet ? IO::Memory.new : STDOUT, error: STDERR, chdir: chdir)
  abort "failed: #{cmd} #{args.join(" ")}" unless status.success?
end

# Output of a command that must succeed (Fossil's sql answers, a driver's print).
def read!(cmd, args, input : String? = nil)
  buf = IO::Memory.new
  status = Process.run(cmd, args, input: IO::Memory.new(input || ""), output: buf, error: STDERR)
  abort "failed: #{cmd} #{args.join(" ")}" unless status.success?
  buf.to_s
end

def compile(src, obj, flags)
  run!(CC, COMMON + flags + ["-c", src, "-o", obj])
end

def driver(name, exe)
  compile("scripts/#{name}.c", "#{OBJ}/#{name}.o", FOSSIL_FLAGS)
  run!(CC, ["-o", "#{WORK}/#{exe}", "#{OBJ}/#{name}.o", LIB] + LIBS)
  "#{WORK}/#{exe}"
end

def section(text)
  puts
  puts text
end

FileUtils.rm_rf(WORK)
Dir.mkdir_p(OBJ)

puts "Compiling Fossil core for Linux (patched, ~1 min)..."
compile("#{SRC}/extsrc/sqlite3.c", "#{OBJ}/sqlite3.o", SQLITE)
compile("#{SRC}/extsrc/shell.c", "#{OBJ}/shell.o", SHELL)
compile("#{SRC}/extsrc/pikchr.c", "#{OBJ}/pikchr.o", PIKCHR)
{"extsrc/cson_amalgamation.c" => "cson", "extsrc/linenoise.c" => "linenoise",
 "src/th.c" => "th", "src/th_lang.c" => "th_lang", "src/th_tcl.c" => "th_tcl"}.each do |src, name|
  compile("#{SRC}/#{src}", "#{OBJ}/#{name}.o", FOSSIL_FLAGS)
end
Dir.glob("#{SRC}/bld/*_.c").sort.each do |f|
  base = File.basename(f, ".c")
  compile(f, "#{OBJ}/#{base}.o", FOSSIL_FLAGS + (base == "main_" ? ["-Dmain=fossil_cli_main"] : [] of String))
end
compile("#{BRIDGE}/StoneFossil.c", "#{OBJ}/StoneFossil.o", FOSSIL_FLAGS)
run!("ar", ["rcs", LIB] + Dir.glob("#{OBJ}/*.o").sort)

puts "Linking the drivers..."
crosslink = driver("linux-crosslink-test-driver", "crosslink-test")
realsync = driver("linux-crosslink-realsync-driver", "crosslink-realsync-test")
server = driver("linux-crosslink-server-helper", "crosslink-server-helper")
ticket_cache = driver("linux-ticket-cache-driver", "ticket-cache-test")
query = driver("linux-query-driver", "query-test")
stress = driver("linux-query-stress-driver", "query-stress-test")
lock = driver("linux-query-lock-driver", "query-lock-test")
mainmenu = driver("linux-mainmenu-driver", "mainmenu-test")
cards = driver("linux-cards-driver", "cards-test")
stuck = driver("linux-stuck-sync-driver", "stuck-sync-test")
app_sql = driver("linux-app-sql-driver", "app-sql-test")

puts "Running mechanism-level reproduction..."
Dir.mkdir_p("#{WORK}/run")
run!(crosslink, ["#{WORK}/run"])

section "Running ticket-field-cache reproduction (ticket 11018cb484)..."
# repoA gets a custom ticket schema (a real "complexity" column) and one
# ticket using it; repoB keeps the stock schema and receives that same
# ticket artifact, so the driver reads one artifact under two schemas.
tk = "#{WORK}/run-tkcache"
Dir.mkdir_p(tk)
repo_a, repo_b = "#{tk}/repoA.fossil", "#{tk}/repoB.fossil"
run!(FOSSIL, ["init", repo_a], quiet: true)
run!(FOSSIL, ["sql", "-R", repo_a], input: <<-SQL)
  REPLACE INTO config(name,value,mtime) VALUES('ticket-table',
  'CREATE TABLE ticket(
    tkt_id INTEGER PRIMARY KEY, tkt_uuid TEXT UNIQUE, tkt_mtime DATE, tkt_ctime DATE,
    type TEXT, status TEXT, subsystem TEXT, priority TEXT, severity TEXT, foundin TEXT,
    private_contact TEXT, resolution TEXT, title TEXT, comment TEXT, complexity TEXT
  );
  CREATE TABLE ticketchng(
    tkt_id INTEGER REFERENCES ticket, tkt_rid INTEGER REFERENCES blob, tkt_mtime DATE,
    tkt_user TEXT, login TEXT, username TEXT, mimetype TEXT, icomment TEXT
  );
  CREATE INDEX ticketchng_idx1 ON ticketchng(tkt_id, tkt_mtime);
  ', strftime('%s','now'));
  SQL
run!(FOSSIL, ["rebuild", repo_a], quiet: true)
run!(FOSSIL, ["ticket", "add", "complexity", "medium", "title", "Repo A ticket",
              "type", "task", "status", "open", "-R", repo_a], quiet: true)
uuid = read!(FOSSIL, ["sql", "-R", repo_a], "SELECT uuid FROM blob WHERE rid=(SELECT max(rid) FROM blob);").strip.delete('\'')
tag = read!(FOSSIL, ["sql", "-R", repo_a], "SELECT tagname FROM tag WHERE tagname LIKE 'tkt-%' ORDER BY tagid DESC LIMIT 1;").strip.delete('\'')
run!(FOSSIL, ["init", repo_b], quiet: true)
run!(FOSSIL, ["sql", "-R", repo_b], input: <<-SQL)
  ATTACH '#{repo_a}' AS a;
  INSERT INTO blob(rcvid, size, uuid, content)
    SELECT rcvid, size, uuid, content FROM a.blob WHERE uuid='#{uuid}';
  INSERT OR IGNORE INTO tag(tagname) SELECT tagname FROM a.tag WHERE tagname='#{tag}';
  INSERT INTO tagxref(tagid, tagtype, srcid, origid, value, mtime, rid)
    SELECT (SELECT tagid FROM tag WHERE tagname='#{tag}'),
           x.tagtype, x.srcid, x.origid, x.value, x.mtime,
           (SELECT rid FROM blob WHERE uuid='#{uuid}')
    FROM a.tagxref x JOIN a.tag t ON t.tagid=x.tagid
    WHERE t.tagname='#{tag}' AND x.rid=(SELECT rid FROM a.blob WHERE uuid='#{uuid}');
  DETACH a;
  SQL
run!(ticket_cache, [repo_a, repo_b])

section "Running stone_fossil_query reproduction (ticket f0c612c027)..."
Dir.mkdir_p("#{WORK}/run-query")
run!(query, ["#{WORK}/run-query"])

section "Running main-menu check (forum 405152d5b2): each repository its own menu..."
Dir.mkdir_p("#{WORK}/run-mainmenu")
run!(mainmenu, ["#{WORK}/run-mainmenu"])

section "Running stone_fossil_card against OCX's card examples..."
# Each example's build.sh is OCX's, copied unchanged, and runs `fossil` from
# PATH: here the generated 2.26 CLI, the version the app embeds. build.sh
# opens a checkout, which Fossil refuses inside this one, so the examples
# are built outside it. Answers must not change after a rebuild.
cards_run = File.tempname("stone-cards")
Dir.mkdir_p(cards_run)
begin
  Dir.glob("scripts/card-examples/*/").sort.each do |example|
    built = "#{cards_run}/#{File.basename(example)}"
    Dir.mkdir_p(built)
    status = Process.run("sh", ["#{example}build.sh", built], output: STDOUT, error: STDERR,
      env: {"PATH" => "#{File.dirname(FOSSIL)}:#{ENV["PATH"]}"})
    abort "failed: #{example}build.sh" unless status.success?
    run!(cards, [example, built])
    Dir.glob("#{built}/*.fossil").each { |repo| run!(FOSSIL, ["rebuild", "-R", repo], quiet: true) }
    run!(cards, [example, built])
  end
ensure
  FileUtils.rm_rf(cards_run)
end

section "Running real-command (sync) reproduction..."
rs = "#{WORK}/run-realsync"
Dir.mkdir_p(rs)
server_repo = "#{rs}/server.fossil"
run!(FOSSIL, ["init", server_repo], quiet: true)
# "stone" is the admin init makes; give it a known password.
run!(FOSSIL, ["user", "password", "stone", "correcthorse", "-R", server_repo])
# The server must be another process: StoneFossil.c's one non-recursive lock
# deadlocks a client syncing against a server in its own process (see
# linux-crosslink-server-helper.c).
port_reader, port_writer = IO.pipe
helper = Process.new(server, [server_repo], output: port_writer, error: STDERR)
port_writer.close
begin
  port = port_reader.gets.try(&.strip) || ""
  abort "ERROR: the server helper never printed a port." if port.empty?
  puts "server helper (pid #{helper.pid}) listening on 127.0.0.1:#{port}"
  run!(realsync, [rs, port])
ensure
  helper.terminate rescue nil
  helper.wait rescue nil
end

# Queries on other threads while Fossil runs: crashed with SQLITE_THREADSAFE=0.
puts "Concurrency: stone_fossil_query on 4 threads alongside Fossil for 5 s..."
run!(stress, [server_repo, "5"])
puts "PASS: concurrent queries and Fossil runs, no crash."

# Queries while Fossil writes: a read landing in a COMMIT failed at once, and
# its error went into the writing command's output, where it read as a failed
# sync. With 50 ms between writes, as between a sync's round trips, every read
# must succeed. Back to back, writes can starve a reader past the 2 s busy
# timeout on a loaded host (Dec 14: 3 to 6 of ~45 reads at load 8 to 9, none
# with the gap): such a read may fail, but only after waiting it out. The
# driver prints each failure with its wait, its error and the load.
{"50" => "50 ms apart, as a sync's round trips", "0" => "back to back"}.each do |gap, how|
  puts "Concurrency: stone_fossil_query and stone_fossil_card on 4 threads alongside Fossil writing #{how} for 5 s..."
  FileUtils.cp(server_repo, "#{WORK}/query-lock.fossil")
  run!(lock, ["#{WORK}/query-lock.fossil", "5", gap])
end
puts "PASS: reads wait out writes, and no read's error reaches the writer's output."

section "Stalled sync (forum bf03cfb54e): a sync with no data from its server ends and says why..."
Dir.mkdir_p("#{WORK}/run-stuck")
run!(stuck, ["#{WORK}/run-stuck"])

section "App sql (forum b8f7b45dab): an app's fossil sql is answered without Fossil's shell, and never ends Stone..."
failed = false
# What a command prints, whatever its exit status.
def output(cmd, args)
  buf = IO::Memory.new
  Process.run(cmd, args, output: buf, error: IO::Memory.new)
  buf.to_s
end
def same(label, want, got) : Bool
  return true if want == got
  puts "DIFFERS #{label}", "--- Fossil's shell:", want.lines.first(20).join("\n"), "--- Stone:", got.lines.first(20).join("\n")
  false
end
repo = "#{WORK}/app-sql.fossil"
run!(FOSSIL, ["init", repo], quiet: true)
queries = ["SELECT value FROM config WHERE name='project-code';",
           "SELECT login, cap, uid FROM user ORDER BY uid;",
           "SELECT 1 AS n, 2.5 AS x, NULL AS nul, 'it''s \"q\"' AS t, 'two\nlines' AS nl;",
           "SELECT name FROM config WHERE 0;",
           "SELECT 1 AS a; SELECT 'b' AS b;",
           "SELECT 2461377.6228750240098 AS mtime, -0.1 AS small;"]
%w(list json quote).each do |mode|
  queries.each do |sql|
    failed = true unless same("in .mode #{mode} for: #{sql}",
      read!(FOSSIL, ["sql", "-R", repo, ".mode #{mode}", sql]), read!(app_sql, ["print", repo, mode, sql]))
  end
end
# content() through delta chains: five commits of a growing file.
crepo = "#{WORK}/content.fossil"
run!(FOSSIL, ["init", crepo], quiet: true)
co = "#{WORK}/co"
Dir.mkdir_p(co)
run!(FOSSIL, ["open", "--nested", crepo], chdir: co, quiet: true)
(1..5).each do |i|
  File.write("#{co}/f.txt", (1..i * 400).join("\n") + "\n")
  Process.run(FOSSIL, ["add", "f.txt"], chdir: co) if i == 1
  run!(FOSSIL, ["commit", "-m", "change #{i}", "--no-warnings"], chdir: co, quiet: true)
end
if read!(FOSSIL, ["sql", "-R", crepo, "SELECT count(*) FROM delta;"]).strip == "0"
  puts "DIFFERS: the content test repository has no deltas"
  failed = true
end
["SELECT uuid, CAST(content(uuid) AS TEXT) FROM blob ORDER BY rid;",
 "SELECT CAST(content(substr(uuid,1,12)) AS TEXT) FROM blob ORDER BY rid;"].each do |sql|
  failed = true unless same("for: #{sql}", read!(FOSSIL, ["sql", "-R", crepo, ".mode json", sql]),
    read!(app_sql, ["print", crepo, "json", sql]))
end
unless read!(app_sql, ["print", crepo, "json", "SELECT content('ffffffffffffffff') IS NULL AS none;"]).strip == %([{"none":1}])
  puts "DIFFERS: content() of an unknown name must be NULL"
  failed = true
end
unless output(app_sql, ["print", repo, "json", "SELECT nosuch FROM nowhere;"]).lines.any?(&.starts_with?("Error: "))
  puts "DIFFERS: a bad query must answer with an Error: line"
  failed = true
end
unless output(app_sql, ["print", repo, "list", "ATTACH '#{repo}' AS other; SELECT 1;"]).lines.any?(&.starts_with?("Error: "))
  puts "DIFFERS: an app's sql must not ATTACH other files"
  failed = true
end
puts "PASS: answers match Fossil's shell in .mode list, json and quote." unless failed

section "Apps don't read private or shunned artifacts (stone a5a1b65c55)..."
# Four forum posts: one shown; its edit, shunned after the last rebuild (so
# still in blob); one awaiting moderation (Fossil makes it private); and one
# shunned before the rebuild, which drops it. test-content-put needs a checkout.
frepo = "#{WORK}/forum-hide.fossil"
fco = "#{WORK}/forum-co"
File.delete(frepo) if File.exists?(frepo)
FileUtils.rm_rf(fco)
Dir.mkdir_p(fco)
run!(FOSSIL, ["init", frepo], quiet: true)
run!(FOSSIL, ["open", "--nested", frepo], chdir: fco, quiet: true)
forum_post = ->(title : String, text : String, prev : String?) do
  body = String.build do |b|
    b << "D 2026-12-15T12:00:00\n" << "H " << title.gsub(" ", "\\s") << "\n" << "N text/x-markdown\n"
    b << "P " << prev << "\n" if prev
    b << "U alice\n" << "W " << text.bytesize << "\n" << text << "\n"
  end
  card = body + "Z #{Digest::MD5.hexdigest(body)}\n"
  file = "#{WORK}/forum-card.txt"
  File.write(file, card)
  run!(FOSSIL, ["test-content-put", file], chdir: fco, quiet: true)
  read!(FOSSIL, ["sql", "-R", frepo, "SELECT uuid FROM blob ORDER BY rid DESC LIMIT 1;"]).strip.strip("'")
end
shown = forum_post.call("Shown", "A post.", nil)
edit = forum_post.call("Shown", "A post, edited.", shown)
pending = forum_post.call("Pending", "Awaiting moderation.", nil)
shunned = forum_post.call("Shunned", "Shunned post.", nil)
run!(FOSSIL, ["sql", "-R", frepo, "INSERT INTO private(rid) SELECT rid FROM blob WHERE uuid='#{pending}'; " \
                                  "INSERT INTO shun(uuid, mtime) VALUES('#{shunned}', 0);"], quiet: true)
run!(FOSSIL, ["rebuild", frepo], quiet: true)
if read!(FOSSIL, ["sql", "-R", frepo, "SELECT count(*) FROM forumpost;"]).strip != "3"
  # rebuild drops a shunned artifact's blob; the pending one must stay.
  puts "DIFFERS: the test repository needs 3 forum posts, has " +
       read!(FOSSIL, ["sql", "-R", frepo, "SELECT count(*) FROM forumpost;"]).strip
  failed = true
end
# A shunned artifact that's still in blob: one shunned after the last rebuild.
run!(FOSSIL, ["sql", "-R", frepo, "INSERT INTO shun(uuid, mtime) VALUES('#{edit}', 0);"], quiet: true)
hidden = "('#{pending}', '#{edit}')"
# The hidden posts' rids, read by Stone's own (unfiltered) reader, so the
# checks below don't take them from a view that already leaves them out.
hidden_rids = output(app_sql, ["own", frepo, "SELECT group_concat(rid) FROM blob WHERE uuid IN #{hidden};"]).strip
unless hidden_rids.split(',').size == 2
  puts "DIFFERS: the test repository must hold both hidden posts, has rids #{hidden_rids.inspect}"
  failed = true
end
{"SELECT count(*) FROM forumpost;"                                                     => "1",
 "SELECT count(*) FROM event WHERE type='f';"                                         => "1",
 "SELECT count(*) FROM blob WHERE uuid IN #{hidden};"                                 => "0",
 "SELECT count(*) FROM blob WHERE uuid='#{shown}';"                                   => "1",
 "SELECT content('#{pending}') IS NULL, content('#{edit}') IS NULL, content('#{shown}') IS NULL;" => "1|1|0",
 "SELECT count(*) FROM forumpost WHERE fpid IN (#{hidden_rids});"                     => "0",
 "SELECT count(*) FROM event WHERE objid IN (#{hidden_rids});"                        => "0",
 "SELECT count(*) FROM blob WHERE rid IN (#{hidden_rids});"                           => "0",
 "WITH current AS (SELECT fpid FROM forumpost) SELECT count(*) FROM current;"         => "1",
 "SELECT count(*) FROM pragma_table_info('blob');"                                    => "5"}.each do |sql, want|
  got = output(app_sql, ["query", frepo, sql]).strip
  unless got == want
    puts "DIFFERS: an app's query #{sql} gave #{got.inspect}, not #{want.inspect}"
    failed = true
  end
  shell = output(app_sql, ["print", frepo, "list", sql]).strip
  unless shell == want
    puts "DIFFERS: an app's fossil sql #{sql} gave #{shell.inspect}, not #{want.inspect}"
    failed = true
  end
end
# Any value read past a view is refused; a bare count(*) isn't (it reads
# no value, and SQLite can't tell it from a view's own). A refusal must be
# the authorizer's (or the read-only check's), not some other error.
def refused?(text : String) : Bool
  text.lines.any? { |l| l.starts_with?("Error: ") && (l.includes?("prohibited") || l.includes?("not authorized") || l.includes?("may only read")) }
end
["SELECT uuid FROM main.blob;", "SELECT rid FROM private;", "SELECT uuid FROM shun;",
 "SELECT fpid FROM main.forumpost;", "SELECT rowid FROM main.mlink;", "DROP VIEW temp.blob;",
 "CREATE TEMP VIEW x AS SELECT 1;",
 # Codex's review of 403ea324f2: a CTE named like Stone's view, and raw pages.
 "WITH blob AS (SELECT * FROM main.blob) SELECT uuid FROM blob;",
 "WITH forumpost AS (SELECT * FROM main.forumpost) SELECT fpid FROM forumpost;",
 "SELECT data FROM sqlite_dbpage WHERE pgno=2;", "SELECT name FROM dbstat;",
 "SELECT sql FROM temp.sqlite_schema;", "SELECT name FROM pragma_table_list;", "PRAGMA table_list;",
 "PRAGMA trusted_schema=1;", "EXPLAIN SELECT uuid FROM blob;", "EXPLAIN QUERY PLAN SELECT uuid FROM blob;"].each do |sql|
  got = output(app_sql, ["query", frepo, sql])
  unless refused?(got)
    puts "DIFFERS: an app's query #{sql} must be refused, gave #{got.strip.lines.first?.inspect}"
    failed = true
  end
  shell = output(app_sql, ["print", frepo, "list", "#{sql} SELECT count(*) FROM blob;"])
  unless refused?(shell)
    puts "DIFFERS: an app's fossil sql #{sql} must be refused, gave #{shell.strip.lines.first?.inspect}"
    failed = true
  end
end
unless (own = output(app_sql, ["own", frepo, "SELECT count(*) FROM forumpost;"]).strip) == "3"
  puts "DIFFERS: Stone's own read must see all 3 forum posts, saw #{own.inspect}"
  failed = true
end
puts "PASS: apps don't see private or shunned artifacts; Stone's own reads do." unless failed

section "Apps don't read password hashes, login cookies or secret config rows..."
run!(FOSSIL, ["sql", "-R", frepo, "UPDATE user SET pw='hash-of-secret', cookie='cookie-secret', cexpire=1; " \
  "INSERT OR REPLACE INTO config(name, value) VALUES('last-sync-pw', 'pw1'), ('parent-project-pw', 'pw2'), " \
  "('sync-pw:https://example.com', 'pw3'), ('captcha-secret', 's1'), ('captcha-secret-2', 's2'); " \
  "CREATE TABLE IF NOT EXISTS subscriber(subscriberId INTEGER PRIMARY KEY, semail TEXT, subscriberCode BLOB); " \
  "INSERT INTO subscriber(semail, subscriberCode) VALUES('a@example.com', x'00'); " \
  "CREATE TABLE IF NOT EXISTS ftsdocs(rowid INTEGER PRIMARY KEY, label TEXT);"], quiet: true)
secrets_before = failed
secret_rows = "('last-sync-pw', 'parent-project-pw', 'sync-pw:https://example.com', 'captcha-secret', 'captcha-secret-2')"
{"SELECT count(*) > 0 FROM user WHERE login <> '' AND cap IS NOT NULL;"    => "1",
 "SELECT count(*) FROM config WHERE name IN #{secret_rows};"               => "0",
 "SELECT count(*) FROM config WHERE value IN ('pw1','pw2','pw3','s1','s2');" => "0",
 "SELECT length(value) FROM config WHERE name='project-code';"             => "40"}.each do |sql, want|
  {"query" => "query", "fossil sql" => "print"}.each do |path, mode|
    got = (mode == "query" ? output(app_sql, ["query", frepo, sql]) : output(app_sql, ["print", frepo, "list", sql])).strip
    unless got == want
      puts "DIFFERS: an app's #{path} #{sql} gave #{got.inspect}, not #{want.inspect}"
      failed = true
    end
  end
end
["SELECT pw FROM user;", "SELECT cookie FROM user;", "SELECT cexpire FROM user;", "SELECT * FROM user;",
 "SELECT login FROM user WHERE pw <> '';", "SELECT value FROM main.config;",
 "WITH config AS (SELECT * FROM main.config) SELECT name, value FROM config;",
 "WITH user AS (SELECT * FROM main.user) SELECT pw FROM user;",
 # Fossil's bookkeeping, refused whole (The One Place, Dec 15).
 "SELECT semail FROM subscriber;", "SELECT label FROM ftsdocs;", "SELECT rcvid FROM rcvfrom;",
 "SELECT * FROM concealed;", "SELECT sql FROM sqlite_stmt;"].each do |sql|
  got = output(app_sql, ["query", frepo, sql])
  shell = output(app_sql, ["print", frepo, "list", sql])
  unless refused?(got) && refused?(shell)
    puts "DIFFERS: an app's #{sql} must be refused, gave #{got.strip.inspect} / #{shell.strip.inspect}"
    failed = true
  end
end
own_secrets = output(app_sql, ["own", frepo, "SELECT (SELECT count(*) FROM config WHERE name IN #{secret_rows}) || ',' || (SELECT pw FROM user LIMIT 1);"]).strip
unless own_secrets == "5,hash-of-secret"
  puts "DIFFERS: Stone's own read must still see all 5 secret rows and the hash, saw #{own_secrets.inspect}"
  failed = true
end
puts "PASS: apps don't see secrets; login names, capabilities and other config rows stay readable." if failed == secrets_before && !failed
File.write("#{WORK}/post.md", "# Post\n\nA [link](https://example.com) and **bold** text.\n")
failed = true unless Process.run(app_sql, ["markdown", repo, "#{WORK}/post.md", "200"], output: STDOUT, error: STDERR).success?
run!(app_sql, ["stress", repo, "5"])

puts
puts failed ? "linux-crosslink-test: FAIL" : "linux-crosslink-test: PASS"
exit failed ? 1 : 0
