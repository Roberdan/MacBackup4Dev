# Website backup ("Siti web") — design and work plan

Status: approved design, implementation in stages on branch `card/261231-102152`.
CLAUDE.md rules and invariants win over this document. If they conflict, stop and report.

## Goal

An optional feature that saves a full, read-only copy of a public website, with no credentials,
complete and structured enough for an AI agent to rebuild one page, one section or the whole
site later, even if the original is gone. The core is generic; a Squarespace adapter extracts
the richer data Squarespace 7.0 exposes publicly. The first real target is a Squarespace 7.0 site
of about 1,600 pages (about 1,400 in the sitemap, about 200 more reached by internal links,
about 4,500 files, about 1 GB). **No site name is ever hard-coded, committed or used in fixtures:
sites live in the user config; tests use `example.com` / `example.org` on a local mock server.**

## Hard rules

1. **Read-only.** Only `GET` and `HEAD`, only public pages. No login, cookies, API keys or saved
   sessions. Never request a `/config` or `/api` path. Never submit a form. No code path writes to a
   site. All network traffic of the feature goes through one type, `SafeFetcher`; a test proves
   only GET and HEAD reach the mock server.
2. **Public repository.** Never commit site content, real snapshots, panel exports, form data or
   secrets. Fixtures are synthetic.
3. **Never harm the Mac backup.** A crawl never runs inside `BackupEngine.run` or `prepareAndRun`,
   never holds or waits for `DestinationLock`, never extends, blocks or fails a backup, never makes
   a snapshot incomplete.
4. **Be gentle.** One request at a time, ~1 request/second by default (`rate`), honouring
   `robots.txt` (`Disallow` for our user agent or `*`, and `Crawl-delay` when larger than our delay).
   On 429: honour `Retry-After` (seconds or HTTP date), otherwise back off starting at 60 s and
   doubling (cap 15 min). After 5 consecutive 429s: stop, keep progress, resume later. Honest
   User-Agent: `MacBackup4Dev/<version> (website backup; read-only)`. A previous fast crawl of the
   target caused 429s and disrupted the owner's admin work: this rule is not negotiable.
5. **Downloaded content is untrusted.** It is never executed except inside the isolated renderer
   (below). Block path traversal, oversized files (default cap 200 MB per file, 5 GB per site), and
   requests to private, loopback, link-local, multicast or unspecified addresses, checked on every
   hop of a redirect and on the resolved addresses (DNS). Residual risk: DNS rebinding between the
   check and the connection; documented, not solved.
6. **No external dependencies.** Swift, Foundation, WebKit, Network, CryptoKit. `-warnings-as-errors`
   stays on; macOS 14 target.

## Architecture

Two decoupled steps.

1. `WebsiteCapture` crawls on its own schedule, in its own process (CLI `website backup`), into a
   local archive:
   `~/Library/Application Support/MacBackup4Dev/Websites/<site-id>/`
   (not `~/.local/share`: it is in the default exclusions).
2. `<site-id>/current/` is added as an ordinary backup source **after its first complete crawl**
   (config re-read with `freshConfig()`, never the config loaded at launch). Hard links,
   encryption, retention, NAS and the snapshot browser then work with no new storage code; history
   comes from the snapshots.

### Archive layout (inside `current/`)

Paths never use names taken from the site. The user's exclusion patterns include `downloads`,
`models`, `log`, `logs`, `sessions`, `backups`, `blobs`, `registry`, `tmp`, `temp`, `*.db`,
`*.sqlite`, `*.old`, `*.bak`, `*.jsonl`, `*.log`, `*-cache`, `*-profile`, `dist`, … A page at
`/downloads` would vanish from the backup silently. Therefore:

```
current/
  manifest.json            generation id, crawl start/end, counts, per-file SHA-256 list, adapter, tool version
  site/                    robots.txt.txt, sitemap/*.xml.txt, navigation.json, redirects.json, languages.json,
                           settings.json (public Squarespace website/websiteSettings/template), styles/, code.json
  index.json               URL → page id, slug, title, parent, order, status (ok/404/offsite/removed)
  pages/<id>/              id = first 32 hex of SHA-256(normalized URL)
    raw.html.txt           raw HTML, unmodified
    raw.json.txt           raw ?format=json, unmodified (Squarespace only)
    page.json              normalized page (below)
    shot-desktop.jpg, shot-mobile.jpg
  assets/<aa>/<sha256>.<ext>  each file stored once; ext from a safe allow-list, else "bin"
  assets.json              sha256 → original URLs, content type, size, uses (page id + block id)
  removed/<YYYY-MM-DD>/pages/<id>/   pages gone from the site, moved here with the date, never deleted silently
```

