# Steam Cloud Fetch

`tools/cloudfetch.swift` builds to `build/native/noitaforge-cloudfetch` through
`tools/build_setup_gui.sh` (compile_if_changed, like the other native tools). It
lists and fetches the Steam Cloud files for an appid through Steam's web
remote-storage pages. It exists for one class of file the macOS Steam client
refuses to sync: the legacy AutoCloud uploads from the owner's Windows install,
800+ files named like `Nolla_Games_Noita/save00/player.xml` under a folder
column of "WinAppDataLocalLow", across slots save00 and save03 and friends.
Native Swift, single file, no Python, built to be embeddable in the app later.

## Why: the platform gate

Noita's Steam Cloud config (developer-side, in Steamworks) defines a Windows
sync path and no macOS path, so the macOS client never syncs the native
install's saves, and the Windows-era uploads are platform-gated on download:
the client logs "Skipping download ... to our platform" and the RemoteStorage
API does not surface those files at all (FileExists/FileRead come back empty).
See docs/DEVELOPMENT.md, Steam integration, and ROADMAP item 5. The web pages,
though, are not platform-gated: the same account cookie lists and downloads
them fine, so this tool goes through the web.

## The 2026-12-12 live probe

A live probe (2026-12-12, Steam client running, the read-only cloud probe verb,
`tools/noitaforge.sh cloud probe`) confirmed the gate is enforced at the API
level: both the save00 and the save3 names taken from the client's local cache
probe exists=0 through the client API, while the nf-* names (NoitaForge's own
sync) probe exists=1 with sizes matching the web page. So the client API cannot
retrieve the legacy files, and the web-fetch path is the only retrieval route.
The client's local cache stays useful as a name record, which is what
`list --offline` reads.

## Endpoints

- Listing page: `https://store.steampowered.com/account/remotestorageapp?appid=<appid>&index=<N>`,
  server-rendered HTML. The tool appends `l=english` to pin the layout. The
  first page carries no index; pagination follows the anchor whose text is
  "next >>" (or "next &gt;&gt;"), and the crawl stops on a missing anchor, a
  repeated page URL, or the 1000-page safety cap.
- Rows: `<table class="accountTable">` tbody tr with five td cells: [0] folder
  (display only, never part of the remote name), [1] the full remote name
  verbatim, [2] size ("108 B", "8.89 MB"), [3] date, [4] the Download anchor.
- Dates come in two shapes: "6 Aug, 2020 @ 11:49pm" and "16 Oct @ 1:49pm" (the
  second omits the year; the tool reads that as the current year and rolls it
  back one year when that would land in the future).
- Sizes are display-rounded ("8.89 MB" is plus or minus about 5 KB), so every
  size comparison (the skip check, the post-download verification) carries a
  rounding epsilon. Byte sizes are exact.
- Downloads are plain GETs of the href (`cdn.steamusercontent.com/filedownload/<id>`)
  with the session cookie. The web path is not platform-gated.
- Auth: a single `steamLoginSecure` cookie authenticates store.steampowered.com.

The page is not XHTML (unquoted attributes, `<br>`, `class= "accountTable"`
with a space after the equals), so parsing is a tolerant regex scanner (the
same house precedent as the lenient fallback in the wak model layer), never
NSXMLParser.

## Offline: the client's local cloud cache

The Steam client keeps a local record of every cloud name it knows for an app,
per account: `~/Library/Application Support/Steam/userdata/<steamid>/<appid>/remotecache.vdf`.
On this machine that is 231 KB for appid 881100: 798 legacy names plus 65 nf-*
names plus nm-files. `list --offline` parses it with a tolerant scanner and
prints names only, no sizes/dates/links: no cookie, no network. The nf-* and
nm-files names are NoitaForge's own sync names and are dropped unless
`--include-nf` is given. `list` without `--offline` falls back to the cache
automatically when no session is stored, clearly labeled. `--vdf <path>`
overrides discovery; when several Steam accounts have a cache for the app, the
tool refuses to guess and lists the candidates instead. The cache is a name
record, not a retrieval path: per the probe above, the client API will not
serve those names.

## Cookie and Keychain security model

- The tool never sees a Steam password.
- The only credential is the `steamLoginSecure` cookie value, copied from
  browser devtools (see the live test below).
- `session set` reads it from stdin: a hidden prompt (terminal echo off) when
  typed at a TTY, a plain line read when piped. `--cookie` exists for scripting
  only and warns that the value lands in shell history.
- The value is stored in the macOS Keychain as a generic password: service
  "noitaforge-cloudfetch", account "steamLoginSecure". It is never written to
  any other file and never logged.
- `session status` reports presence and approximate age, never the value.
- At request time the cookie is injected through a dedicated in-memory
  HTTPCookieStorage instance that is never persisted; the process drops it on
  exit.
- A 401/403 anywhere means the session expired: the tool says "session expired,
  re-run session set" and stops. Auth failures are never retried, and a
  mid-run expiry aborts the whole fetch.

## Verbs

Run the binary with no arguments for the full usage text. Exit codes are house
style: 0 ok, 1 runtime error, 2 usage error. Errors are prefixed "cloudfetch:".

- `session set [--cookie <v> | --cookie-stdin]` / `session clear` /
  `session status`: the cookie lifecycle described above.
