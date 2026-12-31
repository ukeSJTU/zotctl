# Zotctl

[![Native CI](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml/badge.svg)](https://github.com/ukeSJTU/zotctl/actions/workflows/stable_check.yml)

Zotctl is an independent command-line tool and MoonBit SDK in development for
[Zotero’s local API](https://www.zotero.org/support/dev/web_api/v3/local_api).

The SDK and CLI can identify a local Zotero service. Use `library list` to
discover local library targets and `library get` to inspect one without reading
its contents. The offline demo does not require Zotero. In a personal or group
library, use `item get`, `item list`, [`item children`](#read-direct-item-children)
and `search` to read items, [`trash list`](#browse-the-trash) to inspect the
trash, [`trash delete`](#permanently-delete-trashed-items) to erase selected
trashed items, [`tag list` and `tag get`](#browse-tags) to read tags, `export` to
produce BibTeX, or [`import`](#import-zotero-json) to plan
and safely create bibliographies from editable Zotero JSON.
Only `auth` and actual writes access the system credential store.

## Try the demo

Install the [MoonBit toolchain](https://www.moonbitlang.com/download) and a
native C toolchain for your platform. Zotero is optional for this demo.

```sh
git clone https://github.com/ukeSJTU/zotctl.git
cd zotctl
moon update
moon run cmd/zotctl -- --help
moon run cmd/zotctl -- demo
moon run cmd/zotctl -- demo --json
```

On macOS, the last command prints one JSON object on stdout.

```json
{"name":"zotctl","version":"0.1.0","platform":"macOS"}
```

## Try the writing workflow offline

After preparing dependencies, run these commands from the checkout:

```sh
moon build --target native --release
(cd examples/writing && moon build --target native --release --deny-warn .)
moon test tests/writing.mbtx --deny-warn
```

The [example module](examples/writing/main.mbt) uses a local MoonBit workspace
to import the SDK from this checkout. The test supplies the fixture address;
do not point the example at a personal library. It compares search pages,
details, export errors and bibliography bytes, then connects two Native
processes directly: `search --author Smith --year 2024 --all --refs` feeds
`export --stdin -o references.bib`. Both use a temporary loopback server.
The [LaTeX example](examples/writing/paper.tex) uses the same synthetic
bibliography. Compiling it is separate from the offline test.

## Control diagnostics

Use `--quiet` to suppress library-change warnings on stderr, or
`--verbose` to print the command name after success (for example,
`item list: ok`). The two switches conflict. Neither hides errors or
changes the result. JSON mode keeps warnings in the document and omits
the success line. `--no-color` keeps CLI messages plain, as they are by
default. You can place these options before or after the command.
Help and version queries work offline, even with a broken configuration.
Conflicting switches at the same level are syntax errors. A conflict
across command levels is checked after parsing and reports `INVALID_INPUT`
(in JSON when requested).

```sh
zotctl --verbose demo
zotctl --quiet --no-color config list --json
```

## Manage user settings

```sh
zotctl config path
zotctl config list --json
zotctl --config settings.toml config get limit --limit 30
```

The inspection commands show values and sources in precedence order:
command options, environment, UTF-8 TOML, then defaults. All supplied
values must be valid, even when overridden. No configuration is needed to
run the demo. Status and auth use the connection settings without selecting
a library. `library get`, `item get`, `item list`, `item children`, `search`, `export`,
`note list/get`, `annotation list/get`, `trash list`, `import`, and `check` accept a group target. Without `--dry-run`, `note create`,
`note update`, `note append`, `item create`, `item update`, and `import` can write to the effective library without
confirmation, including a shared group selected by the environment or
configuration file. They do not fall back to the personal library. See the
CLI safety notes for [creating](#preview-a-note-from-the-terminal),
[replacing](#replace-an-existing-note-from-the-terminal) and
[appending](#append-to-an-existing-note-from-the-terminal).
CLI export supports BibTeX only. Use `--all` to ignore the configured page
size, not an explicit `--limit`.

### Apply settings to local requests

These examples require the local Zotero service:

```sh
zotctl --config settings.toml item list --library personal --json
ZOTCTL_LIMIT=5 zotctl search "transformer" --keys
```

Export rejects an output path matching the selected configuration file.
An explicit `--format` takes precedence over a recognized output suffix,
then the environment, file setting and finally BibTeX. Suffixes are
case-insensitive: `.bib` selects BibTeX and `.json` selects Zotero JSON.
Zotero JSON is not available yet, so an inferred JSON export fails before
contacting Zotero or changing the file. For example, this still writes BibTeX:

```sh
ZOTCTL_EXPORT_FORMAT=csv zotctl export ABCD2345 -o refs.bib
```

The default location is `$XDG_CONFIG_HOME/zotctl/config.toml` or
`~/.config/zotctl/config.toml` on Unix and
`%APPDATA%\\zotctl\\config.toml` on Windows. An explicit file replaces it.
Project files are not searched. Never put credentials in this file.

| Field | Environment | Option | Default |
| --- | --- | --- | --- |
| library | ZOTCTL_LIBRARY | --library | personal |
| base_url | ZOTCTL_BASE_URL | --base-url | http://localhost:23119/api/ |
| timeout_ms | ZOTCTL_TIMEOUT_MS | --timeout | 10000 |
| limit | ZOTCTL_LIMIT | --limit | 20 |
| export.format | ZOTCTL_EXPORT_FORMAT | --format | bibtex |
| citation.style | ZOTCTL_CITATION_STYLE | --style | chicago-shortened-notes-bibliography |
| citation.locale | ZOTCTL_CITATION_LOCALE | --locale | en-US |

### Save and unset values

```sh
zotctl config set limit 30
zotctl config unset limit
```

Only values from the selected file are saved, never environment overrides.
A changed file is rewritten as canonical TOML **without comments**. An
unchanged file is left untouched. The default file can be created by
`set`; an explicit `--config` file must already exist. Use regular files,
not symlinks. Changes use the same exclusive staging and replacement as
exports. Avoid editing the same file concurrently.

## Prepare a note offline

`NewItem::note(Text("A & B"), parent~)` creates a draft for an
`ItemKey`. Omit the parent for a standalone note. Text is escaped inside
a paragraph, with CRLF, CR and LF converted to `<br>`. Use `Html` only
for trusted markup: it is copied without sanitizing. Both forms reject
empty, all-whitespace and NUL-containing input.

`draft.to_json()` gives you a fresh copy of the creation fields. Neither
step checks the parent in Zotero or writes to a library. Run the offline
example with `moon test --target native .` in `examples/writing`.

To check the target, call `items.preview_create(draft)` on the selected
personal or group library. Each call checks the service and, for a child note,
reads only the requested parent from that library. The parent must be a known
top-level bibliographic item outside the trash. The preview reports the
instance, selected library, optional parent key and version, and a fresh
`after` with only the proposed note fields. A standalone preview only checks
the service; it does not establish that a group exists. A parent read accepts
a missing response instance header, as `Items::get` does; this is not proof
of origin. Preview does not request permission, write, reserve the target, or
guarantee that a subsequent write will succeed. The SDK can create group
notes individually or in successive batches. It can also preview and strictly
replace existing notes in the same group with explicit authorization.
The CLI can [create](#preview-a-note-from-the-terminal) or
[replace](#replace-an-existing-note-from-the-terminal) notes in either library.
Without `--dry-run`, it can write to a group selected by the environment or
configuration file.

For a personal-library example using a synthetic loopback service, run
`moon test --target native ./preview` from `examples/writing`. See also the
[independent group child-note preview example](examples/groups/groups_test.mbt).

## Import DOI, CSL JSON, or Zotero JSON

```sh
zotctl import --doi 10.1038/nature14539 --collection 'name:Reading' --dry-run --json
zotctl import --file dois.txt --format doi --library group:7 --tag '待读'
zotctl import --stdin --format csljson --non-interactive < references.json
zotctl import --file books.json --format zotero --library group:7 --on-existing skip
zotctl import --file books.json --library group:7 --on-existing add --collection 'name:Reading' --tag '待读'
```

Choose exactly one of `--doi DOI`, `--file PATH`, or `--stdin`. Input is UTF-8
and read through EOF. DOI lists use one bare DOI, `doi:` prefix, or DOI resolver
URL per line (LF or CRLF). An interior blank line is a failed row; an explicitly
formatted empty file is an empty batch. `--doi` is a single value without line
breaks. JSON accepts one item or an array, not a wrapped API response, and
rejects duplicate keys or trailing content before making requests. When `--format`
is omitted, all recognizable object rows must indicate the same format by
`itemType` (Zotero) or `type` without `itemType` (CSL), or every text line must be
recognizable as a DOI. Non-object rows in a recognizable JSON array still report
at their original positions. Use `--format` for ambiguous or empty input.

JSON imports use supplied metadata without a DOI service request. DOI input
only uses DOI content negotiation for valid first occurrences not found anywhere
in the target library. Each lookup sends only that DOI to the resolver and trusted
registration agencies; no Zotero headers, credentials, or library data are sent.
The effective CLI timeout also applies to each DOI attempt. Arbitrary URLs are
not fetched, and returned metadata cannot change the requested DOI identity.

| CSL `type` | Zotero `itemType` | CSL `container-title` |
| --- | --- | --- |
| `article-journal` | `journalArticle` | `publicationTitle` |
| `book` | `book` | Review if nonempty; `collection-title` instead maps to `series` |
| `chapter` | `bookSection` | `bookTitle` |
| `paper-conference` | `conferencePaper` | `proceedingsTitle` |

Other CSL types need review. The mapper preserves title, DOI, ordered personal
(`family`/`given`) and institutional (`literal`) authors, and one legal `issued`
`date-parts` entry at its supplied year/month/day precision. It maps pages, volume,
issue, publisher/place, ISBN, ISSN, URL, abstract, language, series, and journal
abbreviations when the target schema accepts those fields. Date ranges, unmapped
bibliographic data or author details, and incompatible fields need review instead
of truncation. A well-formed range or literal date can still supply its first
usable year for duplicate matching. Malformed rows fail before reserving a DOI
in the batch. Source `id`, `key`, and `version` never establish target identity.
Known registry-only timestamps, source/member/prefix, reference counts and lists,
links/resources, licenses, content domain and score can be omitted with an
`ignored_service_metadata` warning. Redundant publication dates and author order
hints can also be omitted; distinct dates or substantive unmapped fields need
review. The preview contains only the proposed mapped fields, not raw responses.

A selected collection and manual tags are added to new items. Literal tags
must not contain controls or require trimming. An existing tag keeps its type when its trimmed name matches.
If Unicode normalization could make an appended tag replace an automatic tag,
the row needs review instead of being written. Input collection keys must exist
in the selected library.

The preview reports one decision per input row, including the target, the
proposed data for creates, and zero-based duplicate and candidate positions.
Zotctl checks the whole selected library, including other collections and
its trash, not just the destination collection. By default (`--on-existing skip`),
one active exact DOI match is skipped without modification. To append direct
memberships to that original item, use `--on-existing add` with at least one
explicit `--collection` or `--tag`. This ignores source metadata and source
memberships for the update: it edits neither the title nor any other
bibliographic field. Existing direct collection memberships, tag names and
manual or automatic types are retained. An automatic tag of the exact same
name remains automatic. Names or existing data that Zotctl cannot safely
replay (including unproven NFC stability) are marked for review. A plan with
no membership difference reports `existing` and requests no authorization.
A preview with changes reports `add_to_existing` and shows the original key,
object version, and only the actual additions. Recycled or multiple exact
matches and possible metadata matches are for review: nothing is restored or
overwritten.
Repeated DOIs in one input refer to the first eligible row, including when
that first row needs review or fails. A resolved DOI is written in its normalized
input spelling only if storage is stable under Zotero normalization. In particular,
non-ASCII stored DOI text needs review before creation; exact stored matches still
skip. ASCII percent-encoded DOI URLs in JSON are kept as written. Preview may
perform read-only library and DOI requests but never loads credentials, prompts,
or writes. Plans with no writes do not load credentials, and `--stdin` never
opens an authorization prompt.

Each write batch contains at most 50 items of one kind (create or append),
in input order. An append sends only the original key and positive object
version plus the complete changed relationship arrays, without a create token.
Both kinds use the checked library version as a precondition. Zotctl rechecks
the captured target after DOI resolution and before authorizing and dispatching;
it also verifies original item details before a strict update. A new invocation
builds a fresh plan. Zotero checks the library precondition only at the start of
the batch. Saves are not a transaction, and another writer or an account change
after the final read can still race with submission. A new empty personal library may expose no
account ID; the importer cannot prove the account remained the same if neither
observation exposes an ID. A first write can only be bound to the instance and
the local personal route in that case. After observing a positive ID, the importer
uses that numeric account route. A nonempty anonymous library stays on `/users/0`:
observable account or library changes stop the operation, but anonymous access
cannot prove which account is active. A lost or contradictory reply leaves an
`unknown` result; an append may independently report the current state of the
original key, without attributing that state to the request. Without an observed
personal account or a trusted receipt identifying it, creation is left unchecked.
Do not blindly replay. With `add`, any dispatched result not independently
confirmed stops later batches; confirmed earlier results remain and later rows
are marked `not_dispatched`. A continuation also stops if the complete library
cannot be explained by the confirmed writes.

Reports are written to stdout; `--json` emits `data` in input order plus
`meta.format`, `meta.dry_run`, and the number actually written. DOI results include
the observed service and a classified reason and HTTP status when available.
Preview rows do not count as writes; confirmed appends report `updated`.
Complete imports and successful skips exit 0; an incomplete
report (including failed, review, or unknown rows) exits 5. Missing
permission without a dispatch exits 3; initial usage, service, and target
errors use the normal CLI error codes.

For the independent SDK, see the [offline example](examples/import/main.mbt):

```sh
(cd examples/import && moon run --target native --release --deny-warn .)
```

It runs a synthetic loopback service, parses CSL with `ImportInput::parse`,
plans with `plan_import`, submits via a per-batch authorization callback, and
reads the result back independently. It then uses `on_existing=Add` to append a
tag to the same key, and reruns the plan without another authorization. Use `map_csl` for offline conversion of
one CSL row before target schema and matching checks. The plan retains original
input (`source_rows`) and separately exposes successful lookups (`resolved_csl`)
for SDK review. Keep the single-use `ImportOperation` to inspect its `report()`
after cancellation.

## Create a bibliographic item

Use `item create` to write a single new bibliography record, not to patch,
import, or look for duplicates. Preview first:

```sh
zotctl item create --type journalArticle --title Example --set volume=12 --dry-run --json
zotctl item create --type journalArticle --title Example --set volume=12
zotctl item get RETURNED_KEY
```

Use the **same** `--library` for creation and read-back. `--library personal`
or `--library group:<id>` takes precedence over `ZOTCTL_LIBRARY` and config.
An explicit group is never replaced with personal. Group writes may be shared
and synchronized. Options include `--title`, `--date`, `--doi`, `--url`,
`--abstract`, repeatable `--set FIELD=VALUE`, `--tag TAG` and `--collection KEY`.
`--set` splits at the first equals sign; it cannot override other options or
set a list. Alternatively pass `--stdin` and supply exactly one UTF-8 JSON
object of item data, with unique keys (including nested keys), for example:

```json
{
  "itemType": "journalArticle",
  "title": "Example",
  "volume": "12",
  "creators": [{ "creatorType": "author", "firstName": "Jo", "lastName": "Smith" }],
  "tags": [{ "tag": "sample" }]
}
```

Do not put sensitive data in command-line arguments. There is no DOI lookup
or inference. Keys, versions, metadata envelopes, relations and `extra` are
not creation fields. Types, fields and creator roles are checked against the
local instance's schema. `accessDate` must be `YYYY-MM-DD` or
`YYYY-MM-DDTHH:mm:ssZ` with valid Gregorian components. Base names such as
`title` for `case` are normalized to the type-specific field (`caseName`);
do not supply both names. The normalized preview may contain sensitive data.

JSON preview has `data.action`, `data.after` and `meta.dry_run`; creation
returns `data.key`, `data.version` and `meta.library` in the version 1
output envelope. Dry-run never loads saved credentials, prompts or writes.
A pipeline or `--non-interactive` without a usable saved grant gets
`AUTH_REQUIRED` (exit 3) without prompting. A read does not prove write access;
the service can still return `READ_ONLY` (exit 3) on submission. Diagnostics
are on stderr. Exit 2 indicates invalid input; exit 4 identifies observed
instance or collection version conflicts. On `WRITE_UNKNOWN` (exit 5), do
not submit again blindly: response keys and candidate matches are evidence,
not proof that this request created an item.

### SDK creation drafts

Use a type-specific `NewItem` constructor with a JSON object of fields
(without `itemType`) for the 37 fixed bibliography types. Standalone and
child notes continue to use `NewItem::note` without a bibliography Schema
read. For a draft that uses fields or creator roles added to a known type
by the current instance, use `client.schema().new_item(json_text)` instead.
The runtime constructor consumes the immutable snapshot behind `Schema`;
changing `schema.raw` does not change its validation. Both constructors
produce immutable drafts; `to_json()` returns a fresh copy.

```mbt nocheck
let fixed = @zotctl.NewItem::journal_article({ "title": "Example", "volume": "12" })
let dynamic = client.schema().new_item("{\"itemType\":\"case\",\"title\":\"Example v. Sample\"}")
```

`Items::preview_create`, `create`, `create_batch` and `create_many` use the
selected library with no fallback. The operations accept mixed notes and
bibliography drafts, keep input order, and dispatch at most 50 drafts per
physical batch. Preview and submission check the instance and current schema.
Referenced collections must be live in the same library. Submission compares
collection keys, actual library IDs and positive versions observed twice;
the CLI carries the preauthorization observation into that same operation.
An independent dry-run is not a reservation. The last GET and the POST are
not atomic with respect to other clients.

Creation sends no keys or versions in the item data. Inspect outcomes after
cancellation or a transport failure. The SDK does not replay an ambiguous
submission; it may look for equivalent same-library candidates with read-only
requests. It compares explicit values, allows date and corresponding UTC
midnight, default tag type 0, and reordered tags or collection keys. It does
not guess equivalence for other server changes such as ISBN reformatting or
Unicode normalization. Check `checked_complete` before interpreting a missing
candidate.

Run the independent Native example against its own synthetic loopback service
(no desktop instance or credential store):

```sh
cd examples/bibliography_create
moon run --target native --release --deny-warn .
```

### Update existing bibliographic items

```sh
zotctl item update ABCD2345 --clear doi --dry-run --json
zotctl item update ABCD2345 EFGH2345 --title 'Revised title' --set volume=12
zotctl search --tag 'to review' --all --refs | zotctl item update --stdin --clear doi --dry-run
zotctl item update ABCD2345 --library group:7 --file fields.json --dry-run
```

Use `--title`, `--date`, `--doi`, `--url`, `--abstract`, repeatable
`--set FIELD=VALUE`, or repeatable `--clear FIELD`. A regular UTF-8 JSON
file is an alternative to these flags, not an additional source. Its fields
are the changes, not a replacement item: `{"DOI":null,"creators":[]}`
clears the DOI and the ordered creator list. To replace creators, provide a
JSON array of Zotero creator objects. Missing fields are not sent. Extra,
tags, collections, relations, item type, identity, and trash state are not
patchable. A change can be blocked if Zotero could migrate nonempty Extra
or discard existing data while applying the update. Zotero can reformat ISBNs
while replaying existing fields. Because the SDK cannot verify that replay
preserves the original spelling, an update is blocked if it would retain a
nonempty ISBN without replacing or clearing it. A no-op is still allowed.

`--stdin` reads a complete `--refs` document, not bare keys, and checks its
instance and library before reading any target; it never switches libraries.
Repeated keys retain their first input index. A stdin selection always emits
a batch result, even for one item. `--dry-run` shows changes without looking
up credentials; unchanged items also do not require authorization. Without
`--dry-run`, the CLI submits without a confirmation step, including for a
group from configuration. A pipe or `--non-interactive` cannot request a
desktop grant. Preview output can contain private field values; use `--file`
if they must not appear in command-line arguments.

In the SDK, parse an immutable `ItemPatch` and pass it to
`Items::preview_update` or `Items::preview_update_many`. Omission means
unchanged, text or a creator array means set, and `null` means clear. Create
an attempt with `preview.operation()`, then use `submit(grant=...)` or give
it an explicit `authorize` callback for batches needing a new grant. Each
POST contains at most 50 original keys, positive object versions, and actual
field differences. It never switches to keyed PUT or PATCH, recreates missing
items, or retries an ambiguous write. A preview does not reserve an object's
version. Call `operation.report()` for the latest snapshot even after
cancellation or a stopped batch. Read-only checks compare intent and retained
data but do not attribute a conflicting or unknown result to this attempt.
In particular, changing an NFC title to the equivalent decomposed sequence
can authorize and send one POST; if the service reports unchanged and still
returns NFC, the result stays unknown. ISBN reformatting is not inferred
either. Do not retry a `WRITE_UNKNOWN` blindly.

Run the [independent Native example](examples/bibliography_update/main.mbt)
against its own synthetic service (no desktop or credential store):

```sh
cd examples/bibliography_update
moon run --target native --release --deny-warn .
```

### Preview a bibliography write at an explicit key (SDK only)

In an async SDK function, choose one personal or group library and an
`ItemKey`. These operations are deliberately separate from strict update;
there is no CLI equivalent.

- `items.put_or_create(key, AllowItemReplacementAndCreation, draft)` accepts
  a bibliography `NewItem` and replaces its editable data. Omitted scalar
  fields are cleared; omitted creators, tags, and collections are sent as
  empty arrays. The preview lists the differences, including removals.
  PUT declines existing records with unrecognized fields, nonempty Extra
  or relations, publication membership, a parent, or trash state. It does
  not send service-maintained identity or timestamps; it supplies the
  version condition separately in the JSON object.
- `items.patch_or_create(key, AllowItemCreation, patch, item_type="book")`
  accepts an `ItemPatch` and sends only actual differences. Omit `item_type`
  to patch an existing item without enabling creation. For a missing key,
  an explicit bibliography type and usable content are required. A typed
  PATCH of an existing item must be valid as creation from the actual
  differences alone: unchanged fields do not count, and a clear-only PATCH
  must omit the type. Neither operation can change an existing item's type
  or write notes, attachments, or annotations.

Previewing never authorizes or writes. A preview binds the client, instance,
selected library, key and evidence. Create a one-shot attempt with
`preview.operation()` and use `submit(grant=...)` with an explicit grant;
no-ops revalidate without a grant. Inspect `operation.report()` even after
cancellation. For a confirmed missing key, the write uses version zero so
it cannot replace an object with a positive version that appeared after
preflight. An existing key uses its original positive object version.
Zotero may still create the key if it disappears after the last GET and the
request contains a type: the final read and save are not atomic.

The SDK checks the selected library's complete, unfiltered version map
(including trash). This reads key/version pairs, not item bodies, but the
cost grows with the library. A detail 404 alone, a filtered search, and an
unavailable library are not evidence of absence. A known positive personal
ID pins the numeric route. For an unanchored missing personal key, a
nonempty map requires a corroborating item detail with the same key and
version. A positive user ID requires rechecking absence on its numeric
route; ID zero is evidence of anonymous storage and must stay anonymous on
recheck. An empty unanchored map cannot establish account identity. If
the evidence changes during authorization, prepare a new preview instead
of writing against the changed account. Changed collection
memberships are checked against collection details in the same library.
Re-preview if the target or its evidence has changed.

A validated 204 confirms request completion and reports a **library**
version, not a new object version or whether Zotero inserted or updated.
`Conflict` and `Unknown` can carry a read-only check of the same key and
whether current data matches explicit intent and retained data (or the
PUT omissions). A check is not attribution. `Unknown` does not mean the
write failed or left Zotero unchanged. The SDK never resends or silently
re-authorizes these writes; reconcile the original key before deciding
whether to prepare a new attempt.

The [independent Native example](examples/keyed_items/main.mbt) exercises
both methods and reads the original key back from a synthetic loopback
service. It uses no desktop library or credential store:

```sh
(cd examples/keyed_items && moon run . --target native --release --deny-warn)
moon test --target native --deny-warn
```

### Reproduce the fixed bibliography constructors

The generator takes an explicit local copy of
`resource/schema/global/schema.json` extracted from Zotero desktop
10.0.11 (build `20261216160235`) `app/omni.ja`, Schema 44. It checks
SHA-256 `22710775c552f02bc669e3ad133927f266f5a452ecbf2f4691f52709356146dd`
before writing and does not fetch the schema or inspect user configuration.
Only the required bibliography protocol names, aliases, roles and original
MoonBit definitions are published. From the repository root:

```sh
moon run --target native --deny-warn tools/generate_bibliography.mbtx -- /absolute/path/to/schema.json bibliography_fixed.mbt
ZOTCTL_FIXED_SCHEMA=/absolute/path/to/schema.json moon test tests/bibliography_generation.mbtx --target native --deny-warn
```

## Preview replacing an existing note from the SDK

Use `client.personal_library().notes()` or `client.group_library(id).notes()`,
then call `notes.preview_update(key, Text("Revised summary"))` from an async
function. Each call rediscovers the service and reads only that note in the
selected library. It must be a live note with a positive object version.
Unlike an ordinary `Items::get`, a successful detail response must include a
matching `Zotero-Server-ID`. The preview reports the observed instance,
library, key, parent (if any), and version. It does not move the note,
request permission, or write. It is not a reservation, authorization, or
guarantee of the note's later state.

`before` is the exact stored HTML, even when empty. `after` is the escaped
`Text` or the exact `Html` you supplied. `changed` compares the two strings,
not their appearance. Only pass `Html` you already trust. Both fields are
sensitive and unsanitized HTML: do not log them or render them without
checking trust.

Run the [personal loopback example](examples/writing/preview/note_update_test.mbt)
from `examples/writing` with
`moon test --target native ./preview --filter 'preview unchanged and changed note bodies without writing'`.
Run the [group loopback example](examples/groups/group_note_update_test.mbt)
from `examples/groups` with
`moon test --target native . --filter '*previews changed and unchanged group note replacements'`.

## Replace a previewed note from the SDK

```moonbit
async fn revise(client : @sdk.Client, key : @sdk.ItemKey) -> Unit {
  let notes = client.personal_library().notes()
  let preview = notes.preview_update(key, Text("Revised summary"))
  if !preview.changed { return }
  let operation = notes.update(preview)
  let grant = client.authorize("Reading notes")
  ignore(operation.submit(grant)) catch {
    @sdk.ClientError(_) as error =>
      if !(operation.outcome() is Some(Rejected(_))) { raise error }
    error => raise error
  }
  match operation.outcome() {
    Some(Updated(version)) => println(version.0)
    Some(Unchanged) => println("No change")
    Some(VersionConflict(_) | NotFound) => println("The target changed or is gone")
    Some(Unknown(_)) => println("Unconfirmed: do not replay")
    Some(Failed(_)) => println("The note update failed")
    Some(Rejected(_)) => println("The service rejected the request")
    None => ()
  }
}
```

`notes.update(preview)` is offline and works with personal and group libraries.
Before any request, `submit` rejects a preview from any other library with
`LibraryMismatch`, without spending the grant or changing the operation's
outcome. A preview never switches the target library. Call `submit` with
explicit authorization for the same service and instance; a grant does not
establish that the target is editable. Submission reads only the original note
again and changes only its body at the original positive version. This does not
reserve the note or close the race with another writer: Zotero can reject
it as changed or deleted, and zotctl will never recreate it. A confirmed
`Updated` reports the new object version, not a guarantee of byte-for-byte
HTML preservation. Keep both preview bodies out of logs.

Keep the operation handle when handling errors or cancellation. A whole-request
refusal raises `ClientError` and leaves `Some(Rejected(failure))` in
`operation.outcome()`. `None` means the operation never reached a possible
send and has no terminal result. A one-shot grant is treated as spent once
the request might have been sent. Do not replay `Unknown`: its read-back
can describe the current note, but a matching body does not prove that
this operation wrote it. In a conflict or unknown result, `Missing` means only
that the original detail path returned 404 with the matching instance header.
For a group, the group itself may be missing; this does not prove the note was
deleted or change the original conflict or unknown outcome. Inspect current
state before deciding whether to make a fresh preview. For the corresponding
CLI workflow, see [Replace an existing note from the terminal](#replace-an-existing-note-from-the-terminal).

Run the [independent loopback example](examples/writing/preview/note_submit_test.mbt)
from `examples/writing` with
`moon test --target native ./preview --filter 'explicitly authorize and submit a previewed replacement'`.
Run the [independent group replacement example](examples/groups/group_note_update_test.mbt)
from `examples/groups` with
`moon test --target native . --filter '*submits a previewed group note replacement'`.

## Append to an existing note from the SDK

Call `notes.preview_append(key, Text("Next steps"))` on a personal or group
`Notes` handle. It uses the same strict read as a replacement preview: without
retries, one service discovery GET and one target detail GET. A successful
preview requires a matching instance header, a live note and a positive
version. The returned `NoteUpdatePreview`
contains the complete original and proposed bodies and the original parent and
version. Previewing does not authorize or write. `Text` is escaped; `Html` must
already be trusted. Both bodies are sensitive and unsanitized: keep them out
of logs and check trust before rendering.

Inspect `after`, then use the same `notes.update(preview)` and explicit grant
as for [replacement](#replace-a-previewed-note-from-the-sdk). The operation
sends `after` unchanged at the original version; the service may normalize the
HTML it saves. The SDK does not append to a newer body, even if that body
already contains the same fragment. The pre-read
does not eliminate version races. Do not replay `Unknown`, even if read-back
matches `after`. There is no automatic separator or deduplication.

### Supported HTML for append

Both the stored body and the rendered addition must be balanced fragments in
this limited subset. An ordinary body receives the addition at its end. When
its sole root is a lowercase `div` with `data-schema-version="9"` (or another
nonempty string of ASCII digits) as the first attribute, the SDK inserts just
before the outer `</div>`. It preserves every original character, including
citation attributes, nested `div`s and surrounding HTML ASCII whitespace
(space, tab, LF, FF and CR). Only the stored body can have this attribute, and
only on that root in the stated spelling and double-quoted form. Text and other
attribute values mentioning the name do not count as markers.

- Tags are lowercase and paired with exact closing tags, except `br`, `img`,
  `hr` and `col`, which are void and may end in `/>`. Attribute names start with
  an ASCII letter and may then include ASCII letters, digits, `-`, `_` and `:`.
  Separate attributes with HTML ASCII whitespace and use `name="value"` or
  `name='value'` without spaces around `=`. Names may not repeat irrespective of
  ASCII case. Values may contain `>` but not a bare `<`. Text may not contain
  a bare `<`; entities are not decoded.
- Inline elements (`span`, `a`, `strong`, `b`, `em`, `i`, `u`, `s`, `strike`,
  `del`, `ins`, `sup`, `sub`, `code`, `mark`, `small`, `br`, `img`), `p`, `pre`
  and `h1`–`h6` only accept text and inline children when non-void. Links may
  not nest, even through another element.
- The top level and `div`, `blockquote`, `li`, `th`, `td`, `figure`, `figcaption`
  accept text, inline elements and the blocks `div`, `p`, `pre`, `blockquote`,
  `ul`, `ol`, `h1`–`h6`, `table`, `figure` and `hr`. `figcaption` is only
  allowed directly inside `figure`.
- `ul` and `ol` accept only `li`; `table` accepts only `thead`, `tbody`, `tfoot`,
  `colgroup` and `tr`; `thead`, `tbody` and `tfoot` accept only `tr`; `tr` accepts
  only `th` and `td`; `colgroup` accepts only `col`. These structural parents
  permit only HTML ASCII whitespace as direct text.

Unsupported or ambiguous markup (including comments, declarations, raw-text
and unbalanced tags) returns `InputError` with the note key after a successful
snapshot. Zotctl does not repair HTML, validate attribute safety, or guarantee
how Zotero renders old or appended content. The same subset applies to
[`note append`](#append-to-an-existing-note-from-the-terminal).

The [independent group append example](examples/groups/group_note_append_test.mbt)
previews and explicitly authorizes one append against a synthetic loopback
service. Run it from `examples/groups` with
`moon test --target native . --filter '*previewed group append*'`.

## Preview a note from the terminal

```sh
zotctl note create --dry-run --parent ABCD2345 --file summary.html
zotctl note create --dry-run --library group:7 --parent ABCD2345 --file summary.html
printf '%s' 'A & B' | zotctl note create --dry-run --library group:7 --stdin --json
```

Choose exactly one of `--text VALUE`, `--file PATH` (a regular file,
not a symlink), or `--stdin` (UTF-8 through EOF, not a key selection).
Arguments can appear in process listings. Prefer stdin for sensitive
notes. Use `--format text` or `--format html` to override the default:
files ending in `.html` or `.htm` are treated as trusted HTML, everything
else as text. HTML is **not sanitized**.

Select `personal` or `group:<id>` using `--library`, then `ZOTCTL_LIBRARY`,
then the TOML `library` setting, in that order. The default is `personal`.
Every supplied value must be valid, even if overridden. Group IDs are
positive 64-bit integers; leading zeros are removed from the reported target.
A child preview reads the parent only from the selected library. A standalone
preview checks the service but does not prove the group exists or is writable.
A parent 404 does not distinguish a missing parent from a missing group.

With `--dry-run`, the command does not access saved credentials, request
permission, or write. JSON reports `meta.dry_run`, the canonical target in
`meta.library`, the instance in `meta.server_id`, the intended `data.after`,
and the observed `data.parent_version` (null for standalone notes).

**Omitting `--dry-run` attempts to write to the selected library without confirmation.**
A group selected by the environment or configuration file is a write target
even without `--library`. An explicit `--library personal` overrides either.
Group notes are shared with group members and may sync beyond this device.
Permission is tied to the instance, not the library, and does not prove the
group is writable. Use only a trusted local endpoint: an instance ID selects
a saved grant, not an authenticated server. Before sending one note, the
command rechecks the instance and any parent in the same library. The
recheck cannot rule out a change before dispatch.

- A usable saved grant takes priority (`restored`). Otherwise Zotctl can
  request permission only with terminal stdin and stderr and without
  `--non-interactive`. A pipe needs a saved grant.
- New permission can be `single_use`, `saved`, or `unavailable` for reuse.
  Automatic saving requires an explicitly absent entry on both checks;
  a concurrent change between the last check and save is not excluded.
  Use `auth request` explicitly to replace a stale grant.
- Success returns the new key, object version, parent (or null), and the
  canonical `meta.library` and `meta.storage`. This is a submission report,
  not an independent read-back. Inspect the new key in the same library.
- No write is retried. On `WRITE_UNKNOWN` (exit 5), inspect the original
  library and instance, response keys, candidates and scan completeness in
  `error.details`. A matching candidate does not establish success. Check
  Zotero before trying again, even after an individual item failure.

## Replace an existing note from the terminal

`note update KEY` replaces the full body of one existing live note without
moving its parent or creating an item. **Omitting `--dry-run` can write
without confirmation.** Even without `--library`, the environment or config
can select a group; group notes are shared and may sync. Use an explicit
`--library personal` if you intend to target your personal library. Pass the
key as the only positional argument, not via `--parent`, `--keys` or `--refs`.

Add `--dry-run` to preview the replacement without writing, looking up saved
credentials, or requesting permission. A preview does not reserve the version
across calls; each submission starts with a fresh preview in that process.

Use the same note input (`--text`, `--file` or `--stdin`), `--format`, and
library precedence as for `note create`. For example, with `BASE` set to a
**temporary synthetic loopback service** serving the example keys:

```sh
zotctl note update ABCD2345 --dry-run --base-url "$BASE" --library personal --text 'Revised summary' --json
printf '%s' 'A & B' | zotctl note update ABCD2345 --dry-run --base-url "$BASE" --library group:7 --stdin --json
```

Preview JSON reports `data.action` (`update`), `key`, the existing `parent` (or null),
`version`, `before`, `after`, and `changed`. The metadata identifies the
schema version, dry run, server instance and canonical library. `before` is
exactly the stored HTML, including an empty body. `after` is the full proposed
HTML; `changed` compares the strings, so whitespace differences count.
Without `--json`, the same fields follow `Dry run: update note` with terminal
and Unicode bidirectional controls reversibly escaped in the JSON. Both bodies
may contain sensitive information; the old HTML is **not sanitized**. Do not
log the preview or render untrusted HTML.

On submission, no change means success without accessing credentials or writing.
For a change, the command uses the same saved-credential and interactive
authorization policy as `note create`. It then checks the original instance,
library and note snapshot again and, if still current, submits one strict
update using the original key and object version. It does not retry the write.
For example, only against the temporary synthetic service with a synthetic
saved grant:

```sh
printf '%s' 'New summary' | zotctl note update ABCD2345 --base-url "$BASE" --library personal --stdin --non-interactive --json
```

Submission JSON reports `action`, `key`, `status` (`updated` or `unchanged`),
`original_version` and `version`. `version` is null for `unchanged`: neither a
local no-op nor an unchanged server report confirms a new version. `meta`
identifies the schema version, server instance and library, plus `storage` if
permission was obtained. Submission output does not show either body or the
parent key.

`VERSION_CONFLICT` (exit 4) or `WRITE_UNKNOWN` (exit 5) means you should inspect
current state and decide what to do, not retry blindly. The diagnostic gives
the original target/version and available read-only comparison: `current`
includes the current version and whether the parent and bodies match the
original or proposed state; `not_checked` means no reliable comparison was
available. `missing` means the original detail path returned a 404 from the
same instance. It does not prove the note was deleted (the group itself may be
missing). Even if the body matches the proposal, that does not turn an unknown
outcome into a confirmed update.

The [independent group example](examples/groups/group_note_update_test.mbt)
uses the SDK to preview and submit a replacement against a synthetic loopback
service. CLI preview, submission and help are exercised offline with the
isolated credential fixture in `tests/auth.mbtx`.

## Append to an existing note from the terminal

`note append KEY` adds one fragment to an existing live note without changing
its parent. Use one of `--text`, `--stdin` or `--file`, as for `note update`.
Plain text is escaped; use `--format html` or an `.html`/`.htm` file only for
trusted HTML. Both bodies must fit the [supported HTML subset](#supported-html-for-append).
Append inserts inside a recognized Zotero schema container, or at the end of an
ordinary body, without adding a separator or deduplicating repeated fragments.

**Without `--dry-run`, append writes without confirmation.** The effective
library can be a shared group selected by `ZOTCTL_LIBRARY` or config even when
`--library` is omitted. Group notes are shared and may sync. Use only a
trusted endpoint. With `BASE` set to your temporary synthetic service, preview
the full result without accessing credentials or writing:

```sh
printf '%s' 'Follow-up & next steps' | zotctl note append ABCD2345 --base-url "$BASE" --library personal --dry-run --stdin --json
zotctl note append ABCD2345 --base-url "$BASE" --library group:7 --dry-run --file follow-up.html
```

Preview JSON has the same fields as replacement with `data.action: "append"`:
`before` and `after` are the complete original and merged HTML. Human-readable
preview starts with `Dry run: append note` followed by terminal-safe JSON.
Both bodies are sensitive and unsanitized: do not log them or render untrusted
HTML. Use `--stdin` for sensitive input instead of exposing it in process
arguments. Actual submission output omits both bodies and the parent key.

A preview does not lock the version across calls. On submission the command
reads the note again, obtains permission as for replacement, then checks its
snapshot before sending the full merged body at the original object version.
It does not reapply the fragment to a newer body. Submission JSON uses
`data.action: "append"`; for an `unchanged` server report, `version` is null.

On `VERSION_CONFLICT` or `WRITE_UNKNOWN`, **do not append again blindly**:
inspect the current note before deciding what to do. A body matching the
proposal does not confirm that your write succeeded. `missing` does not prove
deletion; it can also mean the group is missing. If Zotctl reports a wait,
wait before checking current state, not before sending the append again.

## Read back the new child

Use only an isolated personal test library, not your everyday Zotero library.
In separate invocations at the same trusted address, set `BASE` to the isolated
instance's local API URL and keep the JSON from each step:

1. Preview with `zotctl note create --base-url "$BASE" --library personal --dry-run --parent ABCD2345 --format text --file summary.txt --json`.
   Check the instance, library, parent and intended HTML.
2. **Only to write to the isolated test library**, run `zotctl note create --base-url "$BASE" --library personal --parent ABCD2345 --format text --file summary.txt --json`.
   Keep the successful receipt, especially `meta.server_id`, `meta.library` and `data.key`.
3. Run `zotctl note get NEW_KEY --base-url "$BASE" --library personal --json`, replacing NEW_KEY with that
   returned key. Verify all three instance IDs and libraries agree.
   Check `data.key`, `data.parent_key` and `data.note` against the intended child.

A preview cannot pin the target across processes. Comparing receipts can
detect a switch only after it happens. If a check fails, keep the creation
receipt and inspect the library; do not create again. Zotero may normalize
HTML, so a difference alone does not mean the write failed.

For synthetic examples that do not access your library or credential
store, run `moon test tests/auth.mbtx --filter 'read back*'` in this
repository and `moon test --target native ./preview --filter 'read back*'`
in `examples/writing`. Both compare the old notes before and after the
write, and check a hand-derived HTML example.

## Submit one note with the SDK

Use a trusted, controlled loopback endpoint and select the personal library
or one group with `client.group_library(id).items()`. Prepare a standalone or
child note, check `items.preview_create(draft)`, and explicitly obtain a grant
with `client.authorize(app_name)`. Keep the operation returned by
`items.create(draft)` and call `op.submit(grant)`. This last call **writes**.
It checks the instance and reads any parent again in the selected library,
with no fallback. Neither discovery nor the grant proves that the group
exists or that the service will allow edits. A check cannot prevent a change
between discovery and delivery.

A grant is scoped to its service and instance. A single-use grant is consumed
at possible dispatch and cannot then be used in any library. Preflight failure
does not consume it. A group write is refused before preflight, without
consuming the grant, if its canonical group ID, parent key, or instance ID
exactly equals the grant key.

- `Created(key, version)` reports the new object's identity, not a read-back.
- `Failed(code)` is the service's per-item failure, not proof of rollback.
- A request rejection raises a client error and records `Rejected`.
- `Unknown` always names the requested library. Response keys are hints,
  even if they came from a wrong-library report; they are not used to fetch
  details or switch libraries. The read-only check, when possible, scans only
  the requested library on the same instance for live notes with the same
  parent and exact HTML. Even one match does not prove creation.
  Check `checked_complete` before interpreting an empty scan.

After cancellation or an error, inspect `op.outcome()`. Only an operation
that finished without dispatch (`None`) can be submitted again. Never
blindly start a new operation: it uses a new write token. The SDK does
not persist operations. Run the synthetic examples in
`examples/writing/preview/create_test.mbt` for personal notes or
[`examples/groups/group_create_test.mbt`](examples/groups/group_create_test.mbt)
for a group child note.

## Submit a batch of notes with the SDK

Use `items.create_batch(drafts)` to prepare 1–50 standalone or child notes
as one operation in the selected personal or group library. It copies the
ordered draft array without contacting Zotero. Identical drafts remain
separate entries. Pass an explicit grant from `client.authorize(app_name)` to
`batch.submit(grant)` to **write** to a trusted, controlled loopback service.
Each attempt rediscovers the instance and checks each distinct parent in the
selected library before sending one POST to that library. An exact match
between a credential or write token and the instance ID, a parent key, or
the canonical group ID returns `InputError` before any request and does not
spend the grant. A shared substring is not a collision. If a parent read
succeeds after waiting for a retry or cooldown, discovery and all parent
checks restart once. If a parent read succeeds after another such wait,
submission stops with `InputError`; fresh preflight is needed. If the read
fails, its original error is returned. Preflight is not a reservation.

Results are indexed by the original draft positions. Keep each
`Created(key, version)` even if other positions are `Failed(code)` or
`Unknown`. A failure code does not guarantee rollback. An explicit request
rejection raises a client error and records `Rejected` at every position.
After the previous `submit` call has ended, inspect `batch.outcomes()`.
Retry the same operation only if it returns `None`, meaning nothing was
dispatched. A single-use grant is spent once dispatch begins. Neither a
repeated-token response nor a matching note proves that a write succeeded.
The read-only check shares one scan of the requested library on the original
instance across uncertain positions, retaining each position's response keys
and candidates separately. A wrong-library receipt cannot change what is
scanned. Never blindly resubmit the batch or start a replacement batch.

Run the offline personal mixed-result example from `examples/writing`, or the
[offline group batch example](examples/groups/group_create_batch_test.mbt)
from `examples/groups`:

```sh
# From examples/writing:
moon test --target native ./preview --filter 'submit a mixed note batch*'
# From examples/groups:
moon test --target native . --filter '*submits a mixed batch*'
```

## Submit successive batches of notes with the SDK

`items.create_many(drafts)` prepares any number of standalone or child notes,
including zero. It copies the drafts without making requests. It keeps the
original order and splits the inputs into consecutive batches of up to 50;
51 drafts require two separate `submit_next` calls. Every batch uses the
same client, selected personal or group library, and fixed service and
database instance.

Use an explicit grant to **write** to a trusted, controlled loopback service.
After local validation, `op.submit_next(grant)` rediscovers the instance,
checks only the distinct parents in the next batch, and dispatches at most
one POST. A remembered grant can be reused; supply a fresh grant for each
batch if using single-use grants. Nothing requests permission or submits
another batch automatically.

Local rejections do not rediscover the instance or add secrets to the
operation's history. Secrets are retained only once an attempt passes local
validation, even if it later fails before dispatch. Exact collisions with
the instance ID, canonical group ID, or current parent keys are rejected
locally, and matching response keys or recovery candidates are not exposed.

```moonbit
// Given an operation and an explicitly obtained remembered grant:
while op.next_index() is Some(_) {
  op.submit_next(grant)
  if op.outcomes().iter().any(out => out is Some(Failed(_) | Rejected(_) | Unknown(_))) {
    break  // Review these outcomes before making another call.
  }
}
```

Wait for each call to finish. If it raises or is cancelled, inspect
`op.outcomes()` before deciding whether to continue. Each entry corresponds
to an original draft: `None` means it was not dispatched, and any
`Unknown.index` is also in the original array. `op.next_index()` gives the
first undispatched position; `None` does not mean all writes succeeded.
If the last attempt ended before dispatch, the same position remains next.
After dispatch, another call only sends the remaining drafts. It does not
resume or retry a batch that reported `Failed`, `Rejected`, or `Unknown`.

Batches are not atomic together, and operations are not persisted. Matching
notes are only clues, and the same key reported in two batches does not
prove idempotence. Verify questionable outcomes manually before attempting
any replacement write.

Run the synthetic 51-note examples for the
[personal library](examples/writing/preview/create_many_test.mbt) or a
[group library](examples/groups/group_create_many_test.mbt):

```sh
(cd examples/writing && moon test --target native ./preview --filter 'submit 51 notes*')
(cd examples/groups && moon test --target native . --filter '*submits 51 notes*')
```

## Inspect the global schema

`zotctl schema get` prints the full JSON document. With `--json` it appears
under `data`; `meta.zotero_schema_version` identifies the Zotero schema,
not the CLI envelope version. No library selection or permission is needed.

In the SDK, `let snapshot = client.schema()` in an async function returns
the document as `snapshot.raw`. Each call checks the instance and version
at the service root. The same client can reuse a matching download without
sharing mutable JSON between results. Failed discovery never falls back
to cached data. A changed instance raises `InstanceChanged`; inconsistent
schema versions raise `InvalidResponse`.

To look up names without downloading the full schema:

```sh
zotctl schema types
zotctl schema fields
zotctl schema fields --type book
zotctl schema creator-types --type book --json
zotctl schema creator-fields
```

`--type` takes the protocol identifier (for example `book`), not its display
label. Text output is one identifier, tab, and label per row. With `--json`,
`data` is an array with the protocol key (`itemType`, `field`, or `creatorType`)
and `localized`. `meta` carries the same schema and instance information as
`schema get`. Most labels follow Zotero's current interface language;
`creator-fields` passes through Zotero's fixed English labels: `First` and
`Last` for personal names, `Name` for single-field names such as institutions.

The SDK's `client.schema_catalog()` is an I/O-free handle. Call `item_types()`,
`item_fields()`, `fields_for_type("book")`, `creator_types_for_type("book")`,
or `creator_fields()` in an async function. Results contain ordered, read-only
`entries` (`name` and `localized`), `server_id`, and `zotero_schema_version`.
Each query discovers the service and reads just the requested directory, so
changes to labels are visible even if the schema version has not changed. A
changed instance or malformed response fails the whole query. No library,
credentials, or write permission are used.

Run the [independent Native SDK example](examples/schema_catalog/main.mbt)
against its own synthetic loopback server:

```sh
(cd examples/schema_catalog && moon run . --target native --deny-warn)
```

## Request permission from the CLI

Run `zotctl auth request` only against a trusted local Zotero service.
Both stdin and stderr must be terminals. Redirecting stdout for `--json`
is fine. Configuration is validated first (`INVALID_CONFIG`, exit 2).
With valid settings, `--non-interactive` or either missing terminal
results in `AUTH_REQUIRED` (exit 3) without contacting Zotero. A desktop
denial returns `AUTH_DENIED` (exit 3).

Permission applies to editable libraries on that instance. It does not
guarantee that a particular write will succeed. A successful request
reports `data.remember` and `data.storage` in JSON:

- `single_use` (false): nothing is saved. Zotero consumes the grant on the
  first successful write authentication. Zotctl cannot reuse it after the
  command exits.
- `saved` (true): the system store confirmed the new credential.
- `unavailable` (true): saving could not be confirmed. Do not rely on the
  new credential or assume the old one is unchanged.

There is no plaintext fallback. A single-use grant does not replace an
existing saved credential. Revoke remembered permissions in Zotero.

## Check for a saved credential

`zotctl auth status --json` identifies the local instance, then checks only
its entry in the macOS Keychain, Windows Credential Manager or Linux
Secret Service (requires libsecret). It does not request permission, write
anything, or test whether the credential still works. Ordinary `status`
does not consult a credential store. On Windows, the native lookup also
returns the credential blob. Zotctl clears it before releasing the entry
and never copies it into the CLI result.

`data.credential_status` is `saved`, `missing` or `unavailable`. All three
are successful checks (exit 0); `unavailable` means that presence could not
be determined, including when the server ID exceeds 256 UTF-8 bytes.
`meta.server_id` identifies the database. Service and configuration errors
use the same diagnostics as `status`. Use `zotctl auth clear` only with a trusted local service: its reported
database ID selects the credential to remove. This command forgets the
local entry, **not** the permission in Zotero. Repeating it when nothing
is saved succeeds. With `--json`, success reports `missing`. If removal
cannot be confirmed, it exits 1 with `IO_ERROR`; check the state again.
Revoke remembered permissions in Zotero itself.

The offline `moon test tests/auth.mbtx --deny-warn` suite builds a separate
executable with a synthetic provider instead of the OS adapter. It checks
the fixture identity before using the command. It requires the checkout's
dependencies to be installed, as for a normal build.

## Request local write permission from the SDK

`client.authorize("Example")` explicitly requests a desktop prompt for
the bound database. It does not run during reads. The authorization POST
waits up to 120 seconds and is never automatically retried. The returned
grant exposes only `server_id` and `remember`, not the key. Zotero consumes
single-use permission when it authenticates a write, even if it later rejects
the data. The SDK treats a single-use grant as spent once a write may have
been dispatched, even if it cannot confirm that Zotero received or
authenticated the request. Remembered grants can be revoked in Zotero.
This call does not save keys or establish that any particular library is writable.

Local API reads share four in-flight slots across clients and endpoints in
one process. Queueing and retry delays do not consume the per-attempt
transport timeout. An authorization prompt does not occupy a read slot;
its initial service discovery does.

Within a process, clients sharing a local endpoint respect the longest
active `Retry-After` from a 429, 502, 503 or 504, including authorization
responses. Both reads and prompts wait before sending. A wait exceeding
30 seconds for one dispatch fails with the remaining seconds instead.
A blocked first attempt has no HTTP status. Decimal seconds and all three
HTTP date formats are recognized. Cooldowns do not persist across CLI runs.

## Identify a local service

Enable communication with other applications in Zotero's advanced settings.
Run `zotctl status` for details or use JSON in scripts:

```sh
moon run cmd/zotctl -- status --json --timeout 10000 --base-url http://localhost:23119/api/
```

Example response (synthetic):

```json
{"data":{"desktop_version":"10.0.11","api_version":3,"zotero_schema_version":44,"server_id":"fixture-01"},"meta":{"schema_version":1}}
```

The defaults above use IPv4 loopback for localhost. Explicit HTTP endpoints
accept 127.x.x.x or [::1] and the /api/ path. No proxies or redirects are
used. Transient failures may be retried twice; timeout is per attempt in ms.
A server delay over 30 seconds stops the command instead.

Success exits 0. With `--json`, runtime errors go to stderr as a single
document with `error.code`, `error.message` and, when available,
`error.http_status`. Exit 1 distinguishes `API_DISABLED`, `CONNECTION_FAILED`,
`TIMEOUT`, `UNSUPPORTED_VERSION`, `INVALID_RESPONSE` and `HTTP_ERROR` by code.
Invalid settings exit 2; invalid syntax prints usage instead of JSON.
HTTP 401 exits 3.

Import `"ukeSJTU/zotctl" @sdk` in a Native package. Construction is offline.
Only the async call contacts the service. Catch `@sdk.ClientError(failure)`
to inspect the operation, reason, HTTP status and optional retry delay.
Reuse a client to detect an instance change. Zotero 10 with API v3 is
required; the reference version is 10.0.11.

```moonbit
fn main {
  let client = @sdk.Client::new()
  let info = client.server_info()
  println(info.desktop_version)
}
```

## Discover library targets

```sh
zotctl library list
zotctl library list --start 0 --limit 10 --json
zotctl library list --all --json
# On the same Zotero instance, use an exact target returned by the list:
zotctl library get --library group:7 --json
```

`library list` starts with `personal`, then lists local groups in service
order. Group names are not unique: copy the `group:<id>` target, not the
name. The table shows each group's metadata version and leaves it blank for
`personal`. These are selectable targets, not a guarantee of read or write
access. A group's metadata version is not a library version or write condition.

JSON preserves each complete raw group object (including numeric IDs and
versions) under `data[].group`; for `personal` this value is `null`. Use
`data[].library` directly in `--library`, especially in runtimes whose JSON
numbers cannot represent large integers exactly. `meta.server_id` identifies
the bound instance. The list has no single target and isn't an item selection
for `--stdin`. `library list` does not accept `--library`; it validates
configured library targets for syntax only and does not filter the list.

Offsets count `personal` as entry 0. Pass `meta.next_start` as `--start` to
continue with the same page size. The default size is 20; CLI settings may
change it. `--all` ignores the configured page size and cannot be combined
with an explicit `--start` or `--limit`. A full scan keeps the first record
per group ID and reports the resulting count. It is not a snapshot: groups
can be skipped or repeated as pages change. If any page fails or the instance
changes, `--all` emits no partial results.

Native SDK callers use `Client::list_libraries` with the same logical
pagination or `all=true`. Match `LibraryEntry::Personal` or
`LibraryEntry::Group(group)` and use the same client to select `personal_library()`
or `group_library(group.id)` without fetching contents. See the independent
[Native SDK example](examples/groups/groups_test.mbt).

## Inspect the selected library

```sh
zotctl library get
zotctl library get --library personal --json
zotctl library get --library group:9007199254740993 --json
```

`library get` uses `--library`, then `ZOTCTL_LIBRARY`, then the config file's
`library`, and finally `personal`. A group ID must be a positive signed 64-bit
integer; leading zeros are accepted and removed in output. Each supplied
value must be valid even if overridden. There is no positional target or
support for pagination, `--all`, `--keys`, or `--refs`.

The command first identifies the Zotero 10 / Local API v3 instance. For
`personal`, it only reports the target and server ID; it does not read
account information. For a group, it reads the metadata directly from
`GET /api/groups/{id}` on that instance. It does not inspect contents,
check permissions, access stored credentials, authorize, or fall back to
another library or endpoint. A group 404 is `HTTP_ERROR`, not `ITEM_NOT_FOUND`.
An explicit instance change is `INSTANCE_CHANGED` (exit 4).

JSON `data` has the same shape as a `library list` row: `library` is the
canonical target and `group` is either `null` or the complete raw group metadata.
The two commands do not share a snapshot; group metadata can change between
calls. `meta` contains `schema_version`, `server_id` and `library`, not
pagination or a library version. This output is not an item selection.
The human-readable group detail also shows the name and sync metadata version;
that version is not a library version or a write condition, and even a listed
or readable target does not establish read or write access to its contents.

A target string does not carry an instance ID. When reusing a target across
processes, compare the JSON `meta.server_id` values and only reuse it on the
same instance. If the group detail response omits its instance header, the
CLI reports the instance bound by discovery and sent with the request; the
detail response does not independently prove its source.

## Read local groups from the SDK

`Client::list_groups` reads one page on Zotero 10 with API v3. It defaults to
`start=0, limit=20`. Reuse the same client and pass `next_start` to request
another page. The SDK does not follow response links or scan automatically.
Offset pagination is not a snapshot: edits between requests can repeat or skip
groups. An empty page is valid; a malformed page returns an error, not partial
results.

```moonbit
async fn read_groups(client : @sdk.Client) -> Unit {
  let page = client.list_groups(limit=10)
  for group in page.entries {
    let id : @sdk.GroupId = group.id
    println("\{group.server_id.0} / \{id.0}: \{group.name}")
  }
  if page.next_start is Some(start) {
    let next = client.list_groups(start~, limit=10)
    println("Next page has \{next.entries.length()} groups")
  }
}
```

Names are not unique. `GroupId::parse` accepts canonical positive decimal IDs
through the signed Int64 maximum. Each entry keeps its raw JSON and the bound
server ID, even when the page omits the instance header. A different instance
is an error. The read does not use credentials. A group's `version` tracks
synced group metadata only: it is not a library version, does not indicate
access permissions, and cannot be used as a write condition. Group listing has
no `since` filter or conditional-read variant.

When you already know a group ID, use `Client::get_group` with an ID parsed
from text or taken from a list entry. It reads one group directly without
scanning pages. A `GroupId` does not carry its source, so use a client bound
to the intended Zotero instance.

```moonbit
async fn read_group(client : @sdk.Client) -> @sdk.Group {
  let id = @sdk.GroupId::parse("9007199254740993")
  client.get_group(id)
}
```

To select a group library, use `Client::group_library(id)`. This is offline,
shares the same instance binding and cooldown as the client, and leaves any
personal-library handle unchanged. Use `Library::notes` to preview and strictly
replace an existing note in that group with explicit authorization.
`Library::group_info` uses the shorthand
`GET /api/groups/{id}` and does not fall back to another route. It rejects a
personal-library handle with `InputError` before contacting Zotero.

```moonbit
async fn read_group_library(client : @sdk.Client) -> @sdk.Group {
  let id = @sdk.GroupId::parse("9007199254740993")
  let library = client.group_library(id)
  library.group_info()
}
```

Either metadata detail response must match the requested ID and report the same sync
metadata version in its JSON and `Last-Modified-Version` header. As with
listing, this is not a library version, a write condition, or proof of
permissions. A detectable instance mismatch is `InstanceChanged`; otherwise
HTTP 404 is `HttpError` with status 404, not `NotFound`. A 404 without a
response instance header proves neither which instance answered nor that the
group is absent from the intended instance.

### Read and revalidate one group item

Use `client.group_library(id).items().get(key)` directly; you don't need to
read group metadata first. The item identifies its source with `server_id`
and `library` (`Group(id)` for a group, `Personal` for the personal library).
The same key can refer to different items in different libraries.

```moonbit
async fn read_group_item(client : @sdk.Client) -> Unit {
  let id = @sdk.GroupId::parse("9007199254740993")
  let items = client.group_library(id).items()
  let cached = items.get(@sdk.ItemKey::parse("ABCD2345"))
  let current = if cached.version.0 == 0L {
    cached
  } else {
    match items.get_if_modified(cached.key, cached) {
      NotModified => cached // HTTP 304: keep the cached item
      Modified(item) => item
    }
  }
  match current.library {
    Group(group) => println("\{current.server_id.0} / group \{group.0}: \{current.key.0}")
    Personal => fail("expected a group item")
  }
}
```

Revalidation checks the key and object version first: a different key or a
nonpositive version returns `InputError`. A different library then returns
`LibraryMismatch`. Neither check contacts Zotero. The instance is checked
last; a mismatch returns `InstanceChanged`. Changes to `item.raw` don't change
the cache identity. In exhaustive matches, handle the new `LibraryId::Group` and
`Reason::LibraryMismatch` variants. The shared CLI error mapping for the latter
is `LIBRARY_MISMATCH` (exit 2). For reads and exports, the CLI accepts a group target for
[`item get`](#read-an-item-by-key), [`item list`](#browse-library-items),
[`item children`](#read-direct-item-children), [`search`](#search-across-pages)
and [`export`](#export-selected-books-and-articles). For writes, see the CLI
warnings for [`note create`](#preview-a-note-from-the-terminal),
[`note update`](#replace-an-existing-note-from-the-terminal) and
[`note append`](#append-to-an-existing-note-from-the-terminal). Without
`--dry-run`, a configured group can be written without confirmation.

A group item detail 404 returns `NotFound` with the requested key; it does not
distinguish a missing group from a missing item. Without a response instance
header, a 404 is not proof of which instance answered. Neither read falls
back to the personal library.

### List group items and revalidate a page

Use `items.list()` for a raw group item page or `items.list(top=true)` for
only the top-level route. Raw pages keep the server order and duplicate
entries; `top` still includes independent attachments. Each entry identifies
its group and instance. `since` filters changed objects, not deletions; a 200
empty page is a valid result with its own library version. Use `all=true` to
keep the first occurrence of each key across pages. This is not a snapshot:
concurrent changes can skip items, and a changed page version adds the
`LIBRARY_CHANGED` warning. The aggregate is not a reusable page cache.

```moonbit
async fn check_group_page(client : @sdk.Client) -> @sdk.Page[@sdk.Item] {
  let id = @sdk.GroupId::parse("9007199254740993")
  let items = client.group_library(id).items()
  let cached = items.list(top=true, limit=10)
  if cached.version.0 <= 0L {
    return cached
  }
  match items.list_if_modified(cached, top=true, limit=10) {
    NotModified => cached
    Modified(page) => page
  }
}
```

Revalidation uses a positive **library** version from one raw page, not an
object or group metadata version. Reuse the same instance, library, and query:
`top`, `since` (omitted is different from `0`), keyword, sort, effective
sort direction, start, and limit. Empty pages retain this identity, and changing
`entries` cannot change it. Bad options or an unsuitable cache raise
`InputError` before a wrong library raises `LibraryMismatch`. Both checks are
local. The instance is checked last; an unbound client must discover it first.
Only HTTP 304 means `NotModified`; a 200 page can still be empty. A list 404
is `HttpError`, not proof that the group is missing. Neither list method reads
group metadata first or falls back to the personal library.

### Read direct item children with the SDK

Call `Items::children(parent)` on the selected personal or group library.
Pass a bibliography key to read its direct notes and attachments, then pass an
attachment's own key to read any direct annotations returned by the service.
This does not read the parent, recurse, or make separate content requests.
Fields already present in the response, such as inline note HTML, are
preserved in `Item.raw`. The CLI exposes this read as
[`item children`](#read-direct-item-children).

```moonbit
async fn read_attachment_children(
  client : @sdk.Client,
  attachment : @sdk.ItemKey,
) -> @sdk.Page[@sdk.Item] {
  let group = @sdk.GroupId::parse("9007199254740993")
  client.group_library(group).items().children(attachment, limit=10)
}
```

Rows must belong to that library and point directly to the requested key.
`Item.library` and `Item.server_id` identify the returned rows; an empty page
has the request's `server_id` and the reported library version, but no item
from which to read `Item.library`. If the response omits the instance header,
`server_id` records the request binding, not independent proof of which
instance answered. A successful empty page does not prove that the parent
exists or that there are no annotations. Zotero may omit annotations from
this endpoint; use the [typed annotation scan](#read-notes-and-annotations)
when looking for annotations of one attachment. The synthetic example does
not establish desktop support. HTTP 404 is `HttpError`, not proof that the parent is missing.

Single pages preserve order and duplicates. `all=true` keeps the first row
for each key and the last page's library version; concurrent changes are not
a snapshot and a changed page version adds `LIBRARY_CHANGED`. `since` filters
changed objects, not deletions. Like raw lists, these pages have no `sources`
map entries, but neither single nor aggregate children pages can be used with
`list_if_modified`.

### Read selected group items by key

Call `client.group_library(id).items().get_many(keys)` for one or more keys.
As in the personal library, each distinct input string appears at its first
zero-based input index. Unselected children are ignored, and selecting a child
does not select its parent. `Missing` means the key was not found in a
successful scan of its batch, including a 200 empty page. A request or protocol
failure (including HTTP 404) aborts the whole lookup without a partial report.
If all input keys are invalid, they are handled locally and the report has
no server ID or library version. When at least one key is valid and the scan
succeeds, the report carries the library version from the last page. Traversal
is not a snapshot: `LIBRARY_CHANGED` warns of a version change between pages
or batches.

### Search group items

Use `client.group_library(id).items().search(query)` to search a selected
group without reading its metadata first. A child may be the only hit:
missing ancestors are read from the same group and bound instance, never from
the personal library. By default, search merges hits into their owning
bibliographies. With `include_children`, it returns the actual hits instead.
Author and year filters use the owning bibliography before final pagination.
`sources` maps each result key on the returned page to the matching keys,
including the result itself if it was a direct hit. Search is not a snapshot:
`LIBRARY_CHANGED` warns of version changes between candidate pages, and the
page reports the last candidate page's version. A search page cannot be used
as a conditional list cache. A failure returns no partial page. A missing
ancestor reports the usual item `NotFound`, which does not establish that
the group itself is absent.

### Export selected group bibliographies

Call `client.group_library(id).items().export_items(keys, BibTeX)` with parsed
keys, or use `export_keys` for raw strings. Preflight and native conversion use
only that group and the client's bound instance. See
[Export selected books and articles](#export-selected-books-and-articles)
for CLI examples and selection rules. The SDK supports
[previewing and submitting one group note](#submit-one-note-with-the-sdk)
and submitting [one group batch](#submit-a-batch-of-notes-with-the-sdk) or
[successive group batches](#submit-successive-batches-of-notes-with-the-sdk).
Group `Notes` can preview [replacements](#preview-replacing-an-existing-note-from-the-sdk)
or [appends](#append-to-an-existing-note-from-the-sdk) without writing, then
[submit the preview](#replace-a-previewed-note-from-the-sdk) with explicit
authorization. In the selected library, the CLI can
[create a note](#preview-a-note-from-the-terminal),
[replace an existing note](#replace-an-existing-note-from-the-terminal) or
[append to an existing note](#append-to-an-existing-note-from-the-terminal).
A group selected by environment or config is also a write target. Use
`--dry-run` to preview without attempting a write.

The independent Native SDK examples use synthetic loopback services.
[Group reads](examples/groups/groups_test.mbt) cover library discovery, group
metadata, single-item and multi-key reads, top-level pages with conditional
304, direct children including a synthetic annotation, search through a child
note, BibTeX export, and child-note creation preview. The
[group creation example](examples/groups/group_create_test.mbt) explicitly
requests a grant and submits a child note. The
[group batch example](examples/groups/group_create_batch_test.mbt) submits one
batch and checks the mixed report and recovery evidence. The
[group multi-batch example](examples/groups/group_create_many_test.mbt)
explicitly submits 51 notes in two batches:

```sh
(cd examples/groups && moon test --target native --deny-warn .)
```

## Read an item by key

Replace the sample key with an existing key. Keys have eight characters:
uppercase A–Z except O, and digits 2–9. To read from a group, replace
`GROUP_ID` with its numeric ID.

```sh
zotctl item get ABCD2345
zotctl item get ABCD2345 --library "group:$GROUP_ID" --json
```

For `item get` (single or multiple keys), `item list`, `item children`,
`search` and `export`, `--library` overrides `ZOTCTL_LIBRARY`, then the
config file's `library`, then the default `personal`.
Use `personal` or `group:<id>`. A group ID must be positive ASCII decimal and
fit in a signed 64-bit integer. Leading zeros are accepted (`group:0007` is
reported as `group:7`). These commands check all supplied settings, including
ones overridden by another source. `config get` and `config list` still show
library strings as configured; use `config unset library` on the offending
file to remove an old out-of-range value.

On success, human-readable output identifies the library. JSON preserves the
original item in `data`, including unknown fields and exact numbers. `meta`
identifies the server, selected library and output schema. An invalid single
key exits 2 before any request. For a missing item, the command exits 1. With
`--json`, stderr reports `ITEM_NOT_FOUND`, HTTP status 404, and the requested
library and key in `error.details`. Human-readable stderr says `Item not found`
without the library or key. A group 404 does not establish whether the group
itself is missing. A changed instance exits 4 with `INSTANCE_CHANGED`. Reads
never fall back to another library.

```moonbit
fn main {
  let items = @sdk.Client::new().personal_library().items()
  let key = @sdk.ItemKey::parse("ABCD2345")
  let cached = items.get(key)
  let current = match items.get_if_modified(key, cached) {
    NotModified => cached
    Modified(item) => item
  }
  println(current.item_type)
}
```

Only revalidate a positive object version from the same key, library and
database instance. A 304 response does not carry a new object. Inspect
`item.data` for typed bibliography fields or `item.raw` for the entire object.

## Read multiple explicit keys

```sh
zotctl item get ABCD2345 EFGH5678 ABCD2345 --json
```

Two or more arguments select batch mode. Each distinct key keeps its first
zero-based input index. Extra children are ignored unless explicitly selected.
The JSON `data` array contains `Found` rows with an `item`, or `Failed` rows
with `error.code` set to `INVALID_INPUT` or `ITEM_NOT_FOUND`. Exit 5 means
at least one row failed. A request failure emits no partial report.
Group tables identify the target library. JSON always includes the selected
library; if every key is invalid, there is no request and the server ID and
library version are `null`.

The SDK's `Items::get_many` also accepts a single key. Inspect each entry's
`result` for `Found(item)`, `InvalidKey` or `Missing`. Invalid keys stay local.

## Browse library items

```sh
zotctl item list --library personal --start 0 --limit 20 --json
zotctl item list --library "group:$GROUP_ID" --top --keyword "forest" --sort title --direction asc
zotctl item list --library "group:$GROUP_ID" --since 42 --all --json
```

The [same library settings as `item get`](#read-an-item-by-key) select the
library. Neither the list nor `--top` reads group metadata, fetches item
details, or falls back to personal data. A list 404 reports `HTTP_ERROR`,
not proof that a group is missing.

Unlike search, a page lists raw objects in server order, including duplicate
keys and children, without resolving parents. `--top` selects top-level
objects, including standalone attachments. A single page defaults to 20
objects; follow `meta.next_start` even after a short page. `--all` ignores
the configured page length and cannot be combined with explicit bounds. It
keeps the first copy of each key and warns if the library version changes
during traversal. JSON and `--refs` preserve the selected library and server
identity even when the result is empty. A failed request produces no partial
results.

`--since N` filters for objects newer than N. An empty result is a normal
page with a library version, not a deletion log. For cache validation instead,
pass a single page from `items.list(top=true)` to
`items.list_if_modified(page, top=true)` with the same options and instance.
The cached library version must be positive. Only a 304 means `NotModified`;
a 200 returns `Modified(page)`, even for an empty page.

## Browse the trash

```sh
zotctl trash list --library personal
zotctl trash list --library "group:$GROUP_ID" --top --json
zotctl trash list --start 10 --limit 5 --keys
zotctl trash list --all --refs
```

A `direct` row has its own deletion marker. An `inherited` row has no such
marker: a parent or, for an annotation, a supported ancestor brings it into
the trash. The table's **Source** and JSON's `source_key` name the directly
deleted item (the same key for a `direct` row). `--top` lists only top-level
items; it excludes child items even if they were directly deleted. This read
does not request authorization, and its result does not grant or imply that
an item can be restored or permanently deleted independently.

All four output modes read and validate the full selected scope first, then
sort by descending object version and ascending ASCII key for ties. The
usual start, limit and `--all` options apply; `--sort` and `--direction` are
not supported. JSON and table output expose only the key, type, version and
trash provenance for each row, not raw items or their content. `--refs` uses
the normal selection format with instance, library, and observed personal
account identity. Invalid ancestry, changes to the library version during
pagination, or inconsistent service results fail the read without printing
a partial result.

In the SDK, `Items::list_trash` returns each original `Item` with `Direct` or
`Inherited(ancestor_key)` evidence. `Items::trash_tags` checks the selected
trash scope's direct item tags (including tags on inherited rows) against
the service's `(name, type)` pairs, even when the tag service returns no
rows. Missing tag arrays or deduplication that loses an evidenced `(name,
type)` pair therefore fail verification. Tag counts are the service's
reported counts, not counts in the selected trash scope. There is no CLI
`trash tags` command.

Run the [standalone SDK example](examples/trash_browse/main.mbt) against
its own synthetic loopback fixture after preparing local dependencies:

```sh
(cd examples/trash_browse && moon run . --target native --release --deny-warn)
moon test tests/trash.mbtx --target native --deny-warn
```

## Move items to the trash or restore them

```sh
zotctl item trash ABCD2345 EFGH2345 --dry-run --json
zotctl note trash NATE2345
zotctl attachment trash FILE2345 --library group:7 --dry-run
zotctl trash restore ABCD2345 --library personal
zotctl trash list --all --refs | zotctl trash restore --stdin --dry-run
```

These commands change only the selected items' **direct** deletion flags.
`item trash` and `trash restore` accept bibliographies, notes and ordinary
attachments; `note trash` and `attachment trash` reject any other item type.
Annotations and embedded images are not supported. Pass keys or an entire
`--refs` document via `--stdin`, not both. The source must match the chosen
instance, library and observable personal account. `--stdin` never prompts;
noninteractive writes need an existing grant. Dry runs and no-ops do not
request authorization.

Restoring an inherited-only child is a skip, not a restore: there is no direct
flag to clear. After clearing its own flag, a child may still inherit a deleted
parent. Restoring a parent can make some children visible without modifying
their flags; it never clears a child's own flag. A child explicitly moved to
the trash stays directly marked after its parent is restored. The preview
separates the parent's observed state from a selected parent's proposed flag;
neither predicts final visibility.

Zotctl never sends file paths or contents and does not read or upload files.
The Zotero service can inspect files or migrate old attachment paths even when
reading a bibliography. Supported attachments include linked URLs, imported
files and snapshots with a safe leaf filename, and legal linked files in a
personal library. Zotero may reconstruct a `storage:` path from the filename
or convert a linked path using its preferences; a filename alone does not
prove the old path is stable. If a linked path changes and Zotctl cannot
verify the configured base directory, the result is `WRITE_UNKNOWN`, even
if the filenames match. Restoring can also remove `dc:replaces` merge tracking
on other items that Zotero saves automatically. Group saves can
update audit metadata; group stored-attachment saves may also update or clear
its `lastRead` setting in the personal library. Zotctl does not write those
records or settings itself and cannot enumerate all such effects in advance.

Writes send at most 50 keyed items per batch, each with its original positive
object version and a Boolean deletion flag. They neither create missing items
nor permanently delete anything. Checks and writes are not atomic; a parent
can change after the last read. An unconfirmed result or conflict stops later
batches. `WRITE_UNKNOWN` means the request might have saved an item, even if
it returned a per-item error. Readback is evidence of current state only; never
retry blindly. Invalid options exit 2, missing authorization exits 3, an
overall conflict exits 4, and partial or unknown results exit 5.

SDK consumers use `Items::trash` / `Items::restore` or `trash_many` /
`restore_many`, then bind a one-shot operation with `preview.operation()`.
Pass a grant or an explicit authorization callback to `submit`; `report()`
returns the latest local evidence without issuing a request. The
[standalone SDK example](examples/trash_write/main.mbt) uses only synthetic
loopback data and a substitute grant:

```sh
(cd examples/trash_write && moon run . --target native --release --deny-warn)
moon test tests/trash.mbtx --target native --deny-warn
```

## Permanently delete trashed items

```sh
zotctl trash delete BAAK2345 --library personal --dry-run
zotctl trash delete BAAK2345 NATE2345 --library group:7 --dry-run --json
# Only after checking the preview and accepting the consequences:
zotctl trash delete BAAK2345 --library personal --accept-cascade
```

Select 1–50 explicit item keys (before deduplication). There is no `--stdin`
or clear-all mode. Every selected item must carry its own trash flag and be a
bibliographic item, note or ordinary attachment. An active or inherited-only
item, annotation or embedded image is not a valid explicit target, even when
its ancestor is also selected. Duplicate inputs and explicitly selected
children covered by a selected ancestor remain in the original input mapping,
but only the topmost selected roots are sent. Anonymous personal libraries
can only preview; a positive personal account is pinned to its numeric route.

The dry run lists visible affected keys, types, direct trash flags and roots,
without reading credentials or asking for permission. **Deletion is permanent
and visible impact is not exhaustive.** Zotero can erase unmarked child notes,
attachments, annotations and embedded images, storage directories and related
caches, reading settings and collection memberships. Zotero may remove incoming
relations on other items and save those source items. A group file attachment
can also clear synced personal reading settings. Zotctl does not itself read
or write attachment files, remote paths or settings. Neither rollback nor
successful removal from disk is guaranteed.

Execution requires `--accept-cascade`, independently of write authorization.
The last validation and DELETE are not atomic. A single DELETE checks only
the original object's version, not descendants; a batch checks the library
version only at the start. Another client can restore an item or add a child
that still gets erased, and a batch may partially apply. A single confirmed
204 identifies the deleted target; a matching batch 204 confirms only request
completion (`data: []` and `meta.request_completed: true` in JSON). Batch
`WRITE_UNKNOWN` sends per-input evidence to stdout, plus a diagnostic on
stderr. Single `WRITE_UNKNOWN` only uses stderr. Readback shows current state,
not what this DELETE accomplished; do not retry blindly. Invalid input exits 2,
missing authorization 3, an overall conflict 4 and an unknown outcome 5.

SDK callers use `Items::delete` for a single target or `Items::delete_many`
for one physical batch even if it compresses to one root. Call
`preview.operation().submit(accept=AcceptPermanentCascade, authorize=...)`
when ready to write. This operation cannot be replayed, and `report()` reads
local evidence without any request, including after cancellation. The
[standalone SDK example](examples/trash_delete/main.mbt) uses only a synthetic
loopback service and a substitute grant:

```sh
(cd examples/trash_delete && moon run . --target native --release --deny-warn)
moon test tests/trash.mbtx --target native --deny-warn
```

## Browse collections

Collection browsing is read-only and does not load credentials. Use `--library
personal` (the default) or `--library group:<id>` with the usual environment
and config settings. The commands below require a local Zotero service:

```sh
zotctl collection list --top --library group:7
zotctl collection list --parent 'Research/Transformer' --all
zotctl collection get 'name:ABCD2345' --json
zotctl collection tree --json
zotctl collection items 'Research/Transformer' --recursive --top --start 0 --limit 10 --refs
```

A selector that looks like a valid Zotero key is treated as a key; use
`key:ABCD2345` to require a key or `name:ABCD2345` to match that exact name.
Unprefixed selectors with `/` are complete paths from a root. Matching is
case-sensitive, with no prefix matching and no empty path segments. For a
literal name containing `/`, use `name:A/B` or the collection's key. If a
name or path matches multiple collections, stderr lists every candidate key
and its path; choose a key to disambiguate. `tree --json` returns a stable
preorder with zero-based `depth`, a component array `path`, and each raw
`collection` object.

`list` browses all collections by default. Use `--top` for roots, or `--parent`
for one parent's direct children. `items` includes eligible child items by
default; `--top` restricts the member list to top-level items. `--recursive`
scans only the selected subtree and removes duplicates before applying page
bounds. `list` and `items` accept `--start`, `--limit`, or `--all` without
explicit bounds. `items --keys` and `--refs` emit only item keys from the
requested page and cannot be combined with each other or with `--json`.
Ordinary multi-page browsing may report `LIBRARY_CHANGED`. Trees, name/path
resolution, and recursive member scans reject inconsistent snapshots instead
of emitting partial results. An absent collection exits 1, ambiguity exits 2,
and a changed instance or conflicting version exits 4.

The SDK exposes `Library::collections()` for either library type. `get` takes
a `CollectionKey`; `resolve`, `children`, `items`, and `tags` accept `Key(key)`,
`Name(name)`, or `Path([root, child, ...])`. The SDK path components may contain
literal slashes. `list` and scoped queries return `Page` values. `tags` covers
one collection (optionally its top-level members) and reports the service's
library-wide count for each tag/type pair, not a count within the collection.
`get_if_modified` uses the cached object's version, and `list_if_modified`
uses the cached single page's library version with the original query bounds,
`top`, and `since`. Cached versions used for revalidation must be positive. A
known positive personal user ID is pinned to `/users/<id>`; failures never
fall back to `/users/0`. For anonymous personal records (ID 0), or pages that
have never proved a positive personal ID, revalidation fetches and validates a
fresh response without a conditional header. Empty pages do not establish an
ID, and an unsolicited 304 cannot reuse a cache entry. An accepted 304 must
carry the same instance and a version no greater than the requested version;
a list 304 must also report the cached total. A `Modified` empty increment
is not `NotModified`.

Scoped reads check the live collection before and after the range query to
avoid accepting an unscoped result from Zotero for a missing collection.
Member rows are also checked for membership, using parent items for child
rows. These checks do not turn separate HTTP requests into an atomic server
snapshot. A 404 only proves a collection is absent if it comes from the bound
instance.

The [standalone SDK example](examples/collection_browse/main.mbt) resolves a
path and reads its members using only a temporary loopback service:

```sh
(cd examples/collection_browse && moon run . --target native --deny-warn)
moon test tests/collections.mbtx --target native --deny-warn
```

## Browse tags

```sh
zotctl tag list --query 'read' --starts-with --limit 10
zotctl tag list --include-trashed --all --json
zotctl tag list --items --item-query 'Alice 2024' --item-query-mode titleCreatorYear --query 'paper'
zotctl tag list --top --library group:7 --item-type book --item-tag 'Reading' --item-key BKKK2345
zotctl tag get 'C++ 中文 || notes' --library group:7 --json
```

These are read-only loopback commands; they never request authorization or use
saved credentials. `--library` selects `personal` (the default) or `group:ID`,
using the same settings precedence as item reads. `tag list` matches exact-case
substrings, or prefixes with `--starts-with`. It orders by exact name, then type
(manual `0` before automatic `1` for the same name). `--start` and `--limit`
page the verified matches, not the server's raw results. JSON `meta.total` is the
number of matches before pagination. `--all` ignores the configured limit and
cannot be combined with explicit page bounds.

`--items` and `--top` are mutually exclusive. The former accepts tags on
matching active items and active annotations of matched attachments. The latter
accepts only direct tags on matching top-level items, not tags exclusive to an
attachment's annotations. `--item-query` selects members of Zotero's quick-search
results independently of `--query`, which searches the returned tag names.
`--item-query-mode` accepts `titleCreatorYear` (default) or `everything`. The
`everything` results can include children of matching parents without a text
match on each child. Those children must still meet the other item conditions;
`--top` excludes them. Repeat `--item-tag` to require all
the specified literal labels (use `--item-tag=-name` for a leading hyphen), or
repeat `--item-key` to restrict to those item keys. `--item-type` accepts Zotero's
type filter syntax. An item must satisfy every requested item tag directly; a
parent and child cannot supply different parts of that filter. An item-tag name
containing `||`, leading/trailing whitespace, or the literal prefix `\-` cannot
be represented in the filter; `tag get` handles such names as literal path
segments.

The SDK's `library.tags().list()` reads the entire tag directory, including tags
attached only to trashed items. The CLI's default `tag list` instead uses
`active_only=true`: it reads complete active item data, including an annotation
read when attachments are present, and verifies direct membership. An item-scoped
list reads the complete tag aggregate and verifies membership against item data;
ordinary filtered item scopes can require both a full active read and a separate
matching-item read. When combining an item keyword with keys, types, or tags,
the SDK intersects the combined results with a separate keyword-only result set
from Zotero. It does not fetch full text or verify individual text matches.
Expanded children identified as trashed contribute no tags, but contradictory
responses are still rejected. These reads can be expensive. They must agree on
instance and library version, but do not create a snapshot or expose item bodies.
Tag rows normally lack a library identifier, so the SDK relies on the selected
route and response metadata; it does not infer an account from links or follow
links supplied by Zotero.

Zotero omits the tags array on some active records such as embedded images. If
there are unresolved candidates when this happens, the command fails with
`TAG_MEMBERSHIP_UNAVAILABLE` and no stdout rather than silently dropping tags.
Use `--include-trashed` without `--items` or `--top` to read the full directory
without membership verification. A present empty tag array is not an omission.
Neither filtering nor verifying membership changes `numItems`: it is the count
reported by Zotero for the library, not the number of matching/untrashed items.

`tag get NAME` returns one object, not a list. Its count can aggregate both
types even though the returned type defaults to manual; it is not a manual-only
count. A matching row with count zero is absent in the selected library. A
404 from the bound instance in a group can mean the group or tag is missing;
an empty HTTP 500 is a service error, not a missing tag. Failures go to stderr.
No command falls back to a different library or loads an external tag link.

The [standalone Native SDK example](examples/tag_browse/main.mbt) uses only
synthetic loopback data:

```sh
(cd examples/tag_browse && moon run . --target native --deny-warn)
moon test tests/tags_sdk.mbtx --target native --deny-warn
moon test tests/tags.mbtx --target native --deny-warn
```

## Delete tags from a library

```sh
zotctl tag delete 'to review' 'C++' --dry-run --json
zotctl tag delete 'to review' --library group:7 --dry-run
zotctl tag delete 'to review' --library group:7 --non-interactive
zotctl tag delete --dry-run -- '-'
```

`tag delete NAME...` removes matching manual and automatic tag associations
from the selected library, including trashed items, child items and annotations.
It does not delete items or edit annotations directly. Zotero may clear tag
colors and advance affected item versions. Unlike `tag remove`, it does not
take item keys or a piped selection. Preview first: normal execution uses the
usual write authorization and does not ask for an additional confirmation.

`--dry-run` does not load credentials or ask for authorization. It reports the
library and its version, original inputs (zero-based), and duplicates pointing
to their first occurrence. Available type and `numItems` values are reported
by the service; type 0 can include multiple types. Do not add the counts as
if they counted distinct items. The preview does not enumerate every affected
item or color. Anonymous personal libraries are preview-only. A signed-in
personal deletion must first verify the account and then stays on its numeric
library route. IDs beyond Zotero's safe integer range are refused rather than
rounded. No write or authorization is attempted if **any** name is
missing: `TAG_NOT_FOUND` identifies the first missing input by index, not name.

Supply 1–50 names before deduplication. Matching is case-sensitive and exact;
the command does not trim names or infer Unicode equivalences. Since Zotero
normalizes names when resolving IDs, only spellings listed exactly in its
complete catalogue can be submitted. Empty names, control characters, leading
or trailing whitespace, `||`, and batches that would split differently on the
server are rejected. Literal `+`, `%`, interior spaces and a single interior
`|` can be used. Put `--` before names beginning with a hyphen.

The command sends one conditional DELETE. A confirmed HTTP 204 means the
request completed (`data: []`, `meta.request_completed: true`), not that any
individual deletion can be attributed to it. Unknown results keep an array in
original input order on stdout and a diagnostic on stderr. In text mode stderr
also identifies the original library and instance, the version before submission,
and the verification version when available. Read-only checks report whether a name is `present`, `not_listed`, or `not_verified` in the
original library; none proves what the DELETE did. Do not retry blindly. Exit
codes include 1 for not found, 2 for invalid input, 3 for missing permission,
4 for a version or identity conflict, and 5 for an unknown result.

The SDK exposes `library.tags().delete(names)` for the immutable preview. Call
`preview.operation().submit(authorize=...)` to submit, and retain the operation
if you need to inspect `operation.report()` after cancellation. The
[standalone example](examples/tag_delete/main.mbt) previews, submits, and reads
back using only a synthetic loopback fixture and a fake grant:

```sh
(cd examples/tag_delete && moon run . --target native --deny-warn)
moon test tests/item_tags.mbtx --target native --deny-warn -f 'tag delete*'
```

## Add or remove direct item tags

```sh
zotctl search --tag 待读 --all --refs | zotctl tag add 组会 --stdin --dry-run
zotctl tag add 'to review' ABCD2345 EFGH5678 --dry-run --json
zotctl tag remove C++ ABCD2345 --library group:7 --non-interactive
zotctl tag add --dry-run -- '-组会 || later' ABCD2345
```

`tag add NAME KEY...` and `tag remove NAME KEY...` affect only direct tag
associations on the listed items. They do not delete, rename, or recolor tags
across the library and do not recurse into children. Names are literal and
case-sensitive: `C++`, internal spaces, and `||` are not expressions. Put
options before `--` when the name starts with a hyphen. Names must be nonempty,
with no leading/trailing whitespace or controls. To ensure Zotero's trim and
NFC normalization cannot rename them, this write path conservatively accepts
printable ASCII and the BMP unified Han blocks U+3400–U+4DBF and U+4E00–U+9FFF.
Other or decomposed spellings are refused rather than silently normalized.

Adding an existing name is a no-op, including when the tag is automatic.
New tags are manual. Removing an absent name is a no-op; other names and tag
types are retained. An omitted tags array is not an empty array. Unknown tag
properties, ambiguous duplicate names, and names that could be rewritten block
that item. `--dry-run` shows the actual before/after tag arrays and skip or
refusal reasons and does not request authorization.

Use positional keys **or** `--stdin`; a pipe must contain one complete
`--refs` document, with `user_id` for a nonempty personal selection. It is
validated through EOF before item reads. Empty input does nothing; an empty
structured selection still checks its source. Repeated keys take their first
position. Positional personal writes bind to the account proven by the first
item detail; a positive ID remains fixed for later reads and writes. The
selected library is never changed based on stdin. Pipes and `--non-interactive`
can use a saved grant but never prompt, even if stdin is a terminal; interactive
positional execution may request permission. All-skipped submissions do not
need a grant.

Live bibliography items, notes, and replay-safe `linked_url` attachments can
be changed. A selected child note or link must have a verified live top-level
bibliographic parent in the same library and retains that parent. An unconfirmed
parent write does not advance that proof. Annotations, embedded images,
file attachments, and records with unsafe retained values (such as nonempty
Extra, unstable text, or unsafe roles, ISBNs, note bodies or attachment
metadata) are refused. The command does not print note bodies, file paths,
credentials, or raw service error messages.

Updates use list POST with a positive object version and the complete intended
array, in batches of at most 50 changes. Each batch checks the original skips,
pending items, applicable parents and current schema. The final read and POST
are not atomic. A request that might have written is not retried. Follow-up
read-only evidence may show that current tags match, but cannot attribute the
result to this process. One positional key gives one JSON object (or an error
on stderr); multiple keys or stdin give ordered per-item results. Partial or
uncertain execution exits 5; request-level failures before any results leave
stdout empty. Single-item text errors include the HTTP status and read-only
check when known. If a later grant collides with an identifier, the report
keeps prior results and masks that identifier (`null` in JSON, `[redacted]`
for a text item key).

The SDK exposes `library.tags().add_items(name, keys)` and `remove_items`, both
returning a bound `ItemUpdatePreview`. Call `operation()` then `submit` with an
explicit grant or authorization callback to write. When displaying an SDK
report, use `operation.report_redactions()` to suppress identifiers marked
after a credential collision. The [standalone Native example](examples/item_tags/main.mbt) uses only synthetic
loopback data, including the grant:

```sh
(cd examples/item_tags && moon run . --target native --frozen --deny-warn)
moon test --target native  # includes the root-package SDK tag tests
moon test tests/item_tags.mbtx --target native --deny-warn
```

## Add or remove direct collection memberships

```sh
zotctl collection add 'Research/Reading' ABCD2345 EFGH5678 --dry-run --json
zotctl collection remove 'key:CHLD2345' ABCD2345 --non-interactive
zotctl search 'transformer' --library group:7 --all --refs |
  zotctl collection add 'Research/Reading' --library group:7 --stdin --dry-run
```

These commands use the same key, exact name and full path selectors as
`collection items`. `remove` only removes the specified direct relationship:
it does not delete anything or remove memberships in nested collections.
`add` appends the collection to the existing list if absent. Repeated keys
use their first input position; already satisfied items are checked but are
not written. `--dry-run` shows only collection membership differences; it
never loads credentials. Omit it to execute a fresh preview with authorization
rules identical to `item update`. Use positional keys **or** `--stdin`, never
both. Stdin accepts a complete `--refs` document, not newline-separated keys.
Use `set -o pipefail` in shells that support it to see upstream query failures:
zero-byte stdin is a no-op, not evidence that a query succeeded.

Nonempty personal item selections include `meta.user_id` from the original
query (still schema version 1). This prevents a selection from being applied
to the same keys under another logged-in account. If this evidence is
missing, regenerate the selection. The value `0` verifies that the local
service still reports anonymous access, but does not identify a unique
account. Neither a matching instance nor a matching numeric route alone
makes reads and writes atomic. Group selections retain the existing format.
Export continues to accept its existing structured and bare-key formats.

Eligible targets are live top-level bibliographic items, independent notes,
and independent `linked_url` attachments whose original data can safely go
through Zotero's full replay. No child is automatically replaced by its
parent. Stored and linked-file attachments, including entries with a legacy,
relative, or absolute path, are not updated: the write could normalize a path,
and an unchanged filename in a response is not proof it did not. Linked URL
records must have no path or filename. The current check accepts omitted or
empty charset values, not names that Zotero may canonicalize. Attachment
metadata and note bodies must be replay-safe. For attachment titles and URLs,
the conservative normalization check accepts ASCII and unified Han characters;
use percent-encoded URLs where appropriate. Nonempty Extra or ISBN can
make bibliography replay unsafe.
Invalid or duplicated membership keys are never treated as an empty list.

Writes use only the original item key, positive object version, and complete
new membership list. Batches carry at most 50 changes. The collection and
selector are rechecked across authorization and preflight, but a collection
can still change after the last read and before Zotero saves an item. When an
outcome is unknown, the SDK reads only the original target keys for current
state; matching membership does not establish which request caused it. It
never automatically replays a write. For batch errors (exit 5), inspect the
per-item report on stdout and diagnostics on stderr before acting again.
Execution identifies the collection by key; only a preview shows its name.
A first request explicitly refused for lack of authorization returns exit 3
and only stderr; a later refusal preserves earlier results.

The SDK exposes `Collections::add_items` and `Collections::remove_items`,
which return a preview. For keys from a personal item page, pass its
`Page::personal_user_id()` as `personal_user_id?` to bind the account. Call
`.operation().submit(authorize=...)` to execute that bound plan. The
[standalone Native example](examples/collection_membership/main.mbt)
uses only a temporary loopback service and an in-memory synthetic grant:

```sh
(cd examples/collection_membership && moon run . --target native --deny-warn)
```

## Create, rename and move collections

```sh
zotctl collection create Papers --dry-run --json
zotctl collection create Transformer --parent 'Research/Papers' --library group:7
zotctl collection update 'key:CHLD2345' --name 'Reading queue' --dry-run
zotctl collection move 'Research/Papers' --parent 'name:Archive' --dry-run
zotctl collection move 'key:CHLD2345' --root --library group:7
```

These use the same selectors, configuration and `--library` as collection
reads. `--dry-run` only reads and shows the original target and proposed
name and parent. A dry run or a rename/move with no change does not load a
credential or prompt for permission. Names are trimmed, must be nonempty and
cannot contain newlines or terminal control characters. A name need not be
unique: after creation, use its assigned key to select it unambiguously.
A collection cannot move under itself or a descendant.

The CLI prepares one preview before asking for permission, then revalidates
it and sends a single-element POST array. Strict updates carry the original
object's key and version and only submit fields that changed: they never
create a replacement key or overwrite unspecified relations. An identified
personal user is pinned to the numeric route; an empty library or anonymous
user uses the local personal route. Separate requests are not atomic: there
is no server-side comparison of the parent chain, and the account behind the
anonymous route may change after the last read.

With `--non-interactive`, missing permission exits 3. Instance changes and
version conflicts exit 4. Exit 5 (`WRITE_UNKNOWN`) means Zotero may already
have saved the change: check the reported candidates or current key in the
same library and do not retry blindly. Even one candidate does not prove
that this command created it. Errors print diagnostics on stderr, leaving
stdout empty. Success reports the key and applicable versions.

In the SDK, `preview_create`, `preview_update`, `preview_create_many` and
`preview_update_many` return a bound preview. Call `operation()` before
submitting, and retain the operation to query `report()` after cancellation.
Physical batches contain 1–50 entries in one library, preserve input order
in the report, and are not transactions. A move cannot depend on another
move in the same batch; split dependent moves and preview each separately.
No batch or unknown write is automatically replayed.

Separately, SDK-only `put_or_create` and `patch_or_create` require explicit
`AllowCollectionCreation` when preparing the preview. PUT replaces the name
and parent and can clear existing relations; PATCH changes only supplied
fields. A missing key requires a name, and Zotero may still create a key
that vanishes between the final read and save. A validated 204 acknowledges
that route and library version, not whether the key was created or updated;
read the key back to inspect it. These two methods are not used by the CLI.

The [standalone SDK example](examples/collection_writes/main.mbt) writes and
reads back a collection on its own temporary loopback fixture:

```sh
(cd examples/collection_writes && moon run . --target native --deny-warn)
```

## Permanently delete collections

Preview first. `collection delete` erases collections, not their items. It is
not `collection remove`, which only removes specified direct memberships.

```sh
zotctl collection delete 'Research/Reading' --dry-run --json
zotctl collection delete 'key:CHLD2345' 'name:Archive' --library group:7 --dry-run
# Only after reviewing the preview and accepting permanent cascade risk:
zotctl collection delete 'Research/Reading' --accept-cascade --non-interactive
```

One to fifty positional selectors use the same key, exact name and full path
rules as `collection get`. There is no `--stdin` or extra confirmation prompt.
Repeated selections resolve to the first occurrence of each key. If a selected
ancestor covers another explicit target, the preview shows the overlap and the
request targets the ancestor only. With multiple input selectors, the CLI uses
one physical batch, even when just one dispatch root remains. Split larger
inputs explicitly and preview each batch again. Missing, trashed, invisible, or
ambiguous targets are rejected. Missing `--accept-cascade` on a non-preview
invocation exits 2 without networking or accessing credentials. Dry runs never
request or load credentials. A personal library identified only as user `0`
can be previewed but cannot be deleted from; identified personal requests stay
on the original numeric account route. Groups use the selected group route.

The preview names the instance, library, original selections, dispatch roots,
visible descendant keys and paths, and each affected collection's direct member
keys (including readable trashed items). An indirect child does not count as a
direct member; its direct parent must appear in the same complete scan.
**Even an apparently empty leaf can have hidden trashed descendants.**
Permanent deletion can erase those collections and their membership
relationships too. The preview is always incomplete; items themselves are not
deleted.

Execution revalidates the original visible impact before acquiring permission,
after authorization, and at the final submission gate. `--non-interactive`
forbids a permission prompt, not use of an existing permission. The final read
and DELETE are not atomic. A single DELETE uses the original object version;
Zotero only rejects a newer object version. A batch uses the original library
version; Zotero checks it at the start and erases each key in a separate
transaction. External edits and partial effects remain possible. Neither
request is replayed automatically.

A trusted empty 204 confirms a single deletion but **only request completion**
for a batch, not a result for each key. Batch JSON always uses a `data` array:
a preview puts ordered input rows there (with `action`, `roots`, and `impact`
in `meta`); a trusted 204 returns `data: []` with `meta.request_completed: true`.
Confirmation requires one matching instance header and a valid,
nondecreasing library version. The HTTP client
rejects illegal, duplicate or nonzero length framing and transfer encoding on a
204; it cannot observe stray bytes the server did not frame as a body. A definite
refusal leaves stdout empty and exits by cause (1–4). A lost or otherwise
untrustworthy receipt exits 5 (`WRITE_UNKNOWN`). The same-library original-key
check, when safe, reports currently present, absent, or not verified; it does
not attribute the state to the DELETE. An absence requires a fresh verification
of the original library after that key’s 404. A single unknown result is
reported on stderr only. A batch preserves one unknown stdout row per original selector,
with its index, original key and version, check, and covering root or duplicate
information. Diagnostics remain on stderr. A retry delay that collides with
the known grant is not printed or reported. The cooldown still applies,
but later calls to the same service (including from a new SDK client)
omit the delay while that cooldown is active. Do not retry blindly.

In the SDK, `library.collections().delete(selector)` and `delete_many(selectors)`
return a bound immutable `CollectionDeletePreview`. Keep the operation from
`preview.operation()` and call `submit(accept=AcceptPermanentCascade,
authorize=...)`, passing an authorization callback. Inspect `operation.report()`
for the latest snapshot, including after cancellation. The [standalone Native
SDK example](examples/collection_delete/main.mbt) uses only an ephemeral loopback
fixture and a synthetic grant, and reads the surviving item back:

```sh
(cd examples/collection_delete && moon run . --target native --deny-warn)
moon test --target native collection_delete_preview_test.mbt \
  collection_delete_submit_test.mbt collection_delete_recovery_test.mbt
moon test tests/collections.mbtx --target native --deny-warn -f 'collection delete*'
```

## Read direct item children

`zotctl item children KEY` takes one parent key and uses the
[same library settings as `item get`](#read-an-item-by-key). A bibliography
can return its direct notes and attachments. Take an attachment key from the
first result and use the same library in the second command:

```sh
LIBRARY="group:$GROUP_ID"
zotctl item children ABCD2345 --library "$LIBRARY" --json
# Replace FILE2345 with an attachment key from the first result.
zotctl item children FILE2345 --library "$LIBRARY" --json
```

Compare `meta.server_id` before combining results from separate commands.
This read does not fetch the parent, recurse, or make separate content
requests. The table does not show inline note HTML, but `--json` preserves
raw objects, which may include note bodies. Use `--keys` or `--refs` to
select keys without printing bodies.

Use `--start`, `--limit`, `--sort`, `--direction` and `--since` as with
`item list` (defaults: start 0, configured limit or 20, `dateModified desc`).
A single page preserves order and duplicate keys; follow `meta.next_start`
even after a short page. `--all` ignores the configured limit and cannot be
combined with explicit `--start` or `--limit`. It keeps the first occurrence
of each key and reports `LIBRARY_CHANGED` if the version changes between
pages. `--since` filters changed objects, not deletions. A failed request
produces no partial output. HTTP 404 is `HTTP_ERROR`, not proof of a missing
parent.

Only annotations returned by the service are visible. An empty page does not
prove the parent exists or that it has no annotations, and the synthetic tests
do not establish what Zotero Desktop returns. For targeted discovery use [`annotation list`](#read-notes-and-annotations)
instead of treating attachment children as an annotation inventory. On empty
pages JSON and `--refs` still identify the **selected** library, not independently observed item
provenance. If the response omits the instance header, `meta.server_id` records
the request binding only, not independent proof of which instance answered.

## Read an attachment location from the SDK

Use an existing attachment key and the same library handle that supplied it:

```moonbit
async fn read_location(
  library : @sdk.Library,
  key : @sdk.ItemKey,
) -> @sdk.AttachmentLocation {
  // Keep the returned URL private. Do not print or open it.
  library.attachments().file_url(key)
}
```

`file_url` reads `/items/{key}/file/view/url`. It requires a 200 `text/plain`
response (optionally with a single `charset=utf-8` parameter) and a body
containing exactly one URL in UTF-8, without a BOM, whitespace, or newline.
`file_location` and `view_location` have the same signature but read the
302 `Location` header from `/items/{key}/file` and `/items/{key}/file/view`,
respectively. None falls back to another endpoint.

All three use the selected personal or group library without an item or
parent lookup. They require a matching, unambiguous instance header and
return the original encoded URL with the request's instance, library and
key. These fields do not prove file existence, accessibility, ownership,
or path safety.

The SDK neither follows redirects nor decodes the URL to a path, checks the
file system, or opens a file. Treat the URL as sensitive and do not log it.
Only `file:///` URLs with a nonempty local path and conservative ASCII URI
syntax are accepted (drive letters and percent escapes are allowed, except
`%00`). A literal comma is rejected because repeated HTTP headers are joined
with commas; some real filenames containing commas may therefore not be
supported, though `%2C` is accepted. Raw spaces, non-ASCII characters, query
and fragment syntax, and remote authorities are rejected. Percent escapes
are not a guarantee of valid UTF-8 or a safe path.

Without an explicit instance conflict, a 400 or 404 is `HttpError`. If the
response identifies a different instance, `InstanceChanged` takes precedence.
A 404 does not distinguish a missing item from a missing group. These reads
are SDK-only; CLI file availability checks are separate and not implemented
by these methods. The [independent group example](examples/groups/group_attachment_test.mbt)
uses only a synthetic loopback service and does not establish desktop or
filesystem behavior:

```sh
(cd examples/groups && moon test --target native --deny-warn . --filter '*group attachment*')
```

## Find and open local attachments

```sh
zotctl attachment list --parent ABCD2345 --all --json
zotctl attachment list --parent ABCD2345 --start 0 --limit 10 --refs
zotctl attachment get EFGH5678 --library "group:$GROUP_ID" --json
zotctl attachment path EFGH5678
zotctl attachment open EFGH5678
zotctl open ABCD2345 --attachment EFGH5678
```

Use the same `--library`, `ZOTCTL_LIBRARY`, or config `library` setting as for
`item get`. All requests use the selected library; nothing falls back to the
personal library. `attachment list` validates a bibliographic parent and its
complete direct children before filtering attachments and applying pagination.
`--keys` and `--refs` use the same filtered page; empty lists succeed. `list`
and `get` show controlled metadata (library, key, version, parent, type and
mode), without probing files or displaying raw data.

`attachment path` alone prints the resolved, readable regular-file path (a
single line, or `data.path` with `--json`). It does not download or follow HTTP
redirects. It rejects external links and unsupported attachment modes before
requesting an address; only `imported_file`, `imported_url`, and `linked_file`
are supported. The encoded local file URL is decoded once as UTF-8; `+` stays
literal. Invalid UTF-8, encoded separators, controls, dot components and
ambiguous Windows paths are rejected. Treat the returned path as sensitive.

`attachment open KEY` requires a declared `application/pdf`, a case-insensitive
`.pdf` suffix, and a `%PDF-` signature from a read-only regular-file handle.
`open PARENT` scans all direct members and starts the reader only when exactly
one qualifies and all others are known to be unusable. Use `--attachment KEY`
to check only the selected member's file, with no fallback. Multiple eligible
PDFs return ordered `error.details.candidates`; zero return
`error.details.reasons` keyed by attachment. An uncertain I/O failure, HTTP
failure (including address 404), or invalid response stops the operation.

On POSIX, the CLI resolves parent-directory aliases, rejects final symlinks and
executable files for `open`, and passes the same canonical absolute path as one
argument to `open` (macOS) or `xdg-open` (Linux). The launcher is looked up in
absolute `PATH` entries with no fallback, and called once without a shell.
Both `path` and `open` check the filesystem of the canonical path before opening
it and recheck the file handle. macOS requires `MNT_LOCAL`; Linux allows ext2/3/4,
XFS, Btrfs, F2FS, ZFS, tmpfs, ramfs, and overlayfs by filesystem type. Unknown or
network filesystems are rejected. On Windows the path must be drive-absolute on a fixed or RAM drive,
without reparse points, device names or alternate streams; the system PDF
association is invoked with `ShellExecuteW`. These checks cannot establish
what medium backs a local filesystem or eliminate a concurrent replacement
between the check and launch. Launcher success means the system accepted the
request, not that a reader rendered the document. Launcher output is not
forwarded; successful `open` reports the library and key, never the path.

For scripts, `--json` uses query/error envelopes with `meta.schema_version: 1`.
Failures leave stdout empty and retain applicable HTTP status on stderr.
`INVALID_INPUT`, `EXTERNAL_LINK`, `UNSUPPORTED_ATTACHMENT`, `NOT_PDF`,
`UNSAFE_PATH`, and `MULTIPLE_PDFS` exit 2; `ACCESS_DENIED` exits 3;
`FILE_NOT_FOUND`, `NOT_REGULAR_FILE`, `NO_USABLE_PDF`, `OPEN_FAILED`, and
`IO_ERROR` exit 1. Service errors use the existing mappings; a malformed file
URL response is `INVALID_RESPONSE`, not a missing file.

The SDK's `Library::attachments().list(parent, start?/limit?/all)` and
`Attachments::get(key)` return `Page[Item]` and `Item` respectively, preserving
raw metadata and versions. They bind each successful response to the selected
instance and reject conflicting, incomplete or changing child scans. They do
not probe the filesystem. The independent group example above demonstrates
record discovery → detail → `file_url` entirely on synthetic loopback data.

## Write attachment records

```sh
zotctl attachment create --mode linked_url --title 'Reference' --url 'https://example.org/reference' --dry-run --json
zotctl attachment create --mode imported_file --title 'Report' --filename 'report.pdf' --content-type application/pdf --parent ABCD2345 --dry-run
zotctl attachment create --mode imported_url --title 'Report' --url 'https://example.org/report.pdf' --filename 'report.pdf' --library group:123 --dry-run
zotctl attachment link /absolute/local/report.pdf --title 'Local report' --dry-run
zotctl attachment update EFGH5678 --title 'Revised title' --dry-run --json
```

These commands write **one attachment record**, not file contents. `linked_url`
requires an absolute HTTP(S) URL and forbids a filename. `imported_file`
requires a safe filename and forbids a URL. `imported_url` requires both.
Neither imported mode fetches the source or uploads a file. `create` and `link`
can make standalone or bibliographic child records. Storage names are single
filenames, not paths; `.zotero` prefixes are reserved (case-insensitive).
Use URLs with no whitespace or credentials and an ASCII host (use ASCII
Punycode for internationalized names). Media types are bare, such as
`application/pdf`, without parameters.

`link` is personal-library only. It checks an absolute, readable local regular
file using the read-only `attachment path` probe, without opening a reader,
copying, moving or overwriting the file. The actual link request sends the
vetted path to Zotero and stores it in the library. Zotero, not the client, may
read the file or compute a hash. The probe cannot prevent replacement between
inspection and use. The SDK validates path syntax and library only; SDK callers
must ensure the file is readable, local and regular.

`update` requires an existing non-trashed attachment and at least one change
option. It edits title, source URL (`linked_url` or `imported_url` only), or
media type (file modes only), and sends only changed fields with the existing
key and positive version. It cannot switch modes, reparent, set file state,
change path/filename, or create a missing attachment. Zotero merges the
record before saving and may recode an existing linked path using its current
base-directory settings; preservation is not guaranteed when an old path
cannot round-trip. Titles reject control characters and are trimmed for preview,
comparison and submission; the client does not equate Unicode normalization
forms. Zotero may normalize on save, and an `unchanged` reply is not reported
as an update.

`--dry-run` reads only the target and needed parent/current version; it never
recovers credentials or submits. Values in the preview are hidden. A real run
reads independently, with no authorization needed for no change. Otherwise
it uses the existing instance-bound authorization flow; `--non-interactive`
never prompts. Group storage records (`imported_file`, `imported_url`) require
permission to edit files as well as the library, even for metadata changes.
The Local API's normal reads do not confirm either permission, so preview
success does not imply edit access. Group records may sync or be visible to
other members.

`--json` uses the v1 envelope. Success includes the confirmed key and version;
use `attachment get KEY` in the same library and instance for read-back.
Input and permission errors exit 2 and 3; conflicts exit 4, and an uncertain
write exits 5 (`WRITE_UNKNOWN`). A matching current record, a similar
candidate key, or a missing target is read-only evidence, not proof of which
operation saved or whether a write must be retried. A per-item 400 can occur
after save and receipt generation failed. When Zotero stores a local link
relative to its base directory, the recovery check reads its file address in
the same library without opening or probing the file. An unavailable address
makes the candidate check incomplete; checked candidate keys are still shown.
Inspect the original library and instance, and do not blindly repeat failed or
uncertain writes. Write output does not print paths, complete URLs, raw service
replies or credentials.

The SDK uses `AttachmentDraft` or `AttachmentEdit` with
`Attachments::preview_create` / `preview_update`; the resulting
`AttachmentPreview` holds a single immutable write intent for its original
client, library and instance. Call `submit` with an explicit grant and inspect
`outcome` even after cancellation. The independent Native consumer in
[`examples/attachment_records`](examples/attachment_records) demonstrates
create → get by confirmed key → update on a synthetic loopback service only.
Run the fixture-backed example with
`moon test tests/attachment_records.mbtx --target native --deny-warn`.

## Upload an attachment file (SDK only)

Use `library.attachments().upload(key, bytes, filename, mtime, condition)` to
prepare an `UploadSession` for an existing, non-trashed `imported_file` or
`imported_url` attachment in that library. The SDK does not read a local path.
Give it an immutable `Bytes` snapshot, a safe bare filename, and a modification
time in milliseconds (0, or `10_000_000_000` through `9_007_199_254_740_991`).
The protocol limit is strictly below 4 GiB; the Native single-`Bytes` size and
available memory impose lower limits. A zero-length file is allowed. The SDK
computes MD5 only for protocol compatibility, not for file authenticity.

Choose `New` to require no saved synced hash or `Replace(old_md5)` to require
that exact lowercase 32-digit hash. These conditions are on Zotero's **synced
hash**, not the item version or the file on disk. In particular, `New` can
overwrite a file already on disk with no synced hash. Neither condition protects
against independent changes on disk. Zotero decides whether the file is editable.

Call `session.run(() => client.authorize("My SDK app"))` on the original client.
The session asks for a grant before application and again before registration,
but not for the raw byte transfer. A single-use grant cannot be reused; a
remembered grant may be returned by both calls. `Exists` means Zotero reported
matching bytes (it may already have saved the mtime); no transfer follows.
`Registered(version)` confirms registration and reports the library version.

Inspect the last confirmed `phase` and `status` via `session.outcome()`, even
if the task was cancelled. If registration stopped **before dispatch** and
`can_resume` is true, `session.continue_registration` rechecks the target and
requests another grant without applying or transferring again. The temporary
grant expires one hour from application dispatch, measured with a monotonic
clock and a conservative wall-clock limit. The session cannot be saved or
recovered across processes. The SDK never automatically retries a POST.

On `Unknown`, first inspect the attachment in the original Zotero library
before deciding whether to apply again. After unknown registration, the SDK
can report a read-only comparison of the visible filename and hash, the observed
item version and disk mtime. Matching values do not prove this upload wrote
them; disk mtime is not compared with the supplied synced mtime. Zotero may have
moved the file before a failed save; the SDK does not roll it back. Unused
staging is left to the service to expire. Do not log upload URLs, credentials,
filenames, file data, or raw service and authorization replies.

Bytes go only to the fixed HTTP loopback receiver on the authority just checked
by the SDK. The transfer sends only `Host`, `Content-Type`, `Content-Length`,
and the HTTP library's fixed, stateless `User-Agent: moonbit-http-client/1.1`
and `Accept-Encoding: gzip,identity`. It carries no API credentials, cookies,
instance or API version headers, write tokens, or file conditions. This assumes
the loopback listener does not change between the preflight and the send.
Checking the response identity does not prove that no bytes were sent earlier.

The [independent Native example](examples/upload_session) targets only a
synthetic loopback fixture. Run it offline with:

```sh
moon test tests/upload_session.mbtx --target native --deny-warn
```

## Read notes and annotations

```sh
zotctl note list --parent ABCD2345 --json
zotctl note list --library group:123 --all --keys
zotctl note get NATE2345 --json
zotctl annotation list --attachment FILE2345 --type highlight --start 0 --limit 10 --json
zotctl annotation get MARK2345 --json
```

Use the same library and compare `meta.server_id` across separate commands.
`note list --parent` verifies a bibliographic record and reads only its direct
notes. Without `--parent` it scans the selected library's notes, including
independent notes. `annotation list` verifies the attachment and scans the
selected library's `itemType=annotation` pages, because attachment children
can omit annotations. Only exact parent matches are returned; `--type` adds a
case-sensitive exact filter and cannot be blank. No command reads a file,
full-text content, or saved credentials, or requests permission or writes.
The detail commands read only the requested key: a recorded parent key does
not establish anything about the current parent or its ancestors.

Lists scan **every source page** in service `dateModified desc` order even
when requesting a small result page. They then paginate the matches:
`--start` and `--limit` work together; `--all` ignores the configured limit
and conflicts with either explicit pagination option. JSON `meta.total` and
`meta.next_start` describe the filtered result, not the source scan. `--keys`
prints the resulting keys; `--refs` additionally preserves the selected
library and instance for a selection consumer. The default table summarizes
the results without displaying note bodies. Details show stored text without
rendering HTML and neutralize terminal control characters.

JSON v1 adds key, selected library, object version, and `parent_key` (null
for an independent note) without forwarding raw objects. The note field
`note` is exact, unsanitized stored HTML: treat it as sensitive. Annotation
JSON includes `annotation_type`, `annotation_text`, `annotation_comment`,
`annotation_color`, `annotation_sort_index`, `annotation_page_label` and
`annotation_position`. Missing optional fields are null; existing values,
including unknown types, page labels and opaque position strings, are not
rewritten or interpreted.

The SDK exposes `Library::notes()` and `Library::annotations()`. Each handle
has `list` and `get`, returning typed `NoteRecord` or `AnnotationRecord`
entries. Their `item` retains the original `Item` (including `raw`);
`parent` retains the recorded key, and the typed text fields hold original
values. For example:

```moonbit
async fn highlights(
  library : @sdk.Library,
  attachment : @sdk.ItemKey,
) -> @sdk.Page[@sdk.AnnotationRecord] {
  library.annotations().list(attachment, annotation_type="highlight", all=true)
}
```

List scans require matching instance and library identity and reject bad rows,
conflicting duplicates, incomplete scans, changes to the reported total or
version, and request failures rather than emitting partial results. This is
not a snapshot guarantee: for `users/0`, an unanchored scan checks that raw
personal-library IDs agree with each other, not which account owns that ID.
An empty result indicates only that the service returned no matching rows,
not that an attachment truly has no annotations. Real Desktop behavior for
annotation discovery remains to be verified against an isolated library with
known annotations; the [independent Native example](examples/groups/group_reading_test.mbt)
uses only synthetic loopback data:

```sh
(cd examples/groups && moon test --target native --deny-warn . --filter '*follows typed notes*')
```

## Write annotations from the SDK

The CLI still only supports `annotation list` and `annotation get`. In the
Native SDK, use `Library::annotations()` in the selected personal or group
library. A reader integration supplies the attachment key, its Zotero
`annotationPosition` JSON **string**, and the sort index for that position:

```moonbit
async fn preview_mark(
  library : @sdk.Library,
  attachment : @sdk.ItemKey,
  reader_position : String,
  reader_sort_index : String,
) -> @sdk.AnnotationPreview {
  let draft = @sdk.AnnotationDraft::new(
    attachment,
    Highlight,
    position=reader_position,
    sort_index=reader_sort_index,
    color="#ffd400",
    selected_text="An optional selection",
  )
  library.annotations().preview_create(draft)
}
```

Position must be a nonempty JSON object with unique member names. The SDK
preserves the string as provided; it neither generates nor validates reader
geometry. The sort index uses ASCII digits: PDF `00000|000000|00000`, EPUB
`00000|00000000`, HTML seven or eight digits. Supported attachments are
imported files, imported URLs with file content, and linked files in the
personal library. Linked URLs and group linked files are not supported.
The six annotation kinds are `Highlight`, `Underline`, `StickyNote` (`note`),
`FreeText` (`text`), `Image`, and `Ink`.

A preview identifies the target, versions, and field names without fetching
authorization or showing annotation contents. When ready, get explicit local
permission with `client.authorize(...)` and call `preview.submit(grant)` once.
Use the key from `Created` or `Updated` with `annotations.get(key)` to read
back the saved record. For edits, use `AnnotationEdit::new(...)` and
`annotations.preview_update(key, edit)`. Omitted fields stay unchanged; use
an empty string to clear optional text. Only highlight and underline accept
selected text or can convert into one another. If the position differs, also
supply its sort index, even if the index itself is unchanged. Only changed
fields are submitted; confirmation and recovery still check fields you supplied
explicitly. If `fields` is empty, skip authorization and submission.

The SDK trims optional text and compares it exactly, without Unicode NFC
equivalence. Zotero's NFC normalization can cause an extra submission, an
`Unchanged` receipt, an unconfirmed result, or a missed recovery candidate.
The displayed author name is not the authorization identity. The SDK cannot
independently determine group annotation ownership or the external-annotation
flag. A preview and a grant do not guarantee write permission; no operation
falls back to another library. Preflight rechecks the attachment, but cannot
lock it atomically across the read and write. Zotero can invalidate its own
cached preview when an image/ink position or ink color is changed; the SDK
does not manage that cache.

Do not replay an `Unknown` submission. Check `outcome()` for available
status and read-only evidence: an update can be checked by its original key;
a creation can list candidate keys. The SDK also checks conflicts reported
for the submitted item this way, without sending another write. Neither one
matching candidate nor an empty result proves whether the write occurred. Cancellation before dispatch
leaves no result and does not spend a one-use grant. If cancelled after
possible dispatch while unconfirmed, the SDK propagates cancellation and
retains `Unknown` without starting recovery; the caller can start a new
same-library `annotations.get` or `annotations.list` to check manually.

Run the [independent Native example](examples/annotation_writes/main.mbt)
with a synthetic loopback service (no Zotero installation or credentials):

```sh
(cd examples/annotation_writes && moon run . --target native --deny-warn)
```

## Read indexed attachment text

```sh
zotctl fulltext get ABCD2345
zotctl fulltext get ABCD2345 --library group:7 --offset 0 --length 1000 --json
```

The key must identify an attachment in the selected library. The command reads
its detail and then the locally indexed cache. It does not read files, download
attachments, start indexing or request authorization. There is no key-list mode.

Every call fetches the entire cached response and counts its Unicode scalar
values locally; a small slice does not reduce transfer or scanning cost.
Offsets are zero-based scalars, not bytes, UTF-16 code units or grapheme
clusters. Omit `--length` for the rest of the text. Zero length and offsets at
or past the end return an empty fragment without a next offset. Empty cached
text is also a successful read. The default view includes the original index
statistics and neutralizes terminal controls while retaining tabs and newlines.

The v1 JSON `data` contains the exact `content` fragment, `total_scalars`,
`offset`, `length` and `next_offset`, plus Zotero's unmodified `indexed_pages`,
`total_pages`, `indexed_chars` and `total_chars`. Absent statistics and absent
continuations are `null`; statistics describe the cache, not the returned
fragment, and are not used to infer completeness. `meta` identifies the instance,
library and attachment and includes separate `object_version` and
`fulltext_version` values. Use a JSON parser that preserves 64-bit integers
when you need exact versions or statistics.

An **attachment detail** 404 from the selected instance is `ITEM_NOT_FOUND`.
A **cache** 404 from that same instance is `FULLTEXT_UNAVAILABLE` (exit 1). Its
JSON `error.details.reason` is `CACHE_MISS` for likely indexable file attachments,
`NOT_APPLICABLE` for link-only or clearly unsupported file attachments, or
`UNAVAILABLE` when the earlier record did not provide enough evidence. These
are inferences from the earlier detail: the attachment may have changed before
the cache request. Missing, blank or ambiguous instance identity returns
`INVALID_RESPONSE`; a different instance returns `INSTANCE_CHANGED` (exit 4).
Those errors retain HTTP 404 when applicable and never return partial content.

The SDK's `library.fulltext().changes(since)` discovers cached attachment
versions in the selected library (`0` includes the initial set, including
version zero). It does not return a library version, and the largest observed
version is not a reliable cursor. `fulltext.get(key, offset?, length?)` reads a
fragment or returns a distinct unavailable result. Discovery and multiple reads
are not snapshots: compare the fulltext versions before joining fragments, and
restart at offset zero if the version changes. See the offline
[Native SDK example](examples/groups/group_fulltext_test.mbt).

## Write attachment fulltext from the Native SDK

The CLI remains read-only for fulltext. Use `library.fulltext()` in either a
personal or a group library to preview and replace the cache of an existing,
non-trashed, cacheable file attachment. A same-instance cache miss permits a
write; an unverified 404 does not. The SDK does not extract text, index files,
or generate statistics.

Build a `FulltextUpdate` from an `ItemKey` and exact `content`. Empty strings,
newlines and non-BMP characters are allowed. Optional `indexed_chars`,
`total_chars`, `indexed_pages` and `total_pages` must be nonnegative JS-safe
integers. When both values of a pair are supplied, indexed cannot exceed
total. Omitted statistics are neither sent nor compared, and Zotero isn't
required to preserve them when replacing content.

- `fulltext.preview_put(update)` reads one target. If it needs a write, obtain
  an explicit grant with `client.authorize(...)` and call
  `fulltext.put(preview, grant)` once. PUT is unconditional on the server.
- For `fulltext.preview_write_many(updates, version)`, get `version` from
  `library.items().list(limit=1).version` **on the same `Library`**. An opaque
  version value cannot prove its provenance: neither an object version nor a
  value from `fulltext.changes()` is a library condition. A batch takes 1–10
  distinct keys, including any later skipped. `fulltext.write_many(preview,
  grant)` sends one conditional POST for the remaining items, even if only
  one needs a write, using the original condition. It never splits or
  advances the condition automatically.

Previews do not authorize and expose no content. Execute with the same
client and library: the SDK rechecks the target and its complete cache,
skips exact matches, and will not spend a one-use grant if nothing can be
dispatched. Preflight is not an atomic snapshot or compare-and-swap. The
single PUT can race with external indexing; the batch condition is checked
once at batch entry, not between items. Read a confirmed update back with
`fulltext.get(key)`.

Reports are in the original input order. `Skipped` is a local no-op;
`Unchanged` is a server receipt. `NotDispatched` and `TargetChanged` are not
writes. Inspect `Rejected`, `VersionConflict`, and `Unknown` without assuming
that an uncertain write had no effects. A `Matches` check compares current
content and all supplied statistics; it does not establish that the update
was applied. Do not replay an unconfirmed write. To keep a receipt through
cancellation, hold `preview.operation()` before calling `operation.submit(grant)`;
inspect `operation.report()` afterward. Cancellation propagates and does not
start more recovery reads.

Run the [independent Native example](examples/fulltext_writes/main.mbt) to
see a PUT, a single conditional POST, and both read-backs against an offline
loopback fixture:

```sh
(cd examples/fulltext_writes && moon run . --target native --deny-warn)
```

## Check a library

```sh
zotctl check
zotctl check --library group:7 --json
zotctl check missing-doi --type journalArticle
zotctl check missing-attachment --refs | zotctl tag add 待下载 --stdin --dry-run
```

Bare `check` runs all three rules in one complete, read-only scan of the selected
library. The table and JSON contain one row per affected key, sorted by key.
Each row lists all matching rules in this order: `duplicates`, `missing-doi`,
`missing-attachment`. JSON uses `data` rows with `key`, `reasons`, and
`partners` (key plus match kind for each duplicate partner); `meta` identifies
the instance, library and library version. The `check duplicates` subcommand
keeps its existing table and JSON formats (see below).

- **`missing-doi`:** a field declared applicable by the instance's Schema is
  absent or whitespace-only. Invalid nonblank DOI values are not missing;
  `extra`, URLs and other fields are not searched for DOIs. Schema 44 declares
  DOI for all 37 bibliographic types; notes, attachments and annotations are not
  checked. Other versions require an explicit, unambiguous DOI field or
  base-field mapping for each checked type. A combined duplicate check uses
  the same mapped value. Missing or conflicting evidence is an error, not proof
  of inapplicability. Without `--type`, any active item whose type the SDK
  cannot classify fails the check, even if the Schema omits that type.
  Discovery, the Schema document, and every item page (including a rescan)
  must provide the same Schema version.
- **`missing-attachment`:** no active `imported_file`, `imported_url`, or
  `linked_file` attachment record directly names the bibliography as its
  `parentItem`. Web links, standalone files, embedded images and trashed records
  do not count. This does not check MIME type, file paths, downloads or whether
  any file can be opened. For the serialization contract, see Zotero desktop
  10.0.11's `app/omni.ja`: `server_localAPI.js` (`Items` and `toResponseJSON`),
  `item.js` (`Item.toJSON`, which omits `parentItem` for standalone items in the
  default response), and `attachments.js` (`linkModeToName`).

Any check accepts `--type TYPE` for one known bibliographic item type; duplicate
matching is then limited to that type on both sides. The bare command and each
subcommand support `--keys`, `--refs`, or `--json` (choose at most one). When
using a subcommand, put check-specific options after it (for example,
`check missing-attachment --library group:7 --refs`). Global options such as
`--config` still work on either side. `--strict` only changes the success exit code, to 6 when there are findings; an
empty report still exits 0. Errors never produce a partial report or selection.
Run `zotctl check --help` or `zotctl check <rule> --help` offline for options.
Review selections before writing; when piping in automation, ensure the check
succeeded and account for exit 6 if using `--strict`.

SDK callers can use `ukeSJTU/zotctl/duplicates.check_library_rules` with an SDK
`Library`, optional `rules` and optional `item_type`. See the independent
[synthetic loopback example](examples/library_check/main.mbt):

```sh
mkdir -p examples/library_check/.mooncakes
cp -R .mooncakes/. examples/library_check/.mooncakes/
(cd examples/library_check && moon run --frozen --target native --deny-warn .)
```

## Resolve DOI metadata with the SDK

Import `ukeSJTU/zotctl/doi` and construct `@doi.Resolver::new()`. Use
`resolve(doi)` for one input or `resolve_many(inputs)` for a batch. No Zotero
process, `Client`, library selection, grant, or credential store is needed.
There is no CLI command for DOI resolution.

Results keep zero-based `input_index` values and the normalized DOI, when
available. In a batch, equivalent DOI spellings share one resolution and
retry budget; `duplicate_of` points to the first input with that DOI. Metadata
is not cached across calls, and editing one result does not change another.
An invalid input makes no request. A DOI whose entire suffix is `.` or `..`
is normalized but returns `UnsafeDoiPath` without a request: either spelling
could be interpreted as a path segment even when percent-encoded.

A valid, safely representable DOI requires network access and a Native runtime
with working DNS and system TLS trust. The resolver sends the normalized DOI in
a GET path to `https://doi.org/` with
`Accept: application/vnd.citationstyles.csl+json` and standard HTTP protocol
headers. It can follow DOI content negotiation to these exact agency routes:

- Crossref: `https://api.crossref.org/v1/works/{same DOI}/transform`
- DataCite: `https://data.crosscite.org/{same DOI}`

Each target is validated and rebuilt before a new HTTPS connection, which
verifies the peer hostname against system trust. Only 301, 302, 303, 307, and
308 with one unambiguous absolute HTTPS `Location` are eligible. Redirects
with a different DOI, ambiguous dot segments, a query or
fragment, a non-default port, or credentials are not followed. Loops and more
than five hops are rejected. Other agencies, publishers, relative redirects,
and arbitrary routes are not supported. Nothing from the local Zotero API,
including headers, library contents, or grants, is sent. The resolver does not
use proxy settings, pass cookies, or provide a switch to disable TLS checks.

`Resolved` provides the final trusted host (`record.source.host()`) and a
single unmodified CSL JSON object. Accepted media types are
`application/vnd.citationstyles.csl+json`, `application/csl+json`, and
`application/json`. The body must be strict UTF-8 JSON without duplicate keys
and contain a type and record identifier (a title, an id, or a DOI). Reading
stops above 4 MiB of decoded data. A missing DOI in a valid record is allowed;
a malformed or conflicting returned DOI is classified separately for review.
This API does not map fields to Zotero or check whether a record is ready to
import.

A resolver allows two simultaneous HTTP attempts, shared by its batches and
single calls. Each attempt has its own positive `timeout_ms` (default 10 s).
Interrupted connections, timeouts, and HTTP 429, 502, 503, or 504 get at most
two extra attempts across the entire redirect chain, after 500 ms and 1 s by
default. Valid `Retry-After` seconds or HTTP dates (UTC) take precedence and
pause only the affected service on that resolver. A request does not wait more
than 30 s for a service cooldown; the failure can report remaining whole
seconds rounded up. Cancellation stops queued work. Failures report typed
reasons and known service/status information—not response bodies, raw
redirect URLs, or underlying exception strings.

The [independent SDK example](examples/doi_resolution/main.mbt) is offline.
After installing this checkout's dependencies, run it in an isolated workspace
using those dependencies:

```sh
moon test tests/doi_resolution.mbtx --deny-warn
moon test doi --target native --deny-warn
```

The DOI tests exercise synthetic loopback traffic. They do not contact the
real DOI foundation or agency services.

## Check for duplicate bibliographies

```sh
zotctl check duplicates
zotctl check duplicates --library group:7 --json
zotctl check duplicates --keys
zotctl check duplicates --strict --refs
```

This read-only check scans all active bibliographic items in the selected
personal or group library. It ignores the configured page limit and excludes
trash, notes, attachments, annotations and unknown types. It never requests
write permission, queries a DOI registry, or merges or edits items.

- **Exact DOI:** the same valid normalized DOI, even if the other metadata is
  incomplete. Bare DOIs, `doi:` labels and `doi.org`/`dx.doi.org` HTTP(S) links
  are supported. Only URL paths are percent-decoded, once. Normalization
  does not establish that a DOI is registered.
- **Metadata candidate:** at least one item has no DOI and both have the same
  nonempty title, first author's surname or institution name, and year. This
  folds whitespace and ASCII letter case, not accents or punctuation. Invalid
  nonblank DOI text is not treated as missing. Candidates need human review;
  two items with different valid DOIs do not match on metadata alone.

The table and `--json` report each affected key and the evidence for each
partner; pairs are not merged into clusters. JSON uses `data` rows with `key`
and `partners` (`key` and `kind`, either `exact_doi` or `metadata_candidate`).
Its `meta` identifies the server, library and library version. `--keys` and
`--refs` are alternative selection outputs, mutually exclusive with each
other and with `--json`. A nonempty personal `--refs` selection includes the
observed `meta.user_id` (zero means anonymous). An empty selection has no
account field.

A successful scan exits 0 by default. With `--strict`, it still prints the
complete report, but exits 6 when it finds any exact match or candidate and
0 otherwise. Inconsistent paging, invalid data or a changed instance never
produces a partial report or selection. A change in library version during
paging starts one full rescan; a second change fails with `VERSION_CONFLICT`.
Do not feed a failed or unreviewed duplicate selection into a write command.

SDK callers can import `ukeSJTU/zotctl/duplicates` for `normalize_doi`,
`MatchInput` and `find_matches` without contacting a service, or call
`check_library` with an SDK `Library` to get the complete keyed report. The
[independent Native example](examples/duplicates/main.mbt) demonstrates both
paths, with only a synthetic loopback service for the library check. Use the
checkout's installed dependencies to build it without network access:

```sh
mkdir -p examples/duplicates/.mooncakes
cp -R .mooncakes/. examples/duplicates/.mooncakes/
(cd examples/duplicates && moon run --frozen --target native --deny-warn .)
```

## Review reading material by source

```sh
zotctl read ABCD2345 EFGH5678 --json
zotctl read ABCD2345 --only annotations --library "group:$GROUP_ID"
zotctl read ABCD2345 --fulltext
zotctl read ABCD2345 --only fulltext --json
```

`read` takes explicit bibliographic item keys, not stdin. By default it reads
abstracts, direct notes, attachment records, and the annotations returned by
Zotero for those attachments. `--fulltext` adds complete cached text and its
original index statistics; it does not index or read a file. Use `--only`
with exactly one of `abstract`, `notes`, `attachments`, `annotations`, or
`fulltext`; it cannot be combined with `--fulltext`. Annotation-only and
fulltext-only reads include the attachment key and version so the content
can be attributed to the right source, even when filenames are identical.

The JSON v1 `meta` identifies the selected library and instance. Each `data`
entry includes its original zero-based `index`, validated `key` if known,
and `status`: `success`, `partial`, `failed`, or `skipped`. Repeated valid keys
are read only at their first occurrence; invalid keys are reported without
repeating the input. Unrequested fields are omitted, and requested empty
lists are `[]`. A failed component can also be absent; inspect `error` (first
problem) and `errors` (all resource problems) for the source key, stage,
reason, and HTTP status when known. An empty attachment or annotation list,
or incomplete indexing statistics on a successful cache read, is not an
error. All-success exits 0, a batch with unfinished entries exits 5, and an
invocation failure (including no valid keys) exits 1–4 with empty stdout.

The read validates parent and child identities, checks ownership across the
batch, and scans annotations at most once in the selected library. A failed
scan never publishes part of a page set. A child claimed by two parents, or
also observed as a bibliographic parent, is omitted from the affected child
lists and is not used for annotations or fulltext. An instance conflict stops
further requests without rebinding or discarding material already verified.
These reads do not form a snapshot. The command does not write, authorize,
use saved credentials, open attachments, check file paths, or follow links.
Requested note bodies remain original HTML, including links; nothing is
executed. Treat the output as untrusted if displaying it elsewhere.

In the SDK, import `ukeSJTU/zotctl/reading` and pass a selected `Library` and
nonempty array of `ItemKey` values. `@reading.read(library, keys)` uses the
default selection; pass `selection=WithFulltext` to include caches or e.g.
`selection=OnlyAnnotations` to select one kind. The result carries typed
parent items, note and annotation records, and fulltext content with object
and cache versions. The parent `Item` retains its raw record; unlike the CLI,
the SDK does not redact fields already present in that response.

The [independent Native example](examples/groups/reading/main.mbt) follows a
highlight back through instance, group, parent and attachment, then prepares
an escaped child-note draft against the bibliographic parent key. `read` never
submits such a draft. For an explicit write, call the existing `Items::create`
with authorization (or use `note create`); get the created key from the receipt
and read it with `Notes::get` (or `note get`) in the same library. Verify the
instance, returned key, parent and body before treating the note as confirmed.
The [isolated write/read-back test](tests/auth.mbtx) uses a credential substitute.

From the repository root, build and run the synthetic reading checks without a
desktop library. Build both release targets before running `tests/read.mbtx`;
the independent workspace resolves its own dependencies on the first build.

```sh
moon build --target native --release
(cd examples/groups && moon build --target native --release --deny-warn ./reading)
(cd examples/groups && moon test --target native --deny-warn .)
moon test tests/read.mbtx --deny-warn
```

## Search across pages

```sh
zotctl search --author Smith --year 2024 --limit 2 --json
zotctl search "attention" --library "group:$GROUP_ID" --fulltext --year 2020..2025 --all
```

Search accepts the same library settings as `item get` and `item list`.
Zotero handles keywords and sorting (`--sort dateModified --direction desc`
by default). Add `--fulltext` to include indexed text. Zotctl reads candidate
pages in order and resolves child hits to their parent bibliography. It reads
missing ancestors from the selected library and instance, without reading
group metadata first or falling back to personal data. It filters by author
and year before applying `--start` and `--limit` (0 and the configured page
size, which defaults to 20). This may require a full library scan. Use
`--include-children` to see the individual matches instead; author and year
still apply to the owning bibliography. Author substrings match personal or
institutional authors, ignoring ASCII case and repeated whitespace. Years
use the first standalone four-digit year in the bibliographic date.

`--all` ignores the configured page size and cannot be combined with
explicit page bounds. Tables identify the selected library on each row.
JSON preserves the raw item objects and includes the selected library,
server ID and last candidate page's library version, even for empty results.
`meta.total` counts final matches, `meta.next_start` is null on the last page,
and `meta.sources` maps only the returned results to their matching keys.
`LIBRARY_CHANGED` warns that a scan may be incomplete; run it again against a
stable library. A missing ancestor reports `ITEM_NOT_FOUND` with the selected
library and requested key in JSON diagnostics. Failed searches return no
partial results.

```moonbit
fn main {
  let items = @sdk.Client::new().personal_library().items()
  let query = @sdk.ItemQuery::new(author="Smith", year="2024")
  let page = items.search(query, limit=2)
  for item in page.entries {
    println(item.key.0)
  }
}
```

## Pipe a selection

```sh
zotctl search "forest" --library personal --all --refs | zotctl export --library personal --stdin -o references.bib
zotctl item list --library personal --top --keys | zotctl export --library personal --stdin
zotctl search "forest" --library "group:$GROUP_ID" --all --refs |
  zotctl export --library "group:$GROUP_ID" --stdin -o group-references.bib
```

Use `--refs` to carry the server ID and library with the ordered keys.
`export --stdin` reads through EOF and validates the entire selection before
contacting Zotero. It rejects a different library (`LIBRARY_MISMATCH`) before
checking the instance (`INSTANCE_CHANGED`). Select the same library on both
ends; export never adopts the source library. Bare keys, one per line, are
looked up only in the receiving library without verifying their source.
Using the wrong receiving library can select unrelated items with the same
keys. Prefer `--refs` when possible. Empty selections cannot be exported.

`search`, `item list`, `item get` and `item children` emit selections only on
complete success. Use `--keys` or `--refs` for selections. `--json` returns
item objects, not a selection accepted by `export --stdin`. Check both
process exit codes: stdin cannot reveal the producer's exit status or detect
a bare list truncated exactly between complete lines. A list can include
non-bibliographic items, which the exporter rejects. Producing a selection
with `item children` does not make child items eligible for BibTeX export.

## Export selected books and articles

```sh
zotctl export ABCD2345 EFGH5678 --format bibtex
zotctl export ABCD2345 EFGH5678 -o references.bib
zotctl export ABCD2345 EFGH5678 --library "group:$GROUP_ID" -o group-references.bib
```

CLI export accepts explicit keys or `--stdin`. The receiving library is
selected by `--library`, then `ZOTCTL_LIBRARY`, then the config field
`library`, with `personal` as the default. Group reads and conversion stay
in the selected group; there is no personal fallback.

In the selected personal or group library, the SDK's `Items::export_items`
takes parsed keys and `BibTeX`. `Items::export_keys` accepts strings and
reports malformed keys alongside missing or non-bibliographic selections
in `ExportInputError`, using each distinct input's first zero-based index.
Only top-level bibliographic items are eligible. An empty selection has no
per-key issues; any selection issue or failed request during preflight stops
before conversion. Selection errors exit 2 in the CLI.

After preflight, the SDK requests one native conversion for the whole
selection on the bound instance. This is not a snapshot: changes in library
version between preflight pages do not prevent conversion. Zotero controls
final order and citation keys. The SDK checks record boundaries, count and
key uniqueness before returning the native text unchanged. It does not check
LaTeX syntax or infer which object produced each record. A response without
an instance header is accepted but cannot establish its source.

Without `-o`, stdout contains only the validated text. Use `-o` rather than
shell redirection to protect existing output: the CLI writes an exclusive
sibling file ending in `.zotctl.tmp`, closes it and renames it over the target.
An existing temporary file blocks the operation and is left untouched.

## Development

The default build target is Native. The root package contains the SDK.
The CLI in [cmd/zotctl](cmd/zotctl) uses clap for argument parsing, tabular
for tables, directories for platform detection and MoonBit's async standard
I/O. The module declares keyring for future credential storage.

```sh
moon fmt --check
moon check --deny-warn
moon test
moon build --release
moon test tests/item.mbtx --deny-warn
moon test tests/children.mbtx --deny-warn  # direct children and synthetic attachment annotations
moon test tests/attachment.mbtx --deny-warn  # synthetic service, temp files and POSIX launcher substitutes
moon test tests/reading_records.mbtx --deny-warn  # typed reading commands against a synthetic service
moon test tests/fulltext.mbtx --deny-warn  # indexed text, statistics and cache diagnostics using loopback
moon test tests/search.mbtx --deny-warn
moon test tests/export.mbtx --deny-warn
moon test tests/config.mbtx --deny-warn
moon test tests/library.mbtx --deny-warn  # library discovery and details against a synthetic service
moon test tests/collections.mbtx --deny-warn  # isolated Release CLI with loopback and credential substitutes
moon test tests/bibliography_update.mbtx --target native --deny-warn  # strict update CLI and independent SDK example
moon test tests/status.mbtx --deny-warn  # exercises the release binary on loopback
moon test tests/schema.mbtx --target native --deny-warn  # global schema directories and snapshot output
```

The release build prints the executable path. Run that file with `demo` or
`demo --json` to use the CLI directly.

## License

[Apache-2.0](LICENSE). Zotctl is an independent project unaffiliated with Zotero.