Volatile values (crawl times, durations) live only in `manifest.json`. A test runs every path of a
generated archive through the real `ExcludeFilter` (mandatory + the default config patterns) and
fails on any excluded path. No `.sqlite`/`.db` files are used for data that must survive.

### Unchanged files stay byte-identical

Raw HTML/JSON may carry values that change on every request. For each file we compute a
*normalized fingerprint* (raw bytes with known volatile fields masked: nonces, CSRF/crumb tokens,
render timestamps, cache-busters; the adapter lists them). If the fingerprint equals the previous
crawl's, the previous file is kept byte-for-byte with its mtime. So `HardLinker` (size + mtime)
reuses it in the next snapshot. A second crawl of an unchanged site rewrites nothing except
`manifest.json`.

### Staging and swap

- The crawl writes to `<site-id>/staging/` (outside the configured source). Unchanged files are
  hard-linked from `current/` into `staging/` (same volume). Never a clone flag, never `copyfile`
  with `COPYFILE_CLONE`.
- Progress is saved in `staging/.progress.json` (queue, done set, failures, 429 state) so an
  interrupted crawl resumes (`--resume`, and automatically next time). `current/` is untouched
  until the swap.
- At the end: validation (counts, page-count drop check, manifest), then one atomic directory
  exchange `renamex_np(staging, current, RENAME_SWAP)`; the old tree becomes `previous/` and is
  removed after the next successful swap.
- The swap is postponed while a Mac backup is running (status file `running` or a live
  `BackupLockFile` holder) and retried every minute for up to 6 hours; the crawl never takes or
  waits on `DestinationLock`. If a backup starts inside the swap instant, `manifest.json`
  (generation + per-file hashes) lets `website verify --snapshot S` detect a mixed copy.
- **Page-count drop:** if a crawl finds more than 5% fewer pages than the last complete one, the
  swap is refused, `current/` is kept, the staging is kept for inspection, and a warning is raised
  (status + notification in the app).

### Crawl

- Seeds: `robots.txt` (sitemaps listed there), `/sitemap.xml` (and sitemap indexes), the home page.
- Discovery: internal links (`a[href]`, canonical, hreflang alternates, pagination), same host and
  `www`/apex variant only; asset references (img/srcset/source, link rel=stylesheet/icon/preload,
  script src, CSS `url()`, `@font-face`, PDFs and other files linked).
- Assets from the site's CDN hosts are allowed (adapter-provided allow-list, e.g. Squarespace CDN
  hosts); other third-party hosts are recorded as embeds, not downloaded.
- Old links returning 404 or leaving the site are reported in `index.json`, never fatal.
- Malformed HTML/JSON is recorded as a page warning, never fatal.
- `--only PATH` limits the crawl to a path prefix; `--max-pages N` limits page count (used for the
  first live run: 10 pages).

### Squarespace adapter

Detects Squarespace (generator meta, `Static.SQUARESPACE_CONTEXT`). Adds:
- `?format=json` per page (raw kept), from which: item body, tags, categories, author, dates,
  SEO/social fields, collection type, excerpt, featured image.
- Public site settings from the JSON (`website`, `websiteSettings`, `template`), no panel data.
- Blocks from the HTML: ordered list with type, id, grid position, text as HTML and Markdown,
  links, embeds, images (alt, caption, focal point), buttons, form fields as a visitor sees them.
  Most block settings are not in public HTML: record `"settings": null, "settingsKnown": false`.
  Never guess.
- Images fetched with `?format=original`; verify full resolution against the srcset widths and
  record the result.
- Volatile-field list for fingerprints.

### `page.json` (normalized)

title, url, slug, collection + type, dates (published/updated as given), author, tags,
categories, excerpt, SEO (title, description, canonical, robots), social (og/twitter), featured
image, language and alternates, ordered `blocks[]`, links, embeds, asset references (sha256), and
`unknown[]`: every field the public site does not give.

### Screenshots (isolated renderer)

