# tstorage-grab

ArchiveTeam-style warrior pipeline, originally built for
[tstorage.info](https://tstorage.info/), a free 3DCG/MMD-focused file-hosting
site running XFileSharing Pro (Sibsoft Ltd). The same commercial software
family runs many other "premium file host" sites, and this pipeline now
archives any of them listed as `"status": "alive"` in `sites.json` -- not
just tstorage.info. Companion seeder: `tstorage-items`.

## Multi-site support

Items are `[<domain>|]file:<code>` or `[<domain>|]user:<username>`; a bare
`file:<code>`/`user:<username>` (no `<domain>|` prefix) still means
tstorage.info, for backward compatibility with anything already queued.
`sites.json` is the registry -- adding a domain there (and giving it
`"status": "alive"`) is enough for `pipeline.py` to accept items for it;
`build_seed_specs()` refuses anything not registered, or registered but
marked `dead`/`unreachable`/anything other than `alive`.

Every entry was checked live on 2026-12-07 (see each one's `notes`):
vendor-confirmed XFS sites katfile.com, filejoker.net, hotlink.cc,
hydracker.com (darkibox.com's new name), and novafile.org (novafile.com's
new name) are alive and registered; uploadrocket.net, mexashare.com and
bytewhale.com no longer resolve or return a Cloudflare 522 and are recorded
as `dead`; rockfile.eu's TLS handshake never completed from this sandbox and
is recorded `unreachable` rather than guessed at.

**Running the same software is not the same as being equally archivable.**
Per-site anti-bot posture is tracked in `sites.json`'s `anti_bot` field
(`cloudflare`, `ddos_guard`, `unknown`, or `null`), but detection in
`tstorage.lua` is content-based, not registry-based: any fetched page
matching a known challenge signature (Cloudflare's "Just a moment"/
`cf-turnstile`, DDoS-Guard, a generic CAPTCHA) is treated as **blocked**,
not as a successful fetch and not as "file deleted" -- it is kept out of the
WARC and the item name is recorded in a new `_blocked-items.txt` (alongside
the existing `_bad-items.txt`) so a reviewer can tell "genuinely gone" apart
from "worth re-queuing from a different worker/IP later." Consistent with
this project's standing policy, nothing here attempts to solve a challenge
-- it only detects and cleanly skips one.

**katfile.com specifically** (the one other site `tstorage-items` can
currently seed -- see that repo's README for its sitemap-based discovery):
the file page itself archives fine (confirmed live: the bare `/<code>` URL
this pipeline builds resolves to the real page with correct metadata, even
though katfile.com's own links use `/<code>/<filename>.html`; a nonexistent
code gets a plain HTTP 404, same as tstorage.info's generic `status_code ==
404` handling already covers -- no site-specific "not found" text matching
was needed). katfile.com has no separate `/download` page at all, unlike
tstorage.info -- its download form posts back to the file's own URL. The
pipeline now detects and replicates that (same `op=download2` fields,
targeted at the file's own URL instead of `/download`), so the attempt
genuinely happens instead of silently never firing. That attempt then hits
a live Cloudflare Turnstile challenge -- confirmed by reproducing the exact
request and getting back a real `cf-turnstile` widget plus the site's own
"download1" CAPTCHA step instead of a download link. **This project does
not and will not attempt to solve that challenge.** katfile.com items
correctly land in `_blocked-items.txt` with a real attempt behind them, not
a corrupted WARC entry and not a silently-skipped download step -- but no
real file bytes come back without a human solving it by hand. Net effect:
katfile.com's ~6.37 million files (see `tstorage-items`' estimate) are
discoverable and their metadata is archivable today; essentially none of
the actual file bytes are, until that changes.

hotlink.cc was also checked and is registered, but a sampled file was
Premium-account-only to actually download (a paywall, not a bot gate) and
its catalogue showed no confirmed way to walk past the first ~39 listed
files -- `tstorage-items` has no working discovery method for it.
filejoker.net and novafile.org are registered and reachable but, likewise,
have no working discovery method yet (see `tstorage-items`' `sites.json`),
so there's currently no supply of real item codes to test their download
flow against at all.

## Scope

Every file's info page -- filename, uploader, upload date, size, download
count, a short "more files from this user" list -- and the file's own bytes
via the site's ordinary free-download flow, are archived unconditionally.
No CAPTCHA, wait timer, or premium-only gate was ever triggered across every
file size class tested (1.9 KB to 106 MB); this project still detects and
flags a CAPTCHA if one ever appears rather than attempting to solve it --
the same "never bypass an access control" rule this warrior's bowlroll.net/
deviantart.com siblings follow.

Every uploader's thin public profile page (`/users/<username>`, just a list
of their public files -- no bio or avatar) is also archived, **sourced
directly from each file's own page**: the catalogue listing `tstorage-items`
walks to discover files never exposes an uploader's username per row
(confirmed live), so a username is only ever learned once a file's own page
is fetched, which makes `archive_file()` the only place this can happen.
The first time a given uploader is seen in a batch their profile is fetched
and the record cached (`seen_users`); a second file by the same uploader in
the same batch reuses it instead of refetching a page that cannot have
changed meanwhile. Confirmed live: fetching one real file, then a second
file by the same uploader, triggered exactly one `/users/<username>`
request, not two.

External links found in a file's filename (the only free-text field this
site exposes per file) are collected as `outlinks` -- candidates for
ArchiveTeam's **URLs** project (tracker `urls`, IA collection
`archiveteam_urls`; not the older, unrelated URLTeam project). ArchiveTeam's
real, official `*-grab` projects feed these into the URLs project
automatically via a live backfeed API (confirmed directly from
`deviantart-grab`/`reddit-grab`/etc.'s own source -- see
`warcutil.submit_backfeed`'s docstring); this project implements the
identical mechanism, off by default behind `TS_URLS_BACKFEED_KEY`, since
that key is a credential only ArchiveTeam issues once a project is
registered, which this one isn't.

**What is NOT archived:** a file its uploader has not set to public is
invisible to this project entirely -- there is no way to enumerate or
access it without the uploader's own direct link, which this project does
not go looking for (see tstorcore.py's module docstring and the site's own
[FAQ](https://tstorage.info/pages/faq/): "Any file set to public will
display here [the catalogue] and be searchable").

## How it works

Traced from the live site (every step below was confirmed against
tstorage.info directly, not guessed):

```
GET  /<code>              sets a `file_code` cookie, 302s to /download
GET  /download             (with that cookie) the real info page
POST /download              op=download2&id=<code>&rand=&referer=&
                            method_free=&method_premium=, with a Referer
                            header (required -- omitting it gets a silent
                            empty 200, not an error) -> 302 to a
                            time-limited, tokenized direct-download URL
GET  <tokenized URL>        the actual file bytes
GET  /users/<username>      an uploader's thin public profile page
```

A deleted or never-existed code lands on the same `/download` page, with
the literal text "Not Found" / "file was deleted" instead of real details
-- confirmed against both a deliberately-invalid code and a real deleted
one live.

### Discovery: the catalogue, not an id walk

tstorage.info's file codes are opaque, effectively-random 12-character
strings -- there is no sequential id space to sweep, unlike this project's
bowlroll.net/deviantart.com siblings. `tstorage-items` instead walks the
site's own public catalogue (`/catalogue/?op=catalogue&per_page=30&page=N`,
sorted newest-upload-first, confirmed complete: its own footer reports
"(32068 total)" files across 1069 pages at the time this was written) --
see that repo's README for the full discovery design (full vs. incremental
walk modes).

### A real, independently-confirmable TLS misconfiguration

tstorage.info's server sends only its leaf certificate, never the
GlobalSign intermediate that issued it -- confirmed independently with
`openssl s_client -connect tstorage.info:443`, not just this project's own
HTTP client: "Certificate chain" lists exactly one entry, and verification
fails with "unable to get local issuer certificate" against the real
system trust store. This is why mainstream browsers still connect
seamlessly: they do AIA (Authority Information Access) chasing --
fetching a missing intermediate from the leaf certificate's own AIA URL
and caching it -- something Python's `ssl`/`urllib` do not do
automatically. Rather than quietly disabling certificate verification
(which would also silently accept an actually-wrong certificate),
`tstorcore.py` fetches that exact missing intermediate the same way a
browser would and pins it, so every run gets full, real chain verification.
See `tstorcore.py`'s module docstring for the update procedure if
tstorage.info ever rotates it (it's valid until 2027-05-21, encoded in the
certificate itself).

### Politeness

No `robots.txt` exists on tstorage.info at all -- confirmed: the path
falls through to the ordinary homepage, not a 404 or a real robots file.
`TS_DELAY` (default 2.0s between sub-items) is this project's own,
entirely self-imposed politeness choice, not something the site asks for.

### Before you run this: concurrency and IP visibility

ArchiveTeam project channels conventionally state a recommended
concurrency and flag anything an operator should know; this project has no
channel to have stated them in, so: **recommended concurrency: 2** per
warrior instance, pending real-world reports -- not a measured ceiling.
Running this exposes your public IP to tstorage.info and to ArchiveTeam's
tracker/rsync target when reporting progress and uploading -- ordinary
server-side connection logging, not something this project adds.

## Setup instructions

### Docker (recommended)

```
docker build -t tstorage-grab .
docker run -d --name tstorage-grab tstorage-grab YOURNICKHERE
```

### Without Docker

```
pip install git+https://github.com/ArchiveTeam/seesaw-kit.git
pip install -r requirements.txt
```

seesaw-kit's own pinned `tornado` dependency and Python 3.10+ hit a real
compatibility wall (`collections.MutableMapping` was removed in 3.10) --
install it yourself before running anything that imports `seesaw`:

```
python3 -c "import sysconfig,shutil; p=sysconfig.get_paths()['purelib']; \
  shutil.copy('_py310_compat.py', p); \
  open(p+'/_py310_compat.pth','w').write('import _py310_compat')"
```

```
run-pipeline --concurrent 2 pipeline.py YOURNICKHERE
```

## Tests

```
pip install zstandard
python3 tests/test_core.py tests/test_pipeline.py
```

Both are fully offline (`test_core.py` mocks every HTTP call; `test_pipeline.py`
stubs seesaw itself). Run `tstorcore.py` directly against the live site to
exercise the real network path:

```
python3 -c "import tstorcore; print(tstorcore.archive_file('245iwmsf5rms', '/tmp/out', log=print))"
```

## Still open

* No real ArchiveTeam tracker, channel, or project id -- `tstorage-items`'
  output is a seed file an ArchiveTeam admin would need to load into a real
  tracker queue.

See `SUBMISSION.md` for the full reviewer brief: why this project exists
now, and end-to-end validation results.

## Corpus size: a real estimate, not a guess

Methodology: 20 uniform-random catalogue pages sampled from the full
`[1, 1069]` page range, reading each listed file's size directly off the
catalogue row (no per-file visit needed for this estimate).

| | measured |
|---|---:|
| files observed | 599 |
| mean file size | 29.1 MB |
| size range observed | 2 KB – 192.8 MB |
| catalogue total (confirmed via its own footer) | 32,068 files |
| **estimated total corpus** | **≈ 912 GB** |

Unlike bowlroll.net (this warrior's sibling, where 0/34 sampled live files
were openly downloadable), **every file tested on tstorage.info downloaded
successfully with no gate at all** -- no CAPTCHA, wait timer, login wall,
or premium-only restriction was ever triggered. This project's
byte-coverage prospects are correspondingly the full ~912 GB estimate, not
just metadata, modulo whatever fraction of uploads the uploader never
marked public in the first place.

## Other problems

This hasn't gone through ArchiveTeam's review process yet -- there is no
official channel for it. Open an issue here in the meantime.
