English | [简体中文](README.md)

# tRequest

A local-first, native macOS API client. Requests, credential resolution, scripts, and assertions all run on your Mac — and your project is just a Git repository.

The interface ships in **English / Simplified Chinese** (Settings → Language: Follow System / 简体中文 / English). Only those two languages for now; the rules and English glossary live in `docs/I18N.md`. The Chinese README is [README.md](README.md).

## Installation and first launch

One-line install for the **direct build** (non-sandboxed, with in-app updates; it verifies the sha256, clears the quarantine attribute, and opens the app — no more "Open Anyway" prompt):

```bash
curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
```

Want to read the script before running it?

```bash
curl -fsSL -o install.sh https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh
less install.sh && bash install.sh
```

- Installs to `/Applications/tRequest.app` (falls back to `~/Applications/tRequest.app` when `/Applications` isn't writable). Downloads come from GitHub Releases first and fall back to the Gitee mirror when one is configured. Options (`--install-dir`, `--local-zip`, `--source`, `--dry-run`…), verification, in-place upgrade and rollback are documented in [docs/INSTALL.md](docs/INSTALL.md).
- **Slow links**: since v0.1.1 the released `install.sh` is hardened (up to 15 minutes per transfer + low-speed detection + backoff retries + resume), so a 20–30 KB/s link still finishes. Only the v0.1.0 asset keeps the old `--max-time 300`; always use `releases/latest/download/install.sh`.
- Requirements: macOS 14 or later (the release build runs on both Apple silicon and Intel).
- Manual install (no script): download `tRequest-<version>.zip` from [GitHub Releases](https://github.com/gabinlin1990/tRequest/releases), unzip it, and drag `tRequest.app` into Applications. Release builds are signed with an **Apple Development certificate** with Hardened Runtime enabled and are **not notarized by Apple**, so on first launch right-click `tRequest.app` and choose **Open** (or go to System Settings → Privacy & Security and click **Open Anyway**); after that, a normal double-click works. You can also point the installer at a local zip: `bash install.sh --local-zip ~/Downloads/tRequest-<version>.zip`.
- Switching from the old sandboxed build: quit the old copy first, then run the one-liner. The first switch from a sandboxed package to the direct build may still need one right-click → Open; after that it won't ask again. On first launch, the direct build migrates preferences and the credential vault from the old sandbox container (see [docs/DISTRIBUTION.md](docs/DISTRIBUTION.md)).
- There is also a **store variant** (App Store sandbox candidate: App Sandbox + network entitlement, updater compiled out) that is only packaged locally and never published to GitHub (it does not ship the install script); both variants share the same bundle id, so don't install both on one Mac. See [docs/DISTRIBUTION.md](docs/DISTRIBUTION.md) for builds, packaging, and old-data migration.
- The app makes no network calls other than the requests you send and update checks. No accounts, no telemetry.

You can also run it from source (Xcode 16 or later):

```bash
swift build                      # compile
bash scripts/build-app.sh        # assemble build/tRequest.app (direct, local debugging; ad-hoc signed, no sandbox)
bash scripts/build-app.sh --variant store   # assemble build/tRequest-store.app (store sandbox variant, no updater)
open Package.swift               # or open Package.swift in Xcode → scheme TRequestApp → ⌘R
```

## Feature overview

- **Local projects**: a project is a plain local folder — collections, environments, and credential references are JSON files tracked by Git. Response cache and history live only in the project's `.trequest/` directory (gitignored by default, never committed).
- **Welcome page and onboarding**: with no project open, the main area is a welcome page (app icon, a one-line pitch, **New Project…** / **Open Project…**, recent projects (up to 5, click to open; missing paths are dimmed and removable; the section is hidden on first run), and a footer — "Runs entirely on your Mac · No telemetry · Nothing uploaded" plus Shortcuts / Getting Started / Documentation links). On first launch a 4-page onboarding sheet appears automatically (Local First / A Project Is Just a Folder / Up and Running in 30 Seconds with the common shortcuts / What Else You Can Do); once closed it never pops up again, and you can reopen it from Help → Getting Started or the welcome page. The Help menu also has a Recent Projects submenu. Recent projects are stored only in local preferences, never in the project folder.
- **Request workbench**: pick a method, enter a URL, edit query params, headers, and request body. Bodies can be None / JSON / Text / Form / multipart / Binary; edits save automatically, and collection-level actions can be undone with ⌘Z.
- **GraphQL**: switch the request mode to GraphQL (mutually exclusive with HTTP / SSE / WebSocket). Query, Variables (JSON validation + formatting), and Operation Name are edited separately; on send they are encoded into a GraphQL-over-HTTP JSON body (Content-Type `application/json` — a hand-written Content-Type header is respected). Above the response body a GraphQL result bar shows `data` in green when things went fine, and lists `errors` one by one (message + line/column / path); the raw JSON is still available as Pretty / Raw / Text. In Tree mode the result bar adds a Data | Full toggle: Data roots the tree at `data` (paths `$…`), Full shows the whole response (`$.data…`), and a null / missing `data` falls back to the full response.
- **Automatic cookie management**: turn on "Manage cookies automatically" in Settings (on by default) and `Set-Cookie` headers from responses are stored in the project's `.trequest/cookies.json` (not in Git; session cookies stay in memory). Later requests to the same domain get the `Cookie` header automatically (a hand-written `Cookie` header still wins). HTTP, SSE, collection runs, and history replays all share the same project jar. The response headers tab has a "Set-Cookie (N)" section at the top showing each cookie's attributes; Settings can clear the jar in one go (with confirmation).
- **WebSocket**: switch the request mode to WebSocket (mutually exclusive with HTTP / SSE / GraphQL; enter a `ws://` or `wss://` URL — `http` / `https` are treated as `ws` / `wss`). The handshake carries params / headers / auth / cookies and pre-request script results; once connected the response area becomes a message timeline — `↑` sent / `↓` received, time, a text preview or a binary summary (only the first 64 bytes), click a row for details or to copy. The send box at the bottom sends text on Enter; the **Binary** button next to it picks a file to send (both text and binary are capped at 256 KB per message; oversize shows an inline error without dropping the connection; binary messages keep only the first 64 bytes as a preview plus the total size). The toolbar has Disconnect / Connect, Ping (latency), Clear, sent / received / dropped counters, and an assertion badge (red `✗ N` when any failed, green `✓ N` when all passed). **Post-request scripts and declarative assertions run once for every received text message**: that message is `pm.response` (status code = handshake code 101, `pm.response.text()` / `.json()` is the message text, `pm.response.responseTime` is the milliseconds since the connection opened until the message arrived), and `pm.request` is the connection request. Assertion results from `pm.test` / `assert.*` and script logs show in the message details (timeline rows get ✓ / ✗ / ! markers), and `pm.environment` / `pm.globals` changes carry across messages. Binary messages are skipped; script errors and failed assertions never drop the connection; results are kept for the latest 50 messages only, with at most 50 assertions / 50 log lines per message. Messages are never written to disk or history; the timeline keeps the latest 500 messages / 2 MB of text. Collection runs skip WebSocket requests.
- **Response viewer**: status code, timing, size, response headers; JSON bodies can be viewed as **Tree / Pretty / Raw** (Tree: expandable, searchable, copy paths and values; still Raw by default, nothing parsed), non-JSON bodies as Text / Raw, with ⌘F search, copy, and save-as; `image/*` responses render as images. Large responses stream to disk and are read on demand; downloads show progress and can be cancelled at any time.
- **Saved response examples**: **Save as Example** at the top of the response area stores the current HTTP response as an example (up to the first 16 KB of body; sensitive response headers such as `Set-Cookie` / `Authorization` are not saved; binary / image responses keep metadata only). Examples live in the request's `collections/<id>.json` and travel with the project in Git. The **Examples** tab in the response area lists them on the left (status code / size / time) and shows the read-only monospaced body with Copy Body / Rename / Delete on the right. Up to 20 examples / 100 KB per request; over that the oldest are evicted automatically (the new one is always kept); SSE / WebSocket responses cannot be saved as examples.
- **Environments and variables**: manage multiple environments and switch any time; `{{variables}}` are substituted in the URL, params, headers, and body, and undefined variables are flagged before you send. Multi-level scopes (request > context > collection > group > environment) plus inheritance (collection / group default headers and default auth, overridable per request; edited in the collection / group settings window). Secret variables keep their real values in the local `.trequest/secrets.json` (never in Git) and are masked in the UI.
- **Credentials vault**: Basic / Bearer / API Key / OAuth2 (authorization code + PKCE) / Custom HTTP credentials are stored encrypted on this Mac (master key in the Keychain); project files hold only credential references, never secrets. On send, the auth configuration injects the right credential automatically, and a hand-written header of the same name still wins. OAuth2 / Custom HTTP credentials refresh their token and replay once on a 401 (single HTTP requests only, at most once).
- **Network settings**: configure a proxy (Follow System / Direct / manual HTTP·HTTPS or SOCKS), a client certificate (p12, password in the Keychain), and TLS options (allow insecure TLS for debugging only, or a SHA-256 fingerprint allowlist for leaf certificates). Proxy passwords also live in the Keychain, never in project files.
- **Scripts and assertions**: a request can carry pre-request / post-request JavaScript (isolated sandbox — no file system, process, or network access) and declarative assertions; results show in the response's Tests tab. Context variables written by a post-request script can be passed to the next request.
- **Collection Runner**: open a dedicated window via Run → Run Collection… (⇧⌘R) or the context menu on a collection header — pick a subset of collections / requests, an environment, and concurrency (1–32), optionally attach a CSV / JSON data source (≤ 4 MB; column names become `{{variables}}`), and stop on first failure. Runs can be stopped; results appear in a color-coded table plus a stats bar (total / passed / failed / skipped / cancelled, success rate, average / p70 / p95, status code distribution) and can be exported as JUnit XML / JSON. It is meant for integration tests, not load testing; reports contain only summaries (no response bodies) and stay in memory — nothing is written to project files.
- **Command line (`tRequest run`)**: reuses the same engine as the Collection Runner to run collections headlessly in a terminal or CI (`--collection` / `--request` / `--env` / `--data` / `--concurrency` / `--junit` / `--json`, and more), with exit codes 0 / 1 / 2 / 3; there is also a headless `--self-test`. See "Command line" below.
- **cURL interop**: paste a `curl` command and import it as a request in one step; or copy the current request as a `curl` command with variables resolved against the current environment.
- **Import OpenAPI**: File → Import OpenAPI… (⇧⌘O) reads OpenAPI 3.0 / 3.1 (JSON or YAML, ≤ 10 MB), creates collections grouped by tag, shows a preview first (collections / request count / warnings), then writes on confirmation — undoable with ⌘Z.
- **Import Postman**: File → Import Postman… (⇧⌘P) auto-detects Postman Collection v2.1 (folders → groups, collection variables → environment, script comments preserved) or Postman Environment (secret values left blank, never written as plain text); same preview-then-import flow.
- **Import Insomnia**: File → Import Insomnia… (menu only, no shortcut) reads Kong / Insomnia export JSON (`_type: "export"`, formats v3 / v4 / v5, ≤ 10 MB): each workspace becomes a collection, `request_group` becomes a folder, `request` becomes a request (`{{ _.var }}` is rewritten to `{{var}}`; `{% … %}` template tags are kept verbatim with a warning), `environment` becomes an environment (credential-looking variable values are left blank). Plaintext auth is never written to project files, unknown resources such as cookie_jar / api_spec are skipped with a warning, scripts are carried over verbatim when they are plain JS or only `require` the sandbox's built-in modules (`crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`, `node:` prefix accepted), while `insomnia.*` / `module.exports` / `__dirname` / `__filename` / non-whitelisted modules / dynamic `require` are skipped whole with a warning stating why; the whole thing is previewed before import; collections are undoable with ⌘Z.
- **Copy as code**: from the editor's "Copy as Code ▾" menu, the sidebar context menu, or the Edit menu, copy the current request as cURL / Swift / Python / JavaScript with variables resolved against the current environment.
- **Request history**: every send is recorded automatically (last 200 entries); the History window supports search, resend, load into editor, delete, and clear. Sensitive values are masked automatically.
- **Local version history**: project changes are recorded automatically as content-addressed snapshots in `.trequest/versions/` (never committed to Git). Only text JSON project files (collections / environments / project.json, …) up to 1 MB are tracked, and identical content is stored once; autosave snapshots coalesce within 2 minutes, and up to 200 snapshots / 30 days / 100 MB are kept (the newest 10 are never trimmed) with automatic cleanup of old snapshots and unreferenced blobs. Open a dedicated window via File → Version History… (⇧⌘G) or the Version History bar at the bottom of the sidebar: a snapshot timeline grouped by Today / Yesterday / date (time, action, change summary), the changed-files list (Added / Modified / Deleted badges), and a line-by-line diff (green additions, red deletions). Restore a whole snapshot or a single file in one click — a “Before Restore” snapshot is recorded first so you can undo it. **There is no Git panel**: projects are still `git init`-ed by default, but pushing / cloud sync / conflict handling is left to you in a terminal.
- **Native macOS experience**: project header at the top of the sidebar (project name, shortened path, New Request button, ⋯ menu with new group / new collection / reveal in Finder / copy path), always-visible `+` and `⋯` buttons on collection and group headers, `⋯` on request rows when hovered or selected (no longer shortcut- or right-click-only), Delete Collection… / Delete Group… in collection and group menus (confirmation showing request / subgroup counts; deletion is undoable with ⌘Z and snapshots the state first), sidebar search / collapse / drag to reorder, a toolbar that compresses the URL field first so Send always stays visible, dedicated History, Credentials, and Environment windows, Settings (request timeout, body font size, response line numbers, update switch), in-app update checks, and a headless `--self-test`.

Not done / not planned: RPA, load testing, cloud sync, online collaboration, cross-platform support, auto-merging Git conflicts. See [docs/ROADMAP.md](docs/ROADMAP.md) for current status and what's next, and [docs/PRD.md](docs/PRD.md) for product positioning and boundaries.

## Quick tour

1. **Create or open a project**: use New Project… / Open Project… right on the welcome page (or File → New Project… ⇧⌘N / Open Project… ⌘O; projects you have opened show up under Recent Projects on the welcome page). The project folder can be a brand-new empty folder or live inside an existing Git repository. On first launch a 4-page onboarding sheet shows up first; reopen it later from Help → Getting Started.
2. **Send your first request**: after creating a project with ⇧⌘N, press ⌘N for a new request, enter the URL, pick a method, fill in Params / Headers / Body / Auth / Scripts / Assertions as needed, and press ⌘↩ to send or ⌘. to cancel.
3. **Set up environments and credentials**: Environment → Manage Environments… to create an environment and switch to it; write `{{variableName}}` in the URL, params, headers, or body. Credentials live under Environment → Credentials… (⇧⌘K) — create one, then select it on the request's Auth tab; `{{cred:credential-id}}` also works.
4. **Bring in existing APIs**: File → Import cURL… (⇧⌘I) to paste a `curl` command; File → Import OpenAPI… (⇧⌘O) / Import Postman… (⇧⌘P) / Import Insomnia… to pick a JSON / YAML file, preview, and write it into the project; File → Export OpenAPI… (⇧⌘E) exports the project or a single collection as OpenAPI JSON. Going the other way, Edit → Copy as cURL (⇧⌘C) or Copy as Code exports the current request (cURL / Swift / Python / JavaScript).
5. **Look back at past requests**: View → Show History… (⇧⌘H) to search, resend, or load an entry into the editor.
6. **Add scripts and assertions**: write pre-request / post-request JavaScript on the Scripts tab, add declarative rules on the Assertions tab, and check per-item results on the response's Tests tab after sending.

## Keyboard shortcuts

| Action | Shortcut |
|---|---|
| New project | ⇧⌘N |
| Open project | ⌘O |
| New request | ⌘N |
| New group | ⌥⌘N |
| New collection | Menu only (sidebar top ⋯) |
| Rename (selected request) | Return (with a row selected) / File → Rename |
| Import cURL… | ⇧⌘I |
| Import OpenAPI… | ⇧⌘O |
| Import Postman… | ⇧⌘P |
| Import Insomnia… | Menu only (no shortcut) |
| Export OpenAPI… | ⇧⌘E |
| Run Collection… | ⇧⌘R |
| Version history… | ⇧⌘G |
| Copy as cURL | ⇧⌘C |
| Copy as Code (cURL / Swift / Python / JavaScript) | Editor "Copy as Code ▾" button / Edit menu |
| Show History… | ⇧⌘H |
| Credentials… | ⇧⌘K |
| Duplicate request | ⌘D |
| Delete request | ⌘⌫ |
| Save request | ⌘S |
| Send request | ⌘↩ |
| Cancel request | ⌘. |
| Undo / Redo | ⌘Z / ⇧⌘Z |
| Format JSON body | ⇧⌘F |
| Find in editor | ⌘F |
| Settings | ⌘, |
| Search requests | Search field at the top of the sidebar |
| Shortcut help | Help → Keyboard Shortcuts… |

## Documentation

- Requirements: `docs/PRD.md`
- Architecture and project folder model: `docs/ARCHITECTURE.md`
- UI localization (i18n mechanism / English glossary / rules for new strings): `docs/I18N.md`
- Security baseline (what gets rejected / redacted / accepted): `docs/SECURITY.md`
- Roadmap and to-dos: `docs/ROADMAP.md`
- Release notes (user-facing): `docs/RELEASE_NOTES.md`
- Release and updates (signing / packaging / appcast): `docs/RELEASE.md`
- Dual-variant distribution (direct non-sandbox / store sandbox, old sandbox data migration): `docs/DISTRIBUTION.md`
- Installing (one-line install.sh / manual install / options and verification / Gitee fallback): `docs/INSTALL.md`
- Notarization assessment (Developer ID / decision pending): `docs/NOTARIZATION.md`
- gRPC assessment (conclusion: not now): `docs/GRPC.md`
- CI and static checks: `docs/CI.md`
- Manual UI acceptance checklist: `docs/MANUAL-QA.md`
- Development notes (for AI / contributors): `AGENTS.md`
- Chinese README: [README.md](README.md)

## In more detail

### JSON editor and response viewer

When the body type is JSON you get a monospaced editor with line numbers: syntax highlighting, ⌘⇧F to format / one-click minify, and inline validation (`✓ Valid JSON` / `⚠ Line n: error message`; if the text contains `{{variables}}` it only says "contains variable placeholders, validation skipped"). Both request and response bodies use native selection, the ⌘F find bar, and ⌘Z undo. For JSON responses the toolbar above the response body switches between **Tree / Pretty / Raw** (Text / Raw for non-JSON): **nothing is parsed by default** — a JSON response lands on **Raw** (monospaced, scrollable, no parsing, no highlighting); clicking **Pretty** parses just the visible chunk on demand (2-space indent, key order and number text preserved, highlighting, line numbers); clicking **Tree** parses it in the background into an expandable JSON tree (see below). Copy copies the currently displayed text; Save As… copies the on-disk response file as-is. If the body exceeds 200,000 characters only the first part is shown with a notice — use Save As for the whole thing.

**Response JSON tree (Tree)**: clicking Tree parses the body strictly per RFC 8259 into an expandable tree (own parser: key order and number text preserved, duplicate keys both listed, `\uXXXX` and surrogate pairs decoded; nesting capped at 512 levels). If strict parsing fails, a lenient fallback runs (ignores `//` and `/* */` comments and trailing commas; single-quoted strings / unquoted keys are not supported); when that succeeds the tree shows a "Non-standard JSON (parsed in lenient mode)" banner, and when it still fails the error line/column is shown with a hint to switch to Raw. Rows look like `▸ key: {…} 3 keys` / `▾ key: […] 12 items` / `key: "value"` (string previews truncated at 200 characters), indented 16px per level, colored like the JSON syntax highlight. Click a row or triangle to expand/collapse; big arrays show the first 50 items (click "…N more items" for all); the toolbar has Expand All / Collapse All and a search field (matches keys or values, keeps only matching paths, up to 2,000); right-click copies the path (`$.data.items[0].name`) or value (strings as-is, objects as compact JSON), double-clicking a leaf copies its value; the footer shows "N nodes · M expanded". Responses over 2 MB or 200,000 characters are not parsed as a tree (a notice suggests Pretty / Raw); more than 50,000 nodes are truncated with a notice.

Response bodies **stream to disk and are read on demand**: while downloading, chunks are written into the project's `.trequest/cache/` (or the system temp directory if no project is open), and the UI only holds "file + size". Classification looks at response headers plus the first 4 KB; text reads only the needed prefix (at most `character limit × 4` bytes), history previews read the first 4 KB, and image previews downsample straight from the file with ImageIO. Old cache files are deleted when the response changes or closes (plus a 24-hour expiry sweep). During a request the response area shows a "Downloading x / y" progress indicator, and cancelling or timing out deletes the half-written temp file immediately.

### Saved response examples

**Save as Example** on the right side of the response status row stores the current HTTP response (GraphQL included — it is plain HTTP + JSON) as an example that you can read offline. Examples are written to `examples` in the request's `collections/<id>.json`, so they sync with the project through Git. Open the **Examples** tab in the response area to browse them offline: the list on the left shows status code, name, size · saved time (right-click to Copy Body / Rename / Delete); the detail on the right shows name, status code, Content-Type, size, time, and the request line plus the read-only monospaced body and an expandable headers section. Selecting a request that already has examples lands on the Examples tab; when a new response arrives the view switches back to Body.

Storage rules (all defined in one place — see `docs/ARCHITECTURE.md` §16): only the **first 16 KB of the body** is saved as a UTF-8 prefix (never splitting a character; larger bodies are marked truncated and keep their original size); **binary / image responses keep metadata only** (size, Content-Type), never the bytes; **sensitive response headers are dropped entirely** (`Set-Cookie` / `Authorization` / `X-Api-Key` / `X-Auth-Token` and friends — only the count of omitted headers is recorded); sensitive query values and userinfo passwords in the request URL snapshot are masked as `••••`. A request holds at most **20 examples / 100 KB in total**; beyond that the oldest are evicted automatically (the just-saved one is kept) and the app tells you how many were dropped. Saving / deleting / renaming go through the collection-change flow and can be undone with ⌘Z; examples are also exported to OpenAPI (the first complete 2xx JSON or text example becomes a response example). SSE streams, WebSocket messages, and failed requests cannot be saved; history entries never carry examples.


## Request body types

The segmented control at the top of the Body tab offers **None / JSON / Text / Form / multipart / Binary**; whatever you've entered for each type is kept when you switch away and back (an empty type sends as "no body"). Form reuses the key-value row editor from params / headers (enabled, name, value; Content-Type `application/x-www-form-urlencoded` is set automatically). multipart edits text fields or file parts row by row (field name, value or file path with "Choose File…", optional Content-Type; paths may contain `{{variables}}`; incomplete rows get inline hints; files are read from disk only when sending and never copied into the project JSON). Binary picks a local file and stores it as base64 in the request JSON (20 MB limit, shows file name + size, restores the original bytes on send). Text lets you change Content-Type (default `text/plain`); JSON fixes `application/json`.

## Importing cURL and copying as cURL

**File → Import cURL…** (⇧⌘I) opens an import window: paste a `curl …` command, and it is parsed into a request appended to the collection of the currently selected request (first collection if nothing is selected, a new "Default Collection" if there are none), then selected automatically. Multi-line continuations, single / double quotes, `'\''` and `$'…'` escapes are supported, along with `-X`, `-H`, `-d/--data/--data-raw/--data-binary/--data-urlencode`, `-F` (text and `@file`), `-G`, `--json`, `-u`, `-A`, `-e`, `-I`, and more. Unsupported options (`-o`, `--proxy`, `--cookie`, `--cert`, …) are not errors — they are listed as notes in the window. `-u user:pass` becomes an `Authorization: Basic` header plus a reminder: plaintext (base64) will be stored in the project file, so consider turning it into a `{{variable}}` reference. Going the other way, the editor's top-right button, the sidebar context menu, and Edit → Copy as cURL (⇧⌘C) produce a shell-ready `curl` command with variables resolved against the **current environment** (single-quote escaping, line continuations with ` \`; a warning if an Authorization header is included; placeholder text with a note for binary bodies).

## GET requests with a body

macOS's network stack (URLSession / CFNetwork) rejects a **GET with a request body** before it is sent (`NSURLErrorDomain -1103`, "resource exceeds maximum size"); POST / PUT / PATCH / DELETE / OPTIONS / HEAD with a body are fine. tRequest **does not block sending** and does not add another network library to work around it (the network layer stays URLSession). It does two things instead:

- When the draft is a GET with a non-empty body, a small orange banner appears at the top of the request editor (Chinese / English following the app language) with two buttons: **Switch to POST & Send** (changes the method to POST and resends right away; the method change is autosaved as usual) and **Copy as cURL** (copies the request, resolved against the current environment, as `curl -X GET … -d '…'` so you can send a GET with a body from a terminal).
- When the send fails, the response area and history record the same plain-language note that explains the limitation and gives those two ways out (`GETBodyLimit`; Runner / CLI batch runs share the text). Other network errors still show the system message.

## Request history

Every send (success, HTTP 4xx/5xx, network failure, preparation failure) writes an entry to the project's `.trequest/history/history.json` (cancels are not recorded; `.trequest/` is gitignored). Each entry stores only the **request snapshot at send time** (URL / params / headers / body / auth reference) plus a result summary (status code, timing, size, environment, error message) and at most 4,096 characters of **response text preview** — never the full response body, so the history file doesn't grow with response size. The latest 200 entries are kept; the oldest are dropped.

**View → Show History…** (⇧⌘H) opens a dedicated History window: the left side lists method / URL / status code / timing / time, newest first, with a search field (⌘F) filtering by method, URL, status code, or environment; the right side shows the request snapshot and response summary. Context menu or buttons let you **Resend** (replays the snapshot against the **current environment** without touching the current draft; the result is recorded as a new history entry and shown in the main window), **Load into Editor** (adds the snapshot as a new request in the current collection, numbering duplicate names automatically; undoable with ⌘Z), **Delete Entry**, and **Clear History…** (with confirmation).

## Environments and variables

`{{variableName}}` in a request is replaced by the enabled variables of the current environment (URL / params / headers / body). Environments are edited in **Environment → Manage Environments…** and stored in the project's `environments/<id>.json` (tracked by Git); which environment is current is recorded per project in `.trequest/state.json` (not in Git). Undefined variables are flagged with a small hint above the request area and left as-is when sending; `{{cred:id}}` is resolved by the credentials vault (see below).

## Scripts and assertions (M3)

The request editor has two more tabs: **Scripts** and **Assertions**. Scripts are JavaScript (one pre-request and one post-request script); assertions are declarative rules. Both are stored with the request in `collections/<id>.json` (tracked by Git) and auto-save 0.6 seconds after an edit, like the body. On send the flow is: **pre-request script → resolve `{{variables}}` → send → declarative assertions → post-request script**, with results shown on the response's **Tests** tab (assertion ✓/✗, actual / expected, script errors, script logs); the status line also shows "Assertions 2/3 passed" or "Script error".

**Script API** (each run creates a fresh isolated sandbox with no file / network / process access; default timeout 2 seconds per script):

| Object | Available API | Where |
|---|---|---|
| `request` | read/write `method` / `url` / `headers` / `query` / `body` / `bodyEditable`; `getHeader` / `setHeader` / `removeHeader` / `hasHeader`, `getQuery` / `setQuery` / `removeQuery` / `hasQuery` | Pre-request script |
| `response` | `status` / `headers` / `getHeader(name)` / `body` (first 64 KB prefix only) / `bodyTruncated` / `bodyByteCount` / `durationMs` | Post-request script |
| `env` | `get` / `set` / `unset` / `has` / `all` / `keys` (environment variables; `set` applies to this request only and is not written back to the environment file) | Both |
| `context` | `get` / `set` / `unset` / `has` / `all` / `keys` (runtime context variables; values `set` here are kept for the next request) | Both |
| `assert` | `status(code?)` / `isOk()` / `jsonPath(path, expected?)` / `responseTime(maxMs)` / `header(name, expected?)` / `bodyContains(text)` / `fail(msg)` | Post-request script |
| `console` | `log` / `info` / `warn` / `error` (goes to the Tests tab's script log) | Both |
| `credential` | `credential(id)` returns the value of a credential from the local vault by ID (same value as `{{cred:id}}`) | Both |
| `require` | built-in modules only: `crypto-js` (CryptoJS subset: `SHA256` / `SHA1` / `SHA512` / `MD5`, `HmacSHA256` / `HmacSHA1` / `HmacSHA512`, `enc.Hex/Base64/Utf8`, `WordArray`), `crypto` (Node subset: `createHash` / `createHmac` / `randomUUID` / `randomBytes`), `assert`, `url` (`parse` / `format` / `resolve` / `URL`), `jsonpath` (`query`), `querystring` (`parse` / `stringify`); any other name (`fs` / `child_process` / npm packages…) throws with the list of available modules | Both |

- **Built-in modules**: `const CryptoJS = require('crypto-js'); CryptoJS.HmacSHA256(text, key).toString(CryptoJS.enc.Base64)`. The sandbox still has no file / process / network access; `require('fs')` and friends throw an error listing the available modules. Hash / HMAC input is capped at 4 MiB (over the cap errors out instead of truncating). An assertion failure from `require('assert')` is a script error at top level, or a failed `pm.test` case inside a `pm.test` callback.
- **Variable precedence**: `{{variables}}` resolve **runtime context > environment variables**; `{{cred:<id>}}` still goes only through the credentials vault.
- **Pre-request script errors** (syntax / runtime / timeout) **abort the send**, and the result plus the Tests tab show the script error and the log / context up to the failure. **Post-request script errors** don't affect the response already received; assertion results are kept.
- **Context variables (chaining)**: values written by a post-request script via `context.set("token", ...)` are stored in the project's `.trequest/state.json` (not in Git; restored across launches), and the next request can use `{{token}}` or `context.get("token")` in its pre-request script. Environment → Clear Variable Context or the "Clear context variables" button at the bottom of the Scripts tab clears them in one step.

Examples:

```js
// Pre-request script: add a header dynamically per environment (values from env.set are usable as {{...}} in this request too)
env.set("traceId", "req-" + Math.random().toString(36).slice(2));
request.setHeader("X-Trace-Id", "{{traceId}}");
request.setHeader("Authorization", "Bearer " + context.get("token"));
```

```js
// Post-request script: extract a token into context for the next request and assert along the way
var data = JSON.parse(response.body);
context.set("token", data.token);
assert.status(200);
assert.jsonPath("$.data.user.id");
assert.responseTime(2000);
```

On the Assertions tab, click "+ Add Assertion" to add declarative rules: status code equals / status code in range / status code is 2xx / JSONPath exists / JSONPath equals / header exists / header equals / response time under threshold (ms) / body contains text — fill in parameters per row and tick to enable. After sending they run in order and merge with `assert.*` from scripts (declarative first, scripts after).

## Credentials vault

Real credential values live only in a user-level encrypted vault at `~/Library/Application Support/tRequest/vault/credentials.json`: secrets for Basic / Bearer / API Key (plus OAuth2 tokens and configuration, and Custom HTTP credentials) are encrypted individually with AES-256-GCM (fresh random nonce, credential ID as additional authenticated data). The 32-byte master key lives in the system Keychain (service `io.github.gabinlin1990.trequest.vault`, account `master-key`). The project's `credentials/refs.json` holds only metadata — ID, name, type, injection location — and **never plaintext**; it travels with Git.

**Environment → Credentials…** (⇧⌘K) opens the Credentials window to create / edit / delete credentials (masked by default, with a "Show plaintext" toggle); the request editor's **Auth** tab references credentials from this project via the "Use credential" menu (or "New Credential…" / "Manage Credentials…"). On send they are injected automatically: Basic → `Authorization: Basic base64(user:password)`, Bearer → `Authorization: Bearer <token>`, API Key → a custom header (default `X-API-Key`) or a query parameter. **A hand-written header / param of the same name wins** (it is not overwritten; a note is recorded in the preparation result). If a credential was deleted or doesn't exist on this Mac, the request is sent as usual (without the auth header) and the request area shows "Unresolved credentials: id". `{{cred:<id>}}` works too: Bearer → token, API Key → key, Basic → `base64(user:password)`. Lookup is by credential ID, so changing a credential in one place (renaming, rotating the token) applies to every request that references it on the next send.

Two more credential types live in the same window: **OAuth2** (authorization code + PKCE — authorization endpoint / token endpoint / Client ID / optional Client Secret / Scopes / Redirect URI; authorization runs through the system `ASWebAuthenticationSession`, tokens are stored encrypted in the vault, refresh automatically 60 seconds before expiry, and the window offers Refresh / Clear / Test Fetch) and **Custom HTTP** (calls a token endpoint on a loopback address, 5-second timeout, 1 MB response limit, extracts the token and expiry via a template). On a 401 to a single HTTP request, if the request used an OAuth2 / Custom HTTP credential, the app forces a refresh and replays once (at most once, without re-running the pre-request script; collection runs / SSE / WebSocket do not retry).

## Running in Xcode (recommended)

Xcode 16 or later. There is no `.xcodeproj` in the repo — Xcode reads the root `Package.swift` directly.

1. **Open the project**: double-click `Package.swift` at the repo root in Finder, or run `open -a Xcode .` from the repo directory in a terminal.
2. **Run the app**: pick the `TRequestApp` scheme in the Xcode toolbar and press **⌘R**. Once it builds, the main window appears — a normal tRequest window (menu bar says tRequest, bundle id `io.github.gabinlin1990.trequest`).
3. **Run the tests**: pick the `tRequest-Package` scheme and press **⌘U**.
4. **(Optional) Package a double-clickable `tRequest.app`**: run `bash scripts/build-app.sh` in a terminal; the result lands in `build/tRequest.app` (direct variant). Add `--variant store` for the store sandbox variant (result: `build/tRequest-store.app`). Only needed if you want to copy it to `/Applications` or hand it to someone — for day-to-day development step 2 is enough.

If `swift test` in a terminal complains about missing XCTest, or `xed` / `xcodebuild` says "requires Xcode", the system default is still CommandLineTools — run this once:

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

## Command line

```bash
swift build                 # compile
swift test                  # run unit tests
bash scripts/test.sh        # compile + all tests (must pass before committing)
bash scripts/lint.sh        # static checks (secrets / banned patterns / script syntax / workflow YAML)
bash scripts/build-app.sh   # assemble build/tRequest.app (direct, local ad-hoc signed, no sandbox, for development)
bash scripts/build-app.sh --variant store   # assemble build/tRequest-store.app (store sandbox variant, no updater)
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md   # direct release build: build/release/tRequest-<version>.zip + appcast.json + install.sh (see docs/RELEASE.md)
bash scripts/make-release.sh --variant store --notes-file docs/RELEASE_NOTES.md   # store local-only zip: build/store-release/tRequest-<version>-store.zip (no appcast, no publish)
bash scripts/bench.sh       # performance benchmark: memory / CPU / response time (--headless skips GUI scenarios)
bash scripts/release.sh --dry-run   # one-shot release preview (bumps version / archives notes / builds / pushes; see docs/RELEASE.md)
```

### Headless self-test (`--self-test`)

```bash
.build/debug/TRequestApp --self-test                  # uses a temp directory, cleans up afterwards
.build/debug/TRequestApp --self-test /path/to/dir     # use a specific working directory (artifacts kept)
build/tRequest.app/Contents/MacOS/tRequest --self-test
```

No windows, no app activation, no network (it only connects to an in-process local HTTP server on 127.0.0.1): creates a project → checks `project.json` / `.gitignore` / folder layout → stores a collection and request → runs GET 200 / GET 404 / POST with a body, printing `PASS/FAIL` per line and `self-test: N/N passed`. Exits 0 when everything passes, 1 otherwise.

`scripts/test.sh` points `DEVELOPER_DIR` at `/Applications/Xcode.app/Contents/Developer` by itself, so the `xcode-select` switch above isn't needed for it; plain `swift build` only needs CommandLineTools.

### Running collections from the CLI (`tRequest run`)

A headless collection runner for CI / scripts: it reuses the same core as the Collection Runner window (`Runner.execute`, the assertion / script sandbox, `RunnerDataSource`, JUnit / JSON reports), opens no window and creates no `NSApplication`, and makes no network requests other than the target requests (and credential endpoints).

```bash
# Dev build binary (after packaging it lives at build/tRequest.app/Contents/MacOS/tRequest; symlink it as trequest if you like)
.build/debug/TRequestApp run /path/to/project
.build/debug/TRequestApp run /path/to/project --env staging --concurrency 8
.build/debug/TRequestApp run /path/to/project --collection smoke --request login,checkout
.build/debug/TRequestApp run /path/to/project --data rows.csv --junit out/junit.xml --json out/report.json
.build/debug/TRequestApp run /path/to/project --timeout 5 --stop-on-first-failure --quiet
.build/debug/TRequestApp --version
.build/debug/TRequestApp run --help
```

| Option | Description |
|---|---|
| `--collection <name-or-id>` | Run only this collection (default: all collections, in sidebar tree order) |
| `--request <name-or-id>` | Run only this request; repeatable or comma-separated (default: no filter) |
| `--env <name-or-id>` | Environment to run with (default: the environment last selected in `.trequest/state.json`, or none) |
| `--no-env` | Force no environment (mutually exclusive with `--env`) |
| `--data <csv/json path>` | Data-driven runs: CSV (header row) or a JSON array of objects; all requests run once per row (limits: 4 MB / 2000 rows / 64 columns) |
| `--concurrency <N>` | Concurrency, 1–32, default 4 |
| `--stop-on-first-failure` | Stop starting new items after a failure (unstarted items count as skipped) |
| `--timeout <seconds>` | Per-request timeout, default 60 |
| `--junit <out.xml>` | Write a JUnit XML report (parent directories created automatically) |
| `--json <out.json>` | Write a JSON report (`RunnerReport`, readable back with `RunnerJSONExporter.importReport`) |
| `--quiet` | Print only the final summary, no per-item lines |
| `--verbose` | Per-item lines plus assertion details / error details |
| `--no-color` | Disable ANSI colors (off automatically when output is not a terminal) |
| `--help` / `-h` | Show help (`tRequest --version` prints the version) |

Options accept both `--flag value` and `--flag=value`; everything after `--` is treated as positional. Results and summaries go to stdout, errors to stderr (CLI output is currently Chinese-only — Core strings are not localized yet, see `docs/I18N.md` §5; the sample below is verbatim):

```
✓ 登录 (42 ms) [200]
✗ 下单 (18 ms) [500] — 状态码 500 不在成功范围 200–399
汇总
  总数 2 · 通过 1 · 失败 1 · 跳过 0 · 取消 0
  成功率 50.0%（通过 1 / 执行 2）
  耗时 平均 30 ms · p70 42 ms · p95 42 ms
  状态码分布 200×1 · 500×1
  错误分类 status×1
  最慢 2 项
    #1  登录    42 ms  [200]  ✓
    #2  下单    18 ms  [500]  ✗
```

| Exit code | Meaning |
|---|---|
| `0` | All passed (no failed / cancelled items; a run with only skipped items counts as passed) |
| `1` | Run completed, but some items failed or were cancelled (including Ctrl-C / SIGTERM) |
| `2` | Usage / environment error: bad arguments, not a tRequest project, collection / request / environment not found, data source unreadable |
| `3` | Internal error: project failed to open (e.g. corrupt `project.json`), report failed to write |

Behavior guarantees:

- **Stateless**: by default the CLI **has no Cookie Jar** — it neither reads nor writes the project's `.trequest/cookies.json` (to reuse a login session, set a `Cookie` header or use a credential). Apart from the files named by `--junit` / `--json`, nothing is written (response temp files go to the temp directory and are deleted at the end).
- **Environment and context**: without `--env`, it uses the environment last selected in `.trequest/state.json`; the initial context variables come from the runtime context stored in the same state file (same as the GUI restores).
- **Inheritance**: collection / group variables, default headers, and default auth apply per the inheritance rules (same as the Collection Runner window).
- **Credentials**: read from the user-level vault (the same one the GUI uses, `~/Library/Application Support/tRequest/vault/`, master key still in the Keychain); OAuth2 / Custom HTTP credentials refresh their token before the run.
- **Entry interception**: the process only takes the CLI path when the first argument is `run` / `--version` / `--help` / `-h` / `help` / `version`; no arguments (Finder / Xcode ⌘R), Finder's `-psn_…`, and `--self-test` behave as before (GUI / headless self-test).
- **Sandbox**: direct dev / release builds (`scripts/build-app.sh`, `make-release.sh --variant direct`, non-sandboxed) and `.build/debug/TRequestApp` can run the CLI directly; the store variant (`--variant store`) is an App Sandbox build, where CLI file access to user directories is restricted by the sandbox (ship the CLI with the unsandboxed direct build).

## Updater (AppUpdater)

In-app updates use the self-maintained [AppUpdater](https://github.com/gabinlin1990/AppUpdater) package (separate repo; `AppUpdaterCore` pure logic + `AppUpdaterUI` AppKit panels, Apache-2.0) instead of Sparkle.

- **How it's pulled in**: `Package.swift` uses a versioned URL dependency `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", exact: "0.2.0")`, pinned to an exact commit by the committed root `Package.resolved` (currently `0.2.0` / `8e89002`). After cloning this repo, plain `swift build` / `swift test` works — no local AppUpdater checkout needed.
- **Other dependencies (same author, zero third-party runtime dependencies, pinned by `Package.resolved`)**:
  - [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0` (`7cd2c62`): process watchdog (configuration / policy / state files / LaunchAgent registration / same-binary watchdog loop); AppUpdater `0.2.0` also depends on it (stops the watchdog before an update swap).
  - [AppHelper](https://github.com/gabinlin1990/AppHelper) `0.1.0` (`11ab680`): entry / JSON Lines / lifecycle skeleton for the `--settings-helper` child process.
- **Editing AppUpdater alongside tRequest**: don't change `Package.swift`; at the repo root run `swift package edit AppUpdater --path ../AppUpdater` to switch to local path edit mode, then `swift package unedit AppUpdater` to switch back — or temporarily point the dependency at `.package(path: "../AppUpdater")` (revert before committing).
- **Configuration**: `Sources/TRequestApp/UpdateSupport.swift`. Its values must match the release scripts: signing domain tag `tRequest-appcast-v1` (`APPCAST_SIGNING_TAG` in `scripts/make-release.sh`), the Ed25519 public key (`scripts/appcast-public-key.txt`), the GitHub source `gabinlin1990/tRequest` (`REPO` in `scripts/release.conf`; Gitee is left empty for now) and Team `47P7D42GZW`. `Tests/TRequestAppTests/UpdaterConfigTests.swift` checks these against the script files.
- **Entry points**:
  - Menu tRequest → Check for Updates… (below "About tRequest" in the app menu): calls `AppUpdaterSupport.shared.checkForUpdates()`. The checking HUD, the new-version / release-notes panel, the download progress panel, and install-and-relaunch all come from AppUpdaterUI — tRequest draws no update windows of its own.
  - **No automatic check at launch by default** (launch makes no network calls: the first network use initialises CFNetwork and was measured at about +30 MB on a cold start — see `docs/MEMORY.md` §5.3). Once you turn on "Check for updates automatically" in Settings, it calls `autoCheckIfDue()` 1.5 seconds after launch (at most one automatic check per 24 hours; silent if up to date or on failure). First run writes "don't auto-check" into the preference snapshot (`autoRemindersDisabled` in `tRequest.update.preferences.v1`).
  - Settings (⌘,) → Updates: the "Check for updates automatically" switch (**off by default**; turning it on takes effect on the next launch, turning it off stops automatic checks, manual checks always work), the current version, and a Check Now button. Preferences are stored in `UserDefaults` under `tRequest.update.preferences.v1`, last check time under `tRequest.update.lastCheckedAt` (both managed by AppUpdater's `UpdatePreferencesStore` / config prefix `tRequest.update`).
- **Dependency debugging (DEBUG builds only)**: `-TREQUESTAppcastURL http://127.0.0.1:.../appcast.json` points at a local fake feed (loopback addresses only); local ad-hoc builds (`build-app.sh`) may install an equally ad-hoc new build in DEBUG. Release builds stay fail-closed.
- **Direct variant only**: the store variant (`-D TREQUEST_STORE`) compiles out `UpdateSupport.swift` together with the menu item, Settings section, and launch auto-check — no update entry points, no update checks (see `docs/DISTRIBUTION.md`).
- `Config/Info.plist` needs no `SUFeedURL` (all update parameters live in code). Signing / appcast / uploading are covered in `docs/RELEASE.md`.

## Process watchdog (direct variant)

**The Settings window runs in a separate process** (Settings… ⌘, lazily launches a `--settings-helper` child that exits when the window closes): the main process never owns a settings window, and that memory is returned on close. Settings still live in local preferences, so changes such as the interface language take effect immediately (see `docs/SETTINGS-HELPER.md`).

The direct build turns on **"reopen automatically after an unexpected exit"** by default (Settings → Process Watchdog to turn it off): after a crash or a force-quit (including `kill -9`), a lightweight watchdog registered with the system `launchd` (`SMAppService.agent`, same binary in watchdog mode, no UI initialised) cold-starts the app again. **A normal quit (⌘Q), an update hand-off, and shutdown/logout never trigger it.** Three abnormal exits within 60 seconds pause auto-recovery until the next manual launch. Reopening is a plain cold start: unfinished requests, drafts, and connections are not restored. The store variant has no watchdog and no such setting. See [`docs/WATCHDOG.md`](docs/WATCHDOG.md) for the mechanism, file locations, and how to turn it off.

## Open source and license

tRequest is open source under the [Apache License 2.0](LICENSE); all core features are free and open source. The commercial boundary for later paid features (parallel batch testing, data-driven Runner, report export, credential audit, etc.) is described in section 4 of `docs/PRD.md`.

### Acknowledgements

- In-app updates, the process watchdog, and the settings helper use the separate open-source projects [AppUpdater](https://github.com/gabinlin1990/AppUpdater), [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog), and [AppHelper](https://github.com/gabinlin1990/AppHelper) (all Apache-2.0, same author); apart from that there are no third-party runtime libraries — networking, scripting, cryptography, and Git all go through system frameworks and `/usr/bin/git`.
- The app icon is drawn offscreen with CoreGraphics by `scripts/make-icon.swift` in this repo (`swift scripts/make-icon.swift` regenerates `Config/AppIcon.icns`).

[Apache License 2.0](LICENSE) © 2026 gabinlin1990
