# Stone: known gaps

One line per gap: what it is, why it's there, and the review or post that found it. Sections follow [How we build](https://ollama.openbeagle.org/ocx-console/wiki?name=How+we+build). Every few slices, one slice pays down the oldest or riskiest line (Paying down debt).

## App read filter (ios/FossilBridge/StoneFossil.c, the "Known gaps" comment)

- References from visible rows to hidden artifacts stay readable (mlink.fid and pid, plink.pid, tagxref.srcid and value, event.ecomment, forumpost.fprev and froot). Reason: they give a rid or copied text, not the artifact; parsimony, and the app is one Jason chose to pin (The One Place, Dec 15).
- ticket and chat are readable whole, so a pending ticket edit on a --private clone can set fields an app sees. Same reason as above (The One Place, Dec 15).
- A bare count(*) or EXISTS over a real table counts hidden rows, and so can sqlite_stat1. Reason: SQLite doesn't always ask the authorizer when no column is read (The One Place, Dec 15).
- Names are matched only in Fossil's lower-case spelling. Same reason (The One Place, Dec 15).
- A filter view has no rowid of its own, and content() of a visible artifact whose delta base was shunned after the last rebuild is NULL. Same reason (The One Place, Dec 15).
- If a forum post's newest revision is hidden, the app sees the previous revision as the newest. Reason: rare on a phone clone; asked for by social-badge.
- filename is readable whole, so a file name used only on a private branch shows (a name, not content). Found by wasm-runtime's W.25d review; listed in trunk 9dc0d301f6.
- main.sqlite_schema is readable: the tables' shape, no rows. Found by wasm-runtime's W.25d review; listed in trunk 9dc0d301f6.

## Host cache (ios/Stone/Services/PluginHost.swift, enum HostCache)

- The cache's fetch checks the address as written, not the address a name resolves to, so a public name that resolves to a private address is fetched. Reason: Stone's fetch doesn't either; see the comment on allowed().
- Budgets (512 MiB a file, 16 GiB in all) aren't pinned with OCX yet. Reason: waits on the cache contract's migration (wasm-host.md). §2
- An app that re-gets a broken file starts a new download each time. Each failure is logged, but HangLog.appFault keeps one entry per key a minute and 30 a launch. Found checking for a retry loop for The One Place, Dec 19 (trunk c8425985584f). §5

## Settings and scripts (§6)