WKWebView with `WKWebsiteDataStore.nonPersistent()`, rendering the **archived** HTML with a
`WKContentRuleList` that blocks every network load except the local archive (assets are rewritten
to local files in a temporary render copy; nothing outside the archive loads). JavaScript runs
only inside WebKit's sandboxed web content process, with the network blocked, so page scripts
cannot send requests, post forms or ping analytics. Desktop 1440 px and mobile 390 px, full page.
Retaken only when the page fingerprint changed. Known limit: lazy-loaded images and third-party
widgets may render incomplete; recorded per page in `unknown[]`/GAPS.

### Panel kit (level 2, optional, manual)

The public site cannot give panel settings, custom CSS source, exact code-injection fields,
drafts, password-protected pages, block settings, form notification targets, domains/DNS,
permissions or form responses. The UI and README say so plainly; never "complete" for it.

`website import-panel <folder> --site NAME` accepts:

```
panel-kit/
  manifest.json        date, who captured it, sections with status
  site-settings.json   language, time zone, SEO, social, blog, cookies
  design/              custom CSS, site styles, screenshots
  code-injection/      header, footer, lock page, per-page
  pages/               per-page settings, hidden and draft pages
  forms.json           fields, storage, notification address; NO responses
  redirects.txt        URL mappings
  domains.json         domains and DNS records
  integrations.json    connected services, names only
  exports/             official exports (e.g. Squarespace XML)
```

Validated on import; each section shown as captured / partial / missing / older than 90 days.
Tokens, passwords and private keys are detected, redacted, and listed where they must be re-entered.
Form responses and donor data are refused. Accepted only if the backup destination is encrypted,
or after explicit confirmation (`--confirm-unencrypted`).

### Rebuild export

`website export [NAME] [--page PATH | --section PATH | --all] [--snapshot S] --to DIR` writes a
self-contained folder: `REBUILD.md` (dependency order: settings, design and CSS, fonts and logo,
assets, collections, pages, blog posts, navigation, forms, code injection, redirects, SEO, domain
last; checkpoints; human approval before publishing), `site.json`, `pages/<slug>/page.json` with
HTML, Markdown, screenshots and only the needed assets (readable names here only), per-page
`acceptance.json` (text, links, image count, alt text, SEO, reference screenshot), `GAPS.md`
(everything unknown, no invented values), platform-neutral content, optional WordPress WXR for
blog posts marked EXPERIMENTAL. The app never writes to the site.

### Offline preview

`website preview` serves an archive (or a snapshot's copy) on `127.0.0.1` only (Network
`NWListener`), with third-party scripts removed.

## Interface

CLI (style of `CLIHandler`):

```
website add <url> [--name NAME]        website list | remove <NAME>
website backup [NAME] [--resume] [--rate N] [--only PATH] [--max-pages N] [--scheduled]
website status [NAME]                  website verify [NAME] [--snapshot S]
website diff [NAME] --from S --to S    website preview [NAME] [--snapshot S]
website import-panel <folder> --site NAME
website export [NAME] [--page PATH | --section PATH | --all] [--snapshot S] --to DIR
```

`--scheduled` skips on battery (like scheduled backups). Weekly by default, own LaunchAgent label
(`ScheduleManager` is tied to one label: add a second, parameterised registration, do not reuse it).

