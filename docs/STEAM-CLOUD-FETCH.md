# Steam Cloud Fetch

`tools/cloudfetch.swift` builds to `build/native/noitaforge-cloudfetch` through
the `gui` verb of `tools/build.swift` (compile_if_changed, like the other native
tools). It
lists and fetches the Steam Cloud files for an appid through Steam's web
remote-storage pages. It exists for one class of file the macOS Steam client
refuses to sync: the legacy AutoCloud uploads from the owner's Windows install,
800+ files named like `Nolla_Games_Noita/save00/player.xml` under a folder
column of "WinAppDataLocalLow", across slots save00 and save03 and friends.
Native Swift, single file, no Python, built to be embeddable in the app later.
The `login` verb gets a session without any devtools ritual: username, hidden
password prompt, adaptive Steam Guard (a code when one is offered;
approval-only accounts just wait for the Steam app), cookie into the
Keychain; `login --qr` skips password and code entirely (scan + approve in
the Steam app). The same logins also live in the setup app as a Steam Cloud
card (no terminal at all). The `import` verb closes the loop: a fetched tree
goes back into the save, snapshot-first, so it can be played.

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
`swift tools/noitaforge.swift cloud probe`) confirmed the gate is enforced at the API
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

## login: the interactive Steam web login

`login [<username>]` reproduces the reference tool's ease bar (`scsd -a
<username>` then a prompt) without its Python stack:

1. Username from argv, or a visible prompt prefilled from the Steam client's
   local `loginusers.vdf` (the MostRecent user; Enter accepts the default,
   anything typed overrides it). Only the username is prefilled: password and
   Steam Guard code stay manual, deliberately, and no Steam install or missing
   user just leaves the prompt empty. It is never failed over, and the
   username is never written anywhere persistent beyond what login already
   does.
2. Password at a hidden prompt (terminal echo off; a piped stdin read when not
   at a terminal). There is deliberately no `--password` flag: the password is
   never an option, so it can never land in shell history or `ps` output.
3. The password is RSA-encrypted (PKCS#1 v1.5, the same padding python-rsa
   uses) with Steam's per-login public key, and only the ciphertext travels.
4. **Adaptive Steam Guard**: the begin response carries `allowed_confirmations`
   (the guard types this session will accept, pinned from
   steammessages_auth.proto and node-steam-session). The flow adapts to what
   Steam actually offers instead of prompting for a code unconditionally:
   - **Code guards** (DeviceCode 3 = the 5-character authenticator code,
     EmailCode 2 = the code from your email): a visible prompt (single-use,
     30-second rotation, so typo feedback matters); sent as code_type 3 or 2.
   - **Confirmation guards** (DeviceConfirmation 4 = approve in the Steam
     mobile app, EmailConfirmation 5 = approve via the email Steam sent):
     **no prompt at all**. The flow says "approve the sign-in in your Steam
     app" and just polls; the approval lands app-side. This is what unblocks
     accounts whose 2FA is app-approval only: there is no code to type, and
     the old unconditional prompt hit them with an "empty Steam Guard code"
     dead end.
   - **Several guards offered**: the owner picks (CLI: numbered prompt; app
     sheet: buttons). Two confirmation guards together are not a choice: both
     are passive approvals and either one completes the login.
   - **Unknown or missing `allowed_confirmations`** (drift): the old behaviour
     is the fallback; `requires_twofactor` means "prompt for the TOTP code".
5. When the session needs an app-side confirmation (or the guard was a code
   that Steam may also confirm), the flow polls for completion in a bounded
   loop (up to 30 tries, 2 seconds apart). The reference library polls once;
   the loop only makes the wait survivable, the first successful poll wins.
6. The finalize step makes its **own sessionid** (a random 24-hex string, per
   node-steam-session's `getWebCookies`) instead of harvesting one from
   steamcommunity.com; requiring that cookie is what broke the owner's
   credentials login ("no sessionid cookie came back"). The sessionid travels
   in the finalizelogin form beside the refresh token (the `nonce`).
7. **The tail is shared with the QR flow** (`finishSteamLogin`): finalizelogin
   first; when it yields no cookie (the shape an approve-in-app
   (DeviceConfirmation) guard produces, exactly as the owner's live password
   run hit), the access-token chain takes over:
   `steamLoginSecure=<steamid>||<accessToken>` (percent-encoded), the access
   token from the poll or `GenerateAccessTokenForApp`, the steamid from the
   token's JWT sub claim. See the QR section's token-to-cookie verdict.
8. On success the resulting `steamLoginSecure` cookie goes into the Keychain
   exactly like `session set` does, and the tool reports success plus the
   cookie's age.

The flow itself was pinned by reading the reference stack, nothing executed:
bukson/steampy 1.2.0's `LoginExecutor` (the version scsd pins) plus scsd's own
2025-02-14 overrides in its auth.py. In order: seed cookies at
steamcommunity.com, `IAuthenticationService/GetPasswordRSAPublicKey/v1` (retried
up to 5 times because Steam sometimes answers 200 with an empty response, an
scsd hotfix), `BeginAuthSessionViaCredentials/v1` with the encrypted password,
`UpdateAuthSessionWithSteamGuardCode/v1` for the code,
`PollAuthSessionStatus/v1` for the refresh token, then
`https://login.steampowered.com/jwt/finalizelogin` (multipart, per the scsd
hotfix) and the `transfer_info` redirect chain it returns. The cookie is
captured from the run's in-memory jar. One deliberate deviation: steampy
sends no `platform_type` with the credentials request, but its proven path
is TOTP-only, and the owner's approve-in-app session with no platform
declared produced no cookie through the settoken transfers (live run). The
begin request now declares `platform_type=2` (WebBrowser), the audience
node-steam-session's working WebBrowser `getWebCookies` path produces.