- Apps get STONE_UV_SYNC and STONE_UV_SYNC_REFUSED as environment variables (PluginHost.swift, RepoStore.swift). Reason: the uv-sync opt-in (a235d45e9f) predates the rule; it should become an explicit host-call answer. §6
- 24 committed .sh files: scripts/*.sh and ios/ci_scripts/*.sh. Reason: Xcode Cloud runs ios/ci_scripts/ci_post_clone.sh and ci_post_xcodebuild.sh by those names, so those two stay as thin callers; the rest predate the Crystal rule and should become Crystal, like scripts/linux-crosslink-test.cr. §6

## Review and proof (§3, §4)

- Paid Dec 19: 7e0ffde2f6, 7ff5e29789 and c8425985584f reached trunk reviewed only by their author (§3). wasm-runtime then reviewed all three and passed them; its findings are listed below. §3
- The Fossil source tarball is pinned by version URL only: scripts/fetch-fossil.sh checks no SHA-256 (on trunk, 2.26, and on the 2.28 branch). Found gathering pins for wasm-runtime's 2.28 review, Dec 19. §4
- The Fossil 2.28 branch (36a7a99bbb) is untested on iOS and over TLS; the Linux crosslink suite doesn't use TLS. Its own check-in says so. §4
- Stone's git mirror export hook lacks --nocgi, so after an extension page, Fossil can skip a check-in in the export (OCX dev c56631965b, Dec 14). Re-register waits on OCX after a stable week. §4
- No reproducible-build check for the iOS archive: Xcode Cloud builds Fossil from the tarball each run, and nothing compares the bytes between runs. §4

## Found in wasm-runtime's Fossil 2.28 review (Dec 19)

- An app's `fossil sql` doesn't match the shell in five cases: quote and json modes print a BLOB (x'00ff10', x'') as '' or "", and list mode passes CR and BEL raw where the shell shows ^M and ^G. These predate 2.28 (2.27's shell shows the same). wasm-runtime's probe.cr (84 cases) is the failing test. §2
- g.syncInfo.zLoginCard is copied in cgi.c and freed only by page_xfer, so a request carrying the login-card header to any other page leaks that short string at the next fossil_main. It's a leak, not stale state. §5
- Every fetch and build script takes FORCE=1 from the environment to redo its work (fetch-fossil, fetch-wamr, fetch-libressl, gen-fossil-sources, linux-build-fossil, build-libressl-ios). It should be an explicit argument. §6
- The fetch scripts call curl with --retry 3 (fetch-fossil, fetch-wamr, fetch-libressl, fetch-cacert): a retry nothing reports. §5

## Found in the Console review (The One Place, Dec 19)

- The app's own-page check (PluginView.swift, ownPage) trusts the scheme alone. That assumes WebKit never shares a custom-scheme handler between web view configurations: Apple's WKWebViewConfiguration.setURLSchemeHandler documents handlers as per configuration, and Stone registers one per app view. This hasn't been tested on a device. §4

## Found in wasm-runtime's review of 7e0ffde2f6, 7ff5e29789 and c8425985584f (Dec 19)

- 7e0ffde2f6's check-in comment says no pinned app passes -U to fossil. That's wrong: the Console's Fossil#name (src/console/fossil.cr, at 56c044c48597) passes --user to `fossil tag add|cancel`, which is the /rename crash. It failed before the change too, since Fossil refuses a second -U. Console Dev is fixing it on stone-rename. A check-in comment can't be corrected in place, so this line is the correction. §4
- The cut-short journal (StoneCache/in-flight.log) is emptied only at the next launch, so a session's lines stay until Stone restarts: about 1 MB after Media's Download all (about 2,900 gets). §6

## Found in wasm-runtime's reviews of cache-review-fixes and app-data-store (Dec 19)

- A published add killed before its "-" still reports "Stone closed before finishing it" at the next launch: the journal's add line has no digest, and added[key] lived in memory. It costs one false report and one repeat download (the next add downloads again, then finds the digest cached). Recording the digest on publish would close it. Found by wasm-runtime's review of d798ed1054, Dec 19. §5
- What apps stored in WebKit's shared default data store before app-data-store (7a6cb25605) stays on the phone, unread by any app. Deleting it is Jason's call. §5
- Each app's own data store (WKWebsiteDataStore(forIdentifier:), app-data-store) isn't removed when the app is unpinned, so its browser storage stays on the phone. §5

## Build tests (Dec 19)

- RealSyncTests (ios/StoneTests/RealSyncTests.swift) clone https://ollama.openbeagle.org/stone-media live from Xcode Cloud, so a network or server fault fails Test - iOS. How it shows: the test fails at its setup clone (cloneTestRepo) with Fossil's "SSL: cannot connect to host ollama.openbeagle.org:443 (Connection reset by peer)" or another "cannot connect" line, then "server returned an error - clone aborted". That's before the test's own check runs. A real sync fault fails at the test's own assertions instead ("a real sync did not succeed", "a refused connection …"). First seen Dec 19 at about 5:04 PM on trunk c60ccb6275 (GitHub 0e76e50d1f): one reset during a busy minute on the server; the other real-sync test passed. If it recurs on the next build, The One Place sends OCX dev the time window. §5
- Test - iOS can fail before any test runs when Xcode Cloud's simulator can't start Stone. How it shows: the check ends as "action_required" with 2 errors and 0 test failures: "Failed to install or launch the test runner … Simulator device failed to launch org.beagleboard.stone. The system shell probably crashed." First seen Dec 24 at 12:29 AM on trunk 627c153c2a (GitHub 2458dad63a). The same app code had passed Test - iOS on its branch at 12:10 AM (bbdfca03aa), and Archive passed. Nothing was rerun; that build's tests count as not shown until a later trunk Test passes. If it recurs, look for a launch-time fault before blaming the simulator. §5

## App runs (Dec 24)

- PluginHost.run looks up the kept-module key (the release SHA-256) by the app's name, separately from the module bytes it is handed. Every caller today passes PluginHost.module(app) bytes, which are checked against that same SHA-256, and a size check guards reuse. But a future caller passing other bytes under an app's name would rely on the size check alone. When run() is next touched, take the key from the same place as the bytes. Found by The One Place in review of wasm-load-once 5360aa988d. §5