UI (Italian, small, consistent with the app): a "Siti web" tile in the menu opens a window that lists **one or
more sites**. Each row is one site, with its own:
- state, always two: "Contenuti pubblici" (last complete copy, pages and files, warnings, whether the Mac backup
  saves it, copy running / paused / waiting / refused for a page drop) and "Impostazioni del pannello" ("Non
  importate" until stage 7; never "complete");
- frequency: settimanale, giornaliera, spenta;
- actions: "Esegui ora", "Sospendi" / "Riprendi", "Esporta per ricostruire" (stage 8), "Rimuovi" (keeps the copy unless
  the user ticks the option to delete it and confirms), "Accetta…" after a page drop.

"Aggiungi sito" asks for an address and an optional name, and contacts nobody. The state of the Mac backup never
changes because of a site: one that needs the user is one small line in the menu. UI work follows the
`apple-designer` skill and the popover rules in CLAUDE.md (check with `measure-menu` and `render-websites`).

Config: the hand-written TOML parser has no `[[tables]]`. One section per site:

```
[website.<name>]
url = "https://example.com"
rate = 1.0
schedule = "weekly"
enabled = true
```

Older configs without such sections behave exactly as before: no crawl, no network request, no
new folder. `ConfigManager` must round-trip the sections.

## Tests

All against a local mock HTTP server (`MockSiteServer`, in-process, 127.0.0.1). The private-address
policy is strict by default and can be relaxed **only** through an injected test boundary, never
from config. Cover: 429 with and without Retry-After, timeouts, resume, atomic swap, a Mac backup
running during a crawl (backup result unchanged, swap postponed), unchanged files hard-linked
across two snapshots, page-count drop, redirects off-site and to private addresses, 404s,
malformed JSON, path traversal, Unicode and case collisions, duplicate assets, secret redaction,
export of one page and of the whole site, every archive path vs `ExcludeFilter`, and proof that
only GET and HEAD are ever sent. Register new tests in `tests/TestRunner.swift` under a `Website.`
prefix; `./run-tests.sh Website.` runs them.

Test venue: locally only targeted runs (`nice -n 19 ./run-tests.sh Website.`); the full suite runs
in GitHub CI on the branch.

## Stages (one or more small commits each; build + targeted tests green before the next)

1. **Config and archive**: `[website.*]` parse/write round-trip; `WebsiteArchive` (layout, ids,
   asset store, manifest, fingerprints, staging with hard-link carry-over, swap with backup
   postponement, removed/, page-drop guard); exclusion test.
2. **Crawler**: `SafeFetcher` (GET/HEAD only, no cookies/cache, address policy, redirects, size
   caps, rate, robots, 429 policy), `WebsiteCrawler` (seeds, discovery, resume, `--only`,
   `--max-pages`), `MockSiteServer`, tests.
3. **Squarespace adapter**: detection, JSON, blocks, images original, volatile fields, `page.json`.
   → **Live run gate: Roberto approves a 10-page run before any request to a real site.**
4. **Screenshots**: isolated renderer, change-only retakes.
5. **CLI**: all `website` commands, second LaunchAgent, `--scheduled` battery skip.
6. **UI**: "Siti web" section.
7. **Panel kit**: import, validation, redaction, encryption gate.
8. **Export**: rebuild package, acceptance, GAPS, WXR experimental, preview server.

Then README + CLAUDE.md updates. → **Full crawl gate: Roberto approves; run at night.**
No merge, tag or release without Roberto's explicit OK.

## Done means

- One verified full archive, inside a normal complete Mac snapshot.
- A second crawl that rewrites nothing that did not change.
- Interrupt and resume proven; a Mac backup during a crawl proven unaffected.
- Rebuild drill: export one blog post and one complex page; a fresh agent rebuilds both as local
  HTML using only the export folder; compared with the screenshots; honest report of what could
  not be rebuilt.
- `GAPS.md` reviewed with Roberto.

## Implementation notes (stage 1)

- `site-id` is the page-id formula applied to the site's address, so it does not depend on the name
  in the config. The normalized URL ignores http/https, `www.`, the default port, the fragment
  and one final slash; case and the Unicode form of the path stay significant. Changing the formula
  would orphan existing archives (a test fixes one value).
- `rate` is limited to 2 requests/second. Invalid sections are kept in the file and reported by
  `Config.websiteSites()`.
- `.progress.json` stays in `staging/` until just after the exchange: it tells a crawl in progress
  from an old copy after a crash. `.lock` and `.partial/` sit beside the trees, never in `current/`.
- "Running" in the status file with a reachable destination and no live marker is a crashed
  backup and does not postpone the exchange; with an unreachable destination it does.
- Pages whose URL is in `failures` or still in `queue` are carried over, not treated as removed. For
  `--only`, the crawler must call `carryPage` for every page outside the prefix, and `carry` for the
  `site/` files it does not fetch again.
- A removed page keeps the assets it used. Assets nobody uses any more leave `current/` (the
  snapshots keep them). HTML and scripts linked as assets are stored as `.bin`.
- A page drop over 5% can be accepted: `WebsiteStaging(acceptingRefused: true)` then
  `finish(acceptDrop: true)`. The CLI and the app need a command for it, or a site that really
  shrank would be refused at every crawl.

## Implementation notes (stage 2)

- `SafeFetcher` never follows a redirect: it returns it, and the crawler asks for the next hop as a
  new request (same checks, pace and robots.txt). `Boundary` replaces the resolver, the connection
  target and the clock; it cannot switch the checks off.
- robots.txt is read again at every run, one per host (asset hosts included). If the site's own cannot
  be read (timeout, 5xx) the crawl pauses; for an asset host, its files are reported as failures.
- 503 with `Retry-After` counts as 429. A wait over one hour ends the run with progress saved.
- Five network errors or 5xx in a row: the home page is asked; if it fails too, the crawl pauses and
  those pages are not failures. Otherwise a page is retried once at the end of the queue.
- A page of the last copy that nothing links any more is asked directly before being called removed.
- `maxPages` counts every page address asked, whatever the answer; default 20,000. With `only` or a
  limit, unvisited pages are carried over. `manifest.complete` is false only for a first copy cut short:
  add `current/` to the Mac backup only when it is true. The 5 GB limit ends a crawl in the same way.
- An interrupted whole crawl is not discarded for an `--only` one (`wholeCrawlInProgress`; `restart`
  overrides). An interrupted `--only` crawl is discarded by a different request.
- Progress is saved every 25 requests and at every stop: a kill repeats at most those.
- A file that the server lost but a page still uses is carried over and listed in `failures`.
- Third-party resources are in `embeds` of `page.json`.
- Not done: gzip-compressed sitemaps (reported as damaged), conditional requests (`If-None-Match`): an
  unchanged site is downloaded whole at each crawl, though nothing is rewritten.
- To check before stage 3: whether the target's robots.txt disallows `?format=json`. If it does, the
  crawler refuses those requests, as rule 4 demands, and the JSON of the adapter is not available.

## Implementation notes (stage 3)

- The markup and JSON names the Squarespace adapter knows come from general knowledge of the platform and
  are tested only on invented pages: **the first 10-page live run must confirm them**, the volatile fields above all
  (crawl the same pages twice: only `manifest.json` may change).
- `robots = "respect" | "owner-override"` in `[website.<name>]`. The override waives only `Disallow`, only for the
  site's host and its `www` twin. `manifest.robots` holds the policy and how many requests it let through; the
  report says it too. With `respect` and `?format=json` disallowed, the data come from the HTML (the page carries part
  of them in a script); the rest is in `unknown[]` with reason `robots`, and it is not a failure.
- Conditional requests: ETag and Last-Modified are in `manifest.known` (in the progress file during a crawl), **not in
  `index.json`**: a server may change them with the content unchanged, and only the manifest may change at every crawl.
  A version is sent only when the local file still matches its hash. robots.txt is always read whole.
- `unknown[]` holds `{field, reason}`: `robots`, `not-public`, `missing`, `unavailable`, `unreadable`, `needs-javascript`.
- The page is a flat tree in `WebsiteHTML` (no recursion, bounded searches): nested or broken pages cannot stop a crawl.
- Images: `format=original`, then `2500w`, then the bare address; all sizes of one image are one download and every
  address in `page.json` leads to that file. `resolution.isConfirmed` needs the original *and* a width not below the
  declared one (`data-image-dimensions`, else the widest `srcset`). Sizes are read by hand from the first bytes.
- Not requested on Squarespace: lists by `tag`, `category`, `author`, `month`, `view`, and `format=rss`. They repeat items
  already saved, and with the override they would be thousands of requests. `?offset=` pages are read.
- Files of `site/` are rebuilt from the saved pages at the end of each crawl, carried ones included. Translations are only
  those declared with `hreflang`. `parent` is the declared collection, else the nearest saved page above in the address.
- `site/styles/` stays empty: style sheets are ordinary assets, listed in `site/code.json`.
- Not done: videos hosted by Squarespace (served in pieces by a script); their data are kept in the block settings
  when the page publishes them.

## Implementation notes (stage 5)

- `CLIWebsite.swift` holds the commands; `WebsiteCommand` has the network, power, launchd and notifications as properties for
  the tests. Unknown options are refused: a mistyped `--max-pages` must not start a crawl of the whole site.
- The manifest also has `wholeCrawlAt` (an `--only` crawl refreshes the copy, not this date), `warnings` and `failures`: the
  progress file that held them goes away with the exchange, and `status` needs them.
- An interrupted crawl always goes on by itself. `--resume` goes on *only* if there is one, with the path it had.
- `current/` enters the backup sources once, after the first complete copy. If the user takes it out later, it is not added
  again: every summary and `status` say that the copy is not saved, and how to add it.
- `accept-drop` publishes exactly what was refused. It still asks the site for robots.txt (stage 2), so the site must answer.
- `remove` keeps the archive and its backup source; `--delete-archive` is a preview without `--yes`, and is refused during a
  Mac backup or a crawl.
- One job, `com.roberdan.macbackup4dev.websites`, serves all sites. It starts as often as the most frequent enabled site
  asks (weekly by default, Sunday at 3:00), never at login; less frequent sites wait for their turn. After changing `schedule`
  in the settings, run `website schedule on` again (`show` says so).
- `verify --snapshot` cannot tell a mixed copy from a damaged one: it reports the files that differ from the manifest.
- For stage 6: the app refreshes the registration of the backup job after an update, not yet the one of this job; and a
  weekly run skipped on battery waits a week (the Mac backup has a catch-up in the app). Nothing keeps the Mac awake
  during a crawl.

## Implementation notes (stage 4)

- `WebsiteRenderCopy` makes the temporary copy, `WebsiteRenderer` draws it, `WebsiteScreenshots` decides which pages need it.
  The copy is in `.partial/` beside the trees: files are hard links to the archive, pages and style sheets are rewritten.
- **WebRTC gets past content rules**: measured on macOS 27, a page sent UDP packets with every rule active. A script that runs
  before the page, in every frame, takes `RTCPeerConnection` away. A Content-Security-Policy in the copy is a second barrier for
  requests and forms. The test first shows that the same page does reach the server when nothing stops it.
- Not measured: DNS lookups a script may cause by itself (`dns-prefetch`). The ones written in the page are taken out.
- One screen at a time, and not one full-height picture: WebKit paints only the visible part of a page that is in no window, and a
  view as tall as the page would stretch everything sized in `vh`. Fixed elements are drawn once, in the first screen.
- No window also means no animation frames: `requestAnimationFrame` is played by a timer.
- Videos and sounds are left out (`screenshots.media`), frames are empty boxes, a page over 16,000 px is cut (`screenshots.bottom`).
- `page.json` has `screenshots` (hash of the page and its files, sizes, images not loaded, hosts left out); `unknown[]` has a
  `screenshots.*` entry for each thing missing. A failed picture is a warning of the page and is tried again at the next crawl.
- Three failed pages in a row: a blank page is tried; if it fails too, no more pictures in that crawl. The same under 5 GB free.
- A changed page without a new picture (`--no-screenshots`, a failure) loses the old one: it would show something else.
- The renderer needs the main thread and a graphical session. In the app, run the crawl as a separate `website backup` process.
- WebKit keeps a small list of trackers from Apple in `~/Library/WebKit/<bundle id>/`. The tests give it a temporary home.
- To check at the first live run: size of the pictures (two per page, not in the 5 GB limit of the crawl; measured in
  "fix 2" below), time per page, and pages whose content is inside an element that scrolls by itself (only
  the first screen is drawn).

## Implementation notes (stage 6)

- `WebsitesView` (window), `WebsitesModel` (actions), `WebsiteOverview` (state of a site from its files, and the catch-up
  rule), `WebsiteProcess` (own process, power assertion). The window changes the settings through `WebsiteCommand`, so app
  and CLI have the same rules. Files are read off the main thread, and only when they changed.
- A copy started by the app is `website backup NAME` in its own process. Measured on macOS 27: a child started with
  `Process` goes on when the app quits, so "Esci" does not stop it. The app finds it again through the site's `.lock`,
  which now holds the process number.
- An app update waits for the end of a copy: it runs from the bundle that would be replaced. The Mac backup never waits.
- "Sospendi" leaves `.paused-by-user` beside the trees: the catch-up respects it, the next run (also the scheduled one)
  forgets it. If launchd is copying all the sites, "Sospendi" ends that whole run.
- Catch-up: job on, wall power, Mac idle, no site being copied, last whole crawl older than the interval plus 2 hours. One
  start every 30 minutes, and 6 hours before the same site again. Never for a first copy, a page drop or a suspended copy.
- The frequency is per site, the job is one. A change during a scheduled copy is saved at once and reaches the job when the
  copy ends. A site added from the CLI does not switch the job on: the window says so and offers "Attiva".
- The registration of the job is refreshed once per launch of the app, with what the settings ask at that moment.
- The power assertion is held on battery too, when the user starts a copy by hand. It does not prevent sleep with the lid closed.
- `progress.crawl.pause` keeps the reason of the last stop, for the window.
- To check in the installed app: the click on "Esegui ora" up to the end of a real copy, notifications included.

## Implementation notes (stage 7)

- `WebsitePanelKit` (reading, checking, storing), `WebsiteSecrets` (secrets), `WebsitePersonalData` (answers and people), `WebsitePanel`
  (what was imported, and its words). `import-panel` contacts nobody, and may come before the first copy of the site.
- The import is `current/panel/`: `manifest.json`, `REENTER.md`, `files/<32 hex of the name in the kit>.<ext>`. The manifest of the copy does
  not list it: the import has its own list of hashes, and `website verify` checks both. Every crawl links it into the new copy just
  before the exchange, so an import made while a crawl was suspended is not lost.
- It is refused while the site is being copied or the Mac backup runs. The Mac backup saves it once `current/` is a source, that is after
  the first complete copy.
- "Encrypted" means that the snapshots go inside the encrypted image. If they stop doing so later, `status` and the window say it.
- `manifest.json` of the kit: `{"date": "2027-01-31", "sections": {"design": "captured", "pages": {"status": "partial", "date": "…"}}}`. A section
  the kit says nothing about is "partial": files prove that something was captured, not that all of it was. Without a date, the newest
  file of the section counts. The age is worked out when it is shown, not at the import.
- One link that leaves the kit refuses the whole import; a link that stays inside is not followed and is listed. A refused file never stops the others.
- Accepted files: texts, JSON, XML, CSV, pictures and fonts. Archives, PDF and Office documents are refused: what they hold cannot be checked.
  JSON is written again from its values. HTML and scripts become `.txt`.
- A value taken out of one file is searched in all the others and in the file names (if 8 characters or more, not only letters).
- `forms.json` passes by an allow-list of names. An unknown name refuses the file and is said, when it is a plain word.
- Visitors' e-mail and IP addresses in the comments of a WordPress-style export are taken out, counted, and not among the values to type again.
- **Limits of the search**: a password in the middle of a sentence, a column of passwords in a CSV, and everything a picture shows are not
  recognised. The command and `REENTER.md` say that pictures are not checked. Names of people without an address may pass outside `forms.json`.
- Measured: 11 seconds for a 16 MB export (limit 64 MB). The layout of real kits and exports is still to be tried.

## Implementation notes (stage 8)

- `WebsiteCopy` reads a finished copy (on this Mac or in a snapshot), checking every file against the manifest. `WebsiteExport` writes
  the folder, `WebsiteGaps` holds `GAPS.md` and `REBUILD.md`, `WebsiteWordPress` the WXR file, `WebsitePreview` the server.
  `WebsitePageRewriter` came out of `WebsiteRenderCopy` and now serves pictures, export and preview.
- **No script at all in the preview and in `page.html`**, not only the third-party ones: rule 5 allows downloaded code only in the isolated
  renderer, and here it is the user's own browser. The code found is in `site.json`.
- Without `--page`, `--section` or `--all` the whole site is exported. A section is what is under its address, plus the pages whose
  `parent` leads there. `--page` also gives the last version of a page gone from the site.
- `--to` must not exist or be empty, and its parent must exist. The folder is prepared beside it, readable only by the user, and renamed at the end.
  Refused inside the archives and the backup destination.
- `--snapshot` accepts only snapshots marked complete. If another crawl replaces the copy during an export, the export fails and says so.
- A damaged file is left out and written in `GAPS.md`; so is a page, unless it is the only one asked for.
- `acceptance.json` is about the page's own part (its blocks), not menus and footer. `text.plain` is there beside its hash: a hash
  alone says that something differs, not what.
- For a page or a section, only the panel sections a page depends on are exported (design, code, pages, forms); `GAPS.md` names the others.
- WXR: every article is a draft, dates are in UTC, pictures keep the address of the site, embeds are left out.
- The window starts both as `website …` processes. An app update waits for an export, not for a preview, which ends with the app (`--parent`).
- Not tried: an import in a real WordPress; the export of a site of 1,600 pages (time and size); a rebuild by a fresh agent ("Done means").

## Implementation notes (fix 2)

Found on the first live copy (10 pages of a Squarespace 7.0 site), measured on a temporary copy of it, with no request to the site.

- **The blank images were loaded, but transparent.** `data-src` already became `src`; the style sheet keeps those images at
  `opacity: 0` until a script adds the class `loaded`, and here that script is served by others, so it is not in the copy.
  `WebsitePageRewriter` now gives the image the class (`loaded`, and `lazyloaded` of lazysizes) when its file is in the archive.
  Pictures, export and preview share it. `raw.html.txt` is never touched.
- `data-image` is used when `data-src` is missing or not in the archive; `data-src` wins over a `src` that only fills the place.
  An image that is not in the archive stays blank.
- **Header and top photograph were missing from the article pages**: they fade in, and in a web view without a window an animation
  moves only while a picture is taken. Before each screen is drawn, animations are brought to their end; endless ones are taken away.
- **Pictures are JPEG, quality 0.8, at most 16,000 px high.** The 20 pictures went from 158 MB to 36 MB, 1.8 MB on average. Pages that
  are walls of photographs still reach 3 to 6 MB on the desktop screen. A cut is `isCut`, `screenshots.bottom` and a warning in `page.json`.
- An unchanged page keeps the same file, as before. `WebsiteScreenshots.version` is 2: the next crawl takes every picture again, once,
  and removes the PNG files. Copies and snapshots that have them can still be verified and exported.
- Not covered: an image hidden by a class with another name; videos, which stay empty boxes.

## Implementation notes (fix 3)

A rebuild drill scored the content 8.5 to 9 out of 10 and the layout 4 to 5.5. What was missing was about how a page looks.

- **Everything new is collected by the crawl, not by the export**: the same drawing that gives the pictures is measured. So an export
  still contacts nobody, needs no graphical session and works from a snapshot. An existing copy gets the new data at its next crawl:
  `WebsiteScreenshots.version` is 3, so every picture is taken again once, and `website diff` shows every page as changed once. An export of an older copy says in
  `GAPS.md` that the measures are not there.
- New files: `WebsitePlacement` (regions, hidden elements), `WebsiteFonts`, `WebsiteVideos`, `WebsiteItemLinks` (author, tags, previous and
  next), `WebsitePageLayout` (measures, and the two scripts that take them). All new fields of `page.json` are optional: older copies are still read.
- `html` and `body`: id and classes as the server sent them, before any script.
- Blocks: `region` is the nearest name around the block (landmark elements, roles, whole names of id and class, plus the names of the 7.0 templates);
  a class called `header` or `footer` inside the content is not believed. `isHidden` and `hiddenBy` come from attributes, inline styles and usual class names, then **the drawing corrects
  them**: seen on one screen is not hidden; seen on none is `not drawn`. `node` is the element, counted from the top of `raw.html.txt`.
- `layout.desktop` and `layout.mobile`: box of each block, `content` (column of the content), `header` (position, transparent or not), `lists` (columns of the first row,
  width, gap), fonts of the text. The copy for the renderer marks the measured elements with `data-macbackup4dev`.
- `content` goes from the leftmost to the rightmost block of the content, without those as wide as the page. A page with one wide block that is not full width gives a wide column.
- `page.css` is in `pages/<id>/` of the copy, with paths to its `assets/`; the export changes them to its own names. WebKit does not let a local page read the rules of another file, so the sheets are
  given to the script as text. Kept: rules that match the page as sent or as its scripts left it (at 1440 points), `:hover` and the like as if true, media queries for every width except print.
  It is the text as WebKit writes it: properties it does not know, and alternatives for other browsers, are lost. The whole sheets stay in `assets/`.
- Measured: 5 seconds for a page of 6,000 blocks with a style sheet of 820 KB (18,000 selectors), pictures included.
- **Requests to other hosts**: only font files (`woff2`, `woff`, `ttf`, `otf`) named in the site's own style sheets, and the cover of a video when its address ends like a picture.
  Each is one `SafeFetcher` request with the same checks, pace and robots.txt (of that host), at most 20 MB, and the first bytes must be a font or a picture. Redirects to another host are refused.
- Not asked: **style sheets of others** (Google Fonts, Adobe Fonts), so the fonts only they declare are not in the copy. They are found in the drawing, and `GAPS.md` says
  "Manca il font …" with the name. A font installed on this Mac with the same name is told apart (`system`).
- `acceptance.json`: `layout` (height within 15%, column within 10%, columns of each list, header) and `article`. Its text, links and images no longer include blocks hidden by the markup or in the header and footer (`blocksLeftOut`).
- Not covered: fonts used only by icons drawn with `::before`; transparent elements (`opacity: 0`) count as visible; a header that changes while scrolling is measured at the top state its scripts left.
- To check at the next live crawl: the names of the regions on the real template, the size of the `page.css` files (one per page), `pagination` in the JSON of the articles (known from the platform in general, tried only on invented pages).