**Fragility note.** Valve changes this flow over the years; the reference tool
itself carries two 2025 hotfixes against it. Every step here checks the response
shape it expects, and anything else raises: "login flow drifted; use 'session
set' with a pasted cookie". The cookie-paste fallback therefore always works,
even after a Valve change breaks `login`.

**Password stance.** The password exists only in this process's memory, between
the hidden prompt and the RSA step. It is never written anywhere, never logged,
and never interpolated into an error message (Steam's own error messages are
sanitised to one bounded line before they surface). The only thing that leaves
the process is the resulting cookie, into the Keychain. The offline harness
asserts all of this against every failure path with a mocked transport.

Like everything in this tool, `login` has been run against the live site only
by the owner, and only against pre-fix builds (the sessionid failure it hit
is fixed this round); the owner's re-run is the validation (see Live test).

## login --qr: scan with the Steam app

`login --qr` skips the password and the guard code entirely: the QR is
scanned with the Steam mobile app (Steam Guard > Scan QR Code) and approved
there. The phone's authenticator vouches, so this is the zero-typing path for
accounts with the Steam Guard Mobile Authenticator active. The flow is pinned
from node-steam-session (`startWithQR`, its login-with-qr example, and the
steammessages_auth protos); same internal IAuthenticationService family as the
credentials flow:

1. `POST IAuthenticationService/BeginAuthSessionViaQR/v1` (platform_type 2,
   kept because it is the shape proven live) returns `client_id`,
   `challenge_url`, `request_id`, `interval`, `allowed_confirmations`. The
   challenge_url is the QR payload ("URL based on client ID, which will be
   rendered as QR code"); the request_id "must not be rendered in QR" and is
   not (never printed, never encoded).
2. We render the challenge URL: the CLI prints it as ASCII blocks in the
   terminal (half-block rows, the qrencode -t UTF8 trick, from the module
   matrix Core Image's CIQRCodeGenerator produces) under a "scan THIS code
   (the latest one shown)" header; the app card shows it as a large
   nearest-neighbour image with a status line. Both renderers are offline and
   deterministic.
3. The owner scans with the Steam app and approves there. The phone side calls
   `UpdateAuthSessionWithMobileConfirmation`; nothing for us to do.
4. `PollAuthSessionStatus/v1` runs in a bounded loop **at the response's own
   `interval`** (Steam's challenges expire; polling at the rate Steam asks
   for keeps the displayed QR current). The poll can hand out
   `new_client_id`/`new_challenge_url` (a stale challenge: the QR is
   re-rendered and polling continues with the new client id),
   `had_remote_interaction` (the app scanned: "approve the login in the app
   now"), `account_name` (reported on success), `access_token`, and finally
   `refresh_token`.
   **Rotation UX:** Steam may rotate the challenge while the owner is still
   getting ready to scan. The first rotation gets one full instruction
   ("a NEW code is displayed now; always scan the LATEST code"); every later
   rotation is one short counter line ("(challenge rotated again, xN; scan
   the latest code)") instead of stacking full messages. The rendered code is
   always the current one, and the CLI header says so on every render.
5. **The tail.** The reference pairs QR with the MobileApp platform and
   converts the session to web cookies via `getWebCookies()`'s access-token
   branch: `steamLoginSecure = encodeURIComponent(steamid||accessToken)`, the
   access token IS the cookie; it never finalizelogs a QR session. The
   owner's live run confirmed the finalizelogin exchange yields no cookie for
   a QR token (poll success, then "no steamLoginSecure cookie came back").
   The flow therefore tries **finalizelogin first** (kept in case Steam ever
   issues web-audience QR tokens) and **falls back to the documented
   access-token chain**, which is the expected winner: the access token comes
   from the poll, or from `GenerateAccessTokenForApp/v1` when the poll omits
   it, and the steamid is decoded from the token's JWT `sub` claim. With no
   access token anywhere, the run ends in a clear error naming the chain.
   This tail is shared with the credentials flow (`finishSteamLogin`): the
   owner's password login with his approve-in-app guard failed the same way,
   so both paths run the same two attempts.

**The token-to-cookie chain, verdict (settled by the owner's live run).**
The owner's debug capture settled both halves. (1) The access-token `||`
cookie is rejected by the store listing: the fallback stored a session
successfully, then `fetch` failed with "no account table in the listing
response": the remotestorageapp page does not accept the `||` shape. The
`||` chain stays wired as a last resort only, and it now says so when it is
used. (2) The real fix is on attempt 1's side: the transfer_info settoken
POSTs are what should set the web cookie per domain. The capture could not
show whether they ran (they were not logged; the loop was never dropped: it
lives in finalizeSteamLogin and the shared tail calls it), and the
credentials begin request carried no platform_type, so the session was
untyped. The only production-proven path from a confirmation-guarded login
to a web cookie is node-steam-session's WebBrowser getWebCookies (finalizelogin
+ the settoken transfers). So the credentials flow now declares
`platform_type=2` (WebBrowser) at begin, the settoken POSTs are logged (URLs
+ statuses, never the params), and the finalize response is logged as shape
only (keys + length). The next live run with the debug env settles whether
settoken now issues the store cookie; the decision tree is in Live test.

**The open risk, now settled for the `||` shape.** Whether the store
endpoints accept the `||` cookie shape was unverifiable offline; the owner's
live fetch settled it: they do not. The fallbacks for a session stored via
the `||` chain are the cookie paste (`session set`, the classic browser
cookie) and any login path whose transfer_info settoken POSTs issue a real
web cookie.

**Debug instrumentation.** `NOITAFORGE_CLOUDFETCH_DEBUG=1` turns on the login
tail lines (stderr, `cloudfetch-debug:` prefix): each QR poll's token-field
presence (refresh_token/access_token/had_remote_interaction/account_name/
new_client_id/new_challenge_url), the finalizelogin request shape + HTTP
status + response body shape (keys and length), the transfer_info settoken
POSTs (URLs + statuses), and the cookie-jar NAMES after the exchange. Shapes
and presence only, never values: token fields are logged as present/absent,
form values and response values are never logged (the transfer params are
credential-like). The password flow logs the same finalize tail.

**Security note.** The QR is generated by this tool from a real auth session
started on this Mac. Only approve a QR this tool just displayed; a QR from
anywhere else is somebody else's login attempt. The approval itself happens
in the Steam app, which shows the requesting device and location before the
owner confirms.

`login --qr` and the password path have each been run against the live site
once (by the owner): the QR start/render/scan/approve worked and its tail
failed (fixed: the access-token chain); the password login with the
approve-in-app guard failed at the same tail (fixed the same way, the tail is
shared). The next live runs validate both fixes.

## import: fetch to play

`import [--from <dir>] [--force] [--dry-run]` takes the tree `fetch` downloaded
and restores it into the save root, closing the fetch -> play loop. The save
root resolves like the house tools: `$NOITAFORGE_SAVE`, else the default under
`~/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita`
(the directory holding `save00`). `--from` defaults to the cloud-import dir for
`--appid` (881100).

The rules follow house precedent:

- **Snapshot first** (save-snapshot's rule): before anything is written, the
  whole current save is copied into
  `~/Library/Application Support/noitaforge/snapshots/pre-import-<timestamp>`.
  A failed snapshot refuses the import. No existing save means no snapshot
  (nothing to protect).
- **Verify before copying**: every fetched file is sha256-checked against its
  `cloudfetch-manifest.txt` line. Any mismatch, or any file without a manifest
  entry, refuses the whole import (the tree is not trusted until every byte is).
- **Overwrite refusal**: an existing slot (save00, save03, ...) or an existing
  root file refuses the import without `--force`. With `--force` the snapshot
  protects the current save first.
- **Path safety** (the wak precedent): symlinks in the fetched tree are
  refused, path components are checked (`..`, backslashes, empties), every
  destination is re-checked to be under the save root, and the save root may
  never be the game dir or the repo tree (absolute refusals).
- **Dry-run** prints the plan (what would be imported, what needs `--force`,
  whether a snapshot would be taken) without writing anything.

Multi-slot: the fetched tree's slots are restored as they are
(`Nolla_Games_Noita/save03/...` lands as `<save root>/save03/...`), so fetching
one slot with `--filter save03/` and importing it leaves the current save
untouched; importing over an existing slot is the deliberate, forced choice.

## The setup app card (the no-terminal login)

The setup app (tools/setup_gui, build/gui/Setup) carries a Steam Cloud card
next to Backends: a session status line (present/age/none, read from the
Keychain, never the value), a **Log in to Steam** button opening a sheet, and
an inline "session expired - log in again" affordance that appears when an
action of ours fails auth. The sheet has two modes on a segmented picker:

- **Password** (the default): username (prefilled with the detected Steam
  account), a SecureField password and a Steam Guard code field. The guard
  step is adaptive like the CLI's: when Steam offers a code it is pasted
  there; when Steam offers only an approval, the sheet says so and waits;
  when several guards are offered, buttons appear and the flow blocks until
  the owner picks one.
- **Scan QR code**: the QR login (see above). **Start QR login** shows the
  challenge as a large scannable image (CIQRCodeGenerator, nearest-neighbour)
  with a status line ("scan with the Steam app, then approve there",
  re-rendered automatically when Steam rotates the challenge). No password,
  no code. Cancel aborts the bounded poll at its next check.

The card runs the exact same login flows as the CLI: the login
machinery lives in `tools/cloudfetch_core.swift`, a shared source file compiled
into both the CLI and the app (the wakmodel.swift multi-file precedent). The
password is typed into a SecureField, encrypted in memory for Steam's login
endpoint, and never stored; only the cookie goes into the Keychain.

Dev builds only: do not repackage or install the app anywhere. To launch the
dev build from the repo root:

```
swift tools/build.swift gui             # builds build/gui/Setup (+ the CLI tools)
NOITAFORGE_PIPELINE="$PWD" build/gui/Setup
```

The `NOITAFORGE_PIPELINE` env var points the app's wizard plumbing at the repo
(the packaged app ships it as Resources/pipeline; the dev build has none). The
card's job is the no-terminal login and status; the list/fetch/import buttons
stay in the CLI for now. One-time wrinkle: the first time the app reads a
session the CLI stored, macOS may ask for Keychain access once (cross-app
access to a Keychain item); "Always Allow" settles it.

## Cookie and Keychain security model

- The tool never stores a Steam password. `login` holds one in memory only,
  long enough to encrypt it for Steam's RSA endpoint (see the login section).
- The credential that persists is the `steamLoginSecure` cookie value: from
  `login`, captured automatically; from `session set`, pasted from browser
  devtools (see the live test below).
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

- `login [--qr] [<username>]`: interactive Steam login, cookie into the
  Keychain. No password flag by design; the password comes from a prompt
  only. Adaptive Steam Guard (code when one is offered; approval-only
  accounts just wait for the Steam app). `--qr` skips password and code:
  a QR to scan + approve in the Steam mobile app (see the QR section).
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
- `import [--appid <id>] [--from <dir>] [--force] [--dry-run]`: restores a
  fetched tree into the save root (snapshot first, sha256-verified against the
  manifest, existing slots need `--force`; see the import section above).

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

This tool has never been run against the live site by its builder; `login
--qr` has been run once by the owner (start/render/scan/approve worked, the
tail failed and is fixed this round), so both paths now await the owner's
validating runs.

Primary path, no devtools:

```
build/native/noitaforge-cloudfetch login               # or: login your Steam username
```

Expected: the username prompt is skipped when passed as an argument (or shows
the detected account as its default), the password prompt is hidden, Steam
Guard adapts to the account: if a code is offered, the prompt asks for it; if
only an approval is offered, the run says "approve the sign-in request" and
just waits for the Steam app. With an approval-type guard the tail may report
"the session is stored via the access-token cookie chain" (finalizelogin does
not finalize confirmation-confirmed sessions; see the QR section's verdict).
The end of the run reports the session stored with its age. The zero-typing
alternative:

```
build/native/noitaforge-cloudfetch login --qr
```

Expected: an ASCII QR in the terminal under a "scan THIS code" header plus
the challenge URL on stderr; scan it with the Steam mobile app (Steam Guard >
Scan QR Code) and approve there; the run reports the session stored. If
Steam rotates the challenge the QR is re-rendered (one full instruction on
the first rotation, one short counter line after that; always scan the
latest code). The tail now falls back to the access-token cookie chain when
finalizelogin yields nothing. The QR needs the Steam Guard Mobile
Authenticator active, and should only be approved from this tool's own
display. To see exactly what the tail did (token-field presence, the
finalizelogin shape, the jar names), rerun with:

```
NOITAFORGE_CLOUDFETCH_DEBUG=1 build/native/noitaforge-cloudfetch login --qr
```

The `cloudfetch-debug:` lines carry shapes and presence only, never token
values; send the console as-is. For the password path (the owner's blocked
case), rerun with the same env and read the tail lines as a decision tree:

- `transfer POST .../settoken -> HTTP 200` AND `cookie jar names after the
  exchange: [steamLoginSecure, ...]` → the web-cookie exchange worked;
  `list`/`fetch` should now succeed with no fallback announced.
- `transfer POST .../settoken -> HTTP 200` BUT the jar stays `[]` → the
  transfers ran and were accepted but the cookie jar did not capture them
  (a cookie-storage issue in the transport); the next fix is reading the
  Set-Cookie headers off the transfer responses directly, the way
  node-steam-session's getWebCookies does.
- `transfer POST .../settoken -> HTTP 4xx/5xx` → settoken refused the token
  (the audience/platform bet missed); the `platform_type` and the guard type
  are the next things to vary.
- `finalizelogin did not yield a cookie` with no transfer lines at all → the
  transfers were never reached; the finalize response shape changed.

Whatever the outcome, the cookie paste remains the guaranteed unblock
(see the fallback below). Then:

```
build/native/noitaforge-cloudfetch session status
build/native/noitaforge-cloudfetch list --filter save00/ | head
build/native/noitaforge-cloudfetch fetch --filter save00/ --dry-run
build/native/noitaforge-cloudfetch fetch --filter save00/
```

Expected: `list` shows the legacy names with sizes and dates; `fetch` writes
`Nolla_Games_Noita/save00/...` under
`~/Library/Application Support/noitaforge/cloud-import/881100/` with the
manifest beside them; re-running fetch skips everything. When the session
eventually expires (weeks to months), list and fetch say "session expired,
re-run session set"; `login` again, or use the fallback below.

Fallback, the cookie-paste ritual (also what to use if `login` ever reports
"login flow drifted"):

1. Sign in to Steam in a browser (store.steampowered.com or steamcommunity.com).
2. Open devtools: Application tab, Cookies, `https://store.steampowered.com`
   (Chrome/Edge); Storage, Cookies (Firefox). The httpOnly cookie
   `steamLoginSecure` is listed there (devtools shows httpOnly cookies;
   `document.cookie` does not).
3. Copy the Value (it starts with the steamID and contains "::").
4. `build/native/noitaforge-cloudfetch session set` and paste at the hidden
   prompt.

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
xcrun swiftc -parse-as-library -DCLOUDFETCH_TEST tools/cloudfetch_core.swift tools/cloudfetch.swift tools/cloudfetch_test.swift -o build/native/cloudfetch_test
build/native/cloudfetch_test
```

(The `-DCLOUDFETCH_TEST` flag switches the CLI's `@main` entry point to the
harness; the `-D` must be glued to the name. All three files are library files
now, so no `main.swift` copying is needed.)

It drives the real code in-process: synthetic listing pages (single page, multi
page following, entity-encoded next anchor, single-quoted hrefs), the date
rules (both shapes, 12am/12pm, year rollback, impossible days), the size rules
with rounding epsilon, name/path split and escape refusal, the remotecache.vdf
scanner against a synthetic VDF mirroring the real layout, auto-discovery under
a fake HOME, the session verbs end to end, and the usage errors.

The `login` flow is covered too, against a mocked transport (no network, no
credentials): call sequence and form shapes against the pinned endpoints, the
Steam Guard prompt (code uppercased, code_type 3, app-confirmation
instructions), rejection paths, bad credentials, captcha, poll timeout, the
RSA empty-response retry, and three drift cases that must all surface the
"login flow drifted; use 'session set' with a pasted cookie" fallback. The
real RSA step runs for real against a throwaway 2048-bit public key (generated
once during development, public half only), so the SPKI builder, the SecKey
import and the PKCS#1 v1.5 encryption are exercised offline. Password-leak
assertions sweep every failure path: the password appears in no error message,
prompt output, URL or form value.

The adaptive guard and the QR login are covered offline too. Guard
classification is checked against every confirmation type and combination
(code vs approval vs choice, unknown types wait safely rather than brick),
the approval-only path must complete with zero code prompts and never call
the guard endpoint, the email path must submit code_type 2, the choice path
must fire the chooser, and the drift fallback (requires_twofactor without
allowed_confirmations) must still prompt. The sessionid fix is checked by
running finalize with an empty cookie jar and asserting the finalize form
carries a fresh random 24-hex sessionid, not the jar's. The QR flow is
checked end to end against a mocked transport: the challenge URL is rendered
(initial + the rotated one), the request_id is never rendered, the poll
follows the rotated client id, nothing is prompted, the finalize tail runs
with the QR refresh token, and the timeout/cancel/failed-begin/missing-
challenge paths all surface clear errors. The QR renderers are checked
offline (Core Image renders locally): the module matrix is square with the
finder patterns where the QR spec puts them (an orientation check), the ASCII
QR is deterministic with a blank quiet zone, and the CGImage is square and
module-scaled.

The QR tail's token-to-cookie chain is covered too, including the owner's
live failure shape: finalizelogin answering 200 with transfer_info but no
cookie in the jar must fall through to the access-token chain
(`steamid||accessToken`, percent-encoded, steamid from the JWT sub claim);
a poll without an access token must fetch one via GenerateAccessTokenForApp;
no access token anywhere must be a clear error; and the fallback must warn
that the store listing rejects the `||` shape. The transfer-capture path is
pinned offline as well: finalizelogin 200 + transfer_info with no cookie of
its own, the settoken POSTs run with params + steamID, the cookie they set
is the one captured, no fallback is announced, every transfer is logged
(URLs + statuses, never the params), and the credentials begin request
declares platform_type 2 (WebBrowser). The SAME tail is checked for
the credentials flow with the owner's exact scenario: password +
DeviceConfirmation (approve-in-app) guard, mobile-audience token,
finalizelogin 200-but-no-cookie, access-token chain wins, cookie captured;
and a finalizing session must still take the finalizelogin cookie with no
fallback announced. Rotation UX is checked
(one full instruction, short counter lines after, the latest code rendered
every time, the response `interval` honoured as a number or a string), and
the password tail is checked end to end with an empty cookie jar so the old
"no sessionid cookie" error can never come back. The debug instrumentation
is checked for leaks: no token value reaches any debug line.

The `import` verb is covered offline too, against a fake fetched tree with a
real manifest under build/scratch and a fake save root in the per-session temp
area (the import guards refuse repo trees, so the fake save cannot live under
build/): the happy path into a new slot, the no-snapshot-when-no-existing-save
rule, the overwrite refusal (and that a refusal writes and snapshots nothing),
`--force` overwriting only after a snapshot that provably holds the old save,
sha256 mismatch refusal, missing-manifest-entry and missing-manifest refusal,
symlink refusal, `--dry-run` writing nothing, and the two absolute refusals
(save root inside the repo tree, inside the game dir).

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