- `list [--appid <id>] [--filter <substr>] [--offline] [--include-nf] [--vdf <path>]`:
  one "size<TAB>date<TAB>name" row per file, in listing order, size in bytes
  (display-rounded) and date normalized to yyyy-mm-dd hh:mm. `--appid` defaults
  to 881100 (Noita); `--filter` is a case-insensitive substring of the remote
  name.
- `fetch [--appid <id>] [--filter <substr>] [--out <dir>] [--min-delay <sec>] [--dry-run]`:
  downloads every matching file under `<out>` (default
  `~/Library/Application Support/noitaforge/cloud-import/<appid>/`), preserving
  the remote-name path under it. Names that try to escape the output dir
  (absolute paths, ".." components) are refused. Resumable: a file already
  present within the listed size (plus epsilon) is skipped. Every file gets a
  line in `cloudfetch-manifest.txt` beside them (name, size, date, sha256 of
  the bytes actually on hand; skipped files are hashed from the local copy).
  Downloads verify against the listed size within epsilon, write to a .part
  file first and rename into place, and retry three times with 1s/2s
  exponential backoff. `--dry-run` prints the plan ([fetch]/[skip] lines)
  without downloading bytes; it still crawls the listing, which needs the
  session. Fetch also cross-checks the page listing against the local cache and
  prints one non-fatal stderr line when the two disagree.

## Rate limiting

Every download after the first waits a random 3 to 5 seconds; `--min-delay`
sets the floor (default 3, so the band is min-delay to min-delay+2). This
follows the reference tool's 3-5 second band and is deliberately polite: these
are the account's own web pages, not a bulk endpoint, and an 800-file fetch
should look like a person clicking through, not a crawler. The price is that a
full legacy-import run takes about an hour; that is the etiquette cost, and the
skip-if-present rule means an interrupted run resumes instead of restarting.
Retries carry their own backoff and do not stack the jitter delay.

## Live test (the owner's step)

This tool has never been run against the live site by its builder; the first
real run needs the owner's cookie.

Getting the cookie value:

1. Sign in to Steam in a browser (store.steampowered.com or steamcommunity.com).
2. Open devtools: Application tab, Cookies, `https://store.steampowered.com`
   (Chrome/Edge); Storage, Cookies (Firefox). The httpOnly cookie
   `steamLoginSecure` is listed there (devtools shows httpOnly cookies;
   `document.cookie` does not).
3. Copy the Value (it starts with the steamID and contains "::").

Suggested flow:

```
build/native/noitaforge-cloudfetch session set          # paste the value at the hidden prompt
build/native/noitaforge-cloudfetch list --filter save00/ | head
build/native/noitaforge-cloudfetch fetch --filter save00/ --dry-run
build/native/noitaforge-cloudfetch fetch --filter save00/
```

Expected: `list` shows the legacy names with sizes and dates; `fetch` writes
`Nolla_Games_Noita/save00/...` under
`~/Library/Application Support/noitaforge/cloud-import/881100/` with the
manifest beside them; re-running fetch skips everything. When the cookie
eventually expires (weeks to months), list and fetch say "session expired,
re-run session set"; `session set` again.

## The open Path-A question

Path A was: probe the Steam client API directly (ISteamRemoteStorage FileExists
plus SetSyncPlatforms, while the client is up, via the existing cloud probe
verb) to see whether the legacy names could be surfaced to the client and
fetched without any cookie. The FileExists half answered itself on 2026-12-12:
the legacy names probe exists=0 even with the client running, while the nf-*
names probe exists=1. The SetSyncPlatforms half against the legacy names is
still untested (the probe verb is read-only by design). If SetSyncPlatforms
could re-enable them, the client path could in principle make this tool
redundant for fetching; until that is proven, and because the cookie-free
`list --offline` stands on its own as the zero-credential fallback, the tool
stays as the retrieval route.

## Tests

`tools/cloudfetch_test.swift` is the offline harness (no network, and the
Keychain checks run against a throwaway service so the owner's stored cookie is
never touched):

```
mkdir -p build/scratch/cfmain && cp tools/cloudfetch.swift build/scratch/cfmain/main.swift
xcrun swiftc -DCLOUDFETCH_TEST build/scratch/cfmain/main.swift tools/cloudfetch_test.swift -o build/native/cloudfetch_test
build/native/cloudfetch_test
```

It drives the real code in-process: synthetic listing pages (single page, multi
page following, entity-encoded next anchor, single-quoted hrefs), the date
rules (both shapes, 12am/12pm, year rollback, impossible days), the size rules
with rounding epsilon, name/path split and escape refusal, the remotecache.vdf
scanner against a synthetic VDF mirroring the real layout, auto-discovery under
a fake HOME, the session verbs end to end, and the usage errors.

Optional real fixtures: the tests/html_data pages from the MIT-licensed
pyscsd/steamCloudSaveDownloader repo, fetched into build/scratch/fixtures (not
committed):

```
mkdir -p build/scratch/fixtures && cd build/scratch/fixtures
for f in game_single_page.html game_multiple_page_0.html game_multiple_page_1.html list.html; do
  curl -sS -O "https://raw.githubusercontent.com/pyscsd/steamCloudSaveDownloader/master/tests/html_data/$f"
done
```

The harness runs against them when present (single-page parse, multi-page
following, the parent remotestorage page parsing to zero file rows) and SKIPs
gracefully when absent.