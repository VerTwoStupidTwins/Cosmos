# Portable knowledge

Nisaba owns the library on the mounted array. Keep the content outside Cosmos.
The Markdown files are authoritative. Lugh builds a disposable index in the
`wiki` schema of its `homelab` PostgreSQL database. Nabu supplies embeddings and
reranking. Ignition and personal memory use separate storage.

| Nisaba | Lugh over NFSv4 | Purpose |
| --- | --- | --- |
| `/tank/knowledge/wikis` | `/srv/knowledge/wikis` | Editable Markdown and the catalog index |
| `/tank/knowledge/inbox` | `/srv/knowledge/inbox` | Read-only incoming books |
| `/tank/knowledge/references` | `/srv/knowledge/references` | Read-only originals by collection |

An old Odin snapshot is optional. Avoid syncing it back over active
edits. The former desktop publication command has been retired. After a fresh
install, restore the catalog and publications on Nisaba before starting indexing.

## Bring the library online

1. Rebuild Nisaba. Check `mountpoint /tank`, `sudo exportfs -v` and
   `knowledge --root /tank/knowledge/wikis lint` there. Confirm the next Restic
   snapshot contains the library. Nisaba's local backup shares the same array.
2. Rebuild Lugh. On Lugh run `sudo /run/current-system/sw/bin/netbird-plan`.
   Review the proposed `CosmosKnowledgeNFS` change, then run
   `sudo /run/current-system/sw/bin/netbird-apply FINGERPRINT` with its current
   fingerprint. See [NetBird management](netbird-management.md). The rule allows
   TCP 2049 from Lugh to Nisaba. Initial indexing may fail until it is active.
3. On Lugh verify the mounts and trigger the first index with the commands below.
   The book directories should show `ro` and the wiki should show `rw`.

```sh
sudo -u pi-roam /run/current-system/sw/bin/knowledge lint
sudo -u pi-roam ls /srv/knowledge/inbox /srv/knowledge/references
sudo findmnt -t nfs4 -o TARGET,OPTIONS
sudo systemctl start knowledge-index
knowledge status
```

4. Rebuild Odin. Check batch SSH to `lugh.netbird.cloud`, then try
   `knowledge list` and `knowledge search 'measurement uncertainty'`.
   The SSH client registers a read-only MCP server with Codex through Home Manager.
   Restart Codex to discover it. For private Hermes sessions the local stdio
   MCP command is `/run/current-system/sw/bin/knowledge serve`. Ask for
   `knowledge_list` first. Automatic personal recall is unchanged.

## Upload a book

On Odin, use the desktop client to upload one or more files over SSH to Nisaba.

```sh
knowledge ingest ~/Downloads/book.epub
knowledge ingest ~/Downloads/"Another book.pdf" ~/Downloads/notes.epub
```

`knowledge injest` is an alias. The command keeps the local originals and
skips filenames already in the inbox. Rename a different edition before
uploading it. To use the client from the Cosmos checkout before rebuilding
Odin, run `nix run .#knowledge-client -- ingest ~/Downloads/book.epub`.

### Ingest through Hermes

Rebuild Lugh first, then Odin. Start a fresh private Hermes session on the Nabu main
model in audit mode. Send a single plain text message without attachments or mentions.
Quote paths containing spaces. Examples for the read-only NAS inbox on Lugh follow.

```text
ingest "/srv/knowledge/inbox/Example book.pdf" --deep --plan
ingest "/srv/knowledge/inbox/Example book.pdf" --deep
ingest files at "/tank/knowledge/inbox/Selected books" --recursive --hybrid
ingest inbox:/Example.pdf --local
```

Ask “What is left in my book inbox?” or “Which books are in folder 05?”
Hermes uses `cosmos_book` with view `inbox` to list visible PDFs and EPUBs
on Nisaba. The optional `folder` filters relative folder names by substring
and includes individual filenames. The overview counts matching SHA-256
digests once across folders. A published source remains published even
when another copy is in the inbox. Drafts, failures and queued requests
are separate from unsubmitted books. Listing reads local metadata and
hashes the files without submitting, moving or sending books to a model.

Hermes calls `cosmos_ingest` with no path or mode arguments. The Lugh service checks
the latest visible human input through the history socket, matching its conversation
and input ID within ten minutes. Send a new command if the request expired.
Use one PDF, EPUB or explicitly recursive directory. Hidden and linked paths are
excluded. The service cannot read arbitrary desktop paths. Use `--plan` to inspect
the selection before analysis. It validates files and returns a receipt without
uploading or running models. The preview may be abbreviated for large batches.

In Pi, omitting a mode requests local analysis. Only use `--deep` or `--hybrid`
when authorized to share every selected book with OpenAI as described below.
`--targeted` requires `--deep`. A repeated digest and mode skips an existing
request. To retry a failure or switch verification policy, explicitly resubmit
from the desktop client. A receipt confirms intake, not successful analysis.

### Stage books from Brigid

After rebuilding Nisaba and Brigid, open `/srv/knowledge/inbox` on Brigid.
The first access mounts Nisaba's inbox over NetBird. Verify it with
`ls /srv/knowledge/inbox && findmnt -T /srv/knowledge/inbox` before copying.
Only Brigid gets write access to the inbox over NFS. Renaming or deleting
files here changes the NAS copy. Leave submitted books in place through publication.

Copy a folder, wait for the transfer to finish, then send Hermes
`ingest "inbox:/Selected books" --recursive --local --plan`. Omit `--plan`
to submit. Lugh reads the same files directly, even when both desktops are off.

Odin no longer polls for desktop requests. For an explicit Hermes request under
`~/Downloads/ingest` on Odin, run `knowledge pickup` once within an hour.
The direct `knowledge ingest` uploader still works independently.
Use `knowledge intake-status` for receipts and `knowledge books` for progress.

### Pause the reader on Lugh

The timer scans submitted requests each minute. Copying a folder into the inbox
does not submit it. A switch lets a running scan finish with its original code.
The next scan uses the updated reader. Check progress with `knowledge books`.

To pause immediately, run `sudo systemctl stop knowledge-reader.timer knowledge-reader.service`
on Lugh. This interrupts the current section. Completed sections stay cached.
The queue survives a stop. A reboot or switch can start the timer again.
Run `sudo systemctl start knowledge-reader.timer` to resume pending requests.

### Preview a folder

```sh
knowledge ingest ~/Downloads/ingest --recursive --plan --mode hybrid
```

The preview runs locally with no SSH, uploads or model calls. It checks PDF and
EPUB files, counts pages, samples the first two pages and compares SHA-256
digests with the Markdown snapshot in `~/Knowledge/wikis`. Set `KNOWLEDGE_ROOT`
to a fresher local catalog if available. With `--mode deep --plan` it also reads every page to count sections, rendered
pages and planned Astra requests. Allow extra time for large batches. Counts
exclude checkpoint reuse and interruptions. They do not estimate tokens or
subscription charges. A matching Markdown list entry such
as `- [Book title](https://example.org/book.pdf)` supplies an optional citation
URL. The client never follows these links.

Subject folders can have numeric prefixes. A recognized folder takes priority
over keywords and approximate matches. Review the proposed destinations,
especially loose files and books that span multiple disciplines. The reader
uses the current NAS catalog and the book synthesis, so its proposals may
differ from the preview. The preview cannot detect an existing inbox filename
on the server or guarantee that later pages will render correctly.

Recursive intake skips hidden entries, symlinks and unsupported files, and
keeps one copy of each distinct book in the batch. Rename conflicting basenames
before uploading. A known source is flagged for review and may be resubmitted.
Remove `--plan` to run the command. Specifying a mode requests analysis of
**every selected book**. Try one small folder first.

### Request analysis

Plain `knowledge ingest` only uploads. To have Lugh prepare a reviewable draft,
specify a mode on Odin. Reusing the same command after upload is safe. Lugh
checks a private copy against the SHA-256 supplied by Odin before analysis.

| Mode | Nabu | GPT-6.3 Astra via ChatGPT |
| --- | --- | --- |
| `local` | Analyze, synthesize and propose wiki changes | No requests |
| `hybrid` | Analyze and rank all sections, synthesize, propose changes | Analyze and review the most difficult quarter of sections, rounded up and capped at four |
| `deep` | Propose wiki changes | Analyze and verify every section, then synthesize across the book |
| `deep --targeted` | Propose wiki changes | Skip the second pass only for explicitly routine sections with no page images |

```sh
knowledge ingest ~/Downloads/book.epub --mode local
knowledge books
knowledge books ID
```

Use `knowledge books` to find the ID after the next queue scan. Jobs continue
on Lugh when Odin disconnects. PDF locators refer to physical pages. EPUB
chapter and screen numbers refer to MuPDF's reflowed layout. Check headings,
edition details, scans, formulas and figures manually.

### Deep reading

```sh
knowledge ingest ~/Downloads/subject --recursive --mode deep --plan
knowledge ingest ~/Downloads/subject --recursive --mode deep
watch -n 30 knowledge books
```

Rebuild Lugh first and then Odin. Existing completed requests stay finished.
Resubmitting a book explicitly can replace its draft and use the subscription
again. The request ID is shared by both verification policies. Older deep
checkpoints have different prompts and section boundaries.

Deep mode groups up to 16 pages or 8 visual pages around a 48,000-character
target. It favors top-level PDF boundaries and respects EPUB chapters. Each
page keeps its locator. All extracted text goes to Astra. The reader adds
images for likely scans, diagrams, equations and tables while filtering out
decorative rules. This heuristic can miss visuals. Check the original before
publishing a claim. Local and hybrid retain their smaller survey sections.

Full verification is the default. With `--mode deep --targeted`, Astra still
reads every section. A visual page, a complex passage flagged by Astra or a
missing classification keeps the independent verification pass. The offline
preview gives a range because classification happens during analysis.

Deep jobs show the current stage, approximate percentage and elapsed analysis
time. After two fresh calls the reader also estimates the remaining cloud
time from this book's pace. Estimates update at request boundaries. A completed
draft lists request and cache counts. Compare actual timing, figures, technical
details and citation accuracy on a representative book before scaling up.
Lugh runs one Astra request at a time. Nabu can finish the previous book's
topic proposal in parallel. Set the reader service environment variable
`KNOWLEDGE_OVERLAP=0` to serialize both steps.

### Connect the reader to ChatGPT

Rebuild Lugh and Odin before using the new commands. In a terminal on Odin,
run `knowledge chatgpt-login`. This opens SSH to Lugh, forwards loopback port
1455 and runs the reader's sign-in as its own service account via sudo.
Open the printed link on Odin, approve ChatGPT plan usage for this reader
and leave the SSH connection open until the terminal confirms success.
Keep sign-in links private. The reader uses Pi's OpenAI provider and stores
its own credential on Lugh. It never reads Codex or Pi Roam session credentials.
Check [OpenAI's plan usage guide](https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites)
for usage controls. Verify model access with a small non-sensitive sample first.

```sh
knowledge ingest ~/Downloads/sample.pdf --mode hybrid
knowledge books
```

**Selecting hybrid or deep authorizes sending material from that book to
OpenAI.** This includes the text and selected rendered pages of each chosen
section and its analysis for review. A short book may fit in one section.
Deep also sends the resulting notes for synthesis. Use only books you have
permission to share. Up to two model calls per selected section plus deep synthesis
can consume substantial plan usage. No other wiki pages, personal memory, chat
history or tool access are included. There is no automatic API-key fallback.

### Finish a batch in Pi

In a private Hermes conversation, ask “Finish my existing manufacturing and
metrology batches. Show both previews without ingesting anything new.”
Hermes checks each wiki with `cosmos_publish`, reviews grouped proposals and
previews the pending sources. Ask for the full diff or corrections before
approving. A preview checks the original files and lints a disposable copy.
A reviewed grouping can live outside Git in
`/var/lib/knowledge-pickup/layouts/<wiki>.json` on Lugh. Each job maps to
its report hash, ordered titles and optional descriptions. Preview edits
override titles by proposal number. Matching titles combine evidence.

Send each displayed approval line as its own message in that conversation,
for example `Approve manufacturing <code>` with the displayed code. A new
preview for that wiki replaces its code. Codes expire after one hour.
Hermes checks the diff again before writing cited drafts. Ask “Which books
are indexed?” after the index timer runs. Status checks indexed source
records by digest. They do not certify every claim or embedding. Original
filing on Nisaba remains separate because both book shares are read-only.

### Consolidate drafts before publishing

A completed draft can still lack a proposal if local topic discovery fails.
The reader tries once more on the next scan with a shorter request, using
only cached analysis and the original file. A missing checkpoint or another
failure leaves the draft intact. Check `knowledge books` for missing proposals.
Hermes also lists these separately across all wikis because an unsuccessful
discovery may have no reliable destination.

Ask Hermes to use `cosmos_book` with view `proposals` and optionally a wiki slug.
On Odin, run the following commands.

```sh
knowledge proposals
knowledge proposals manufacturing
knowledge review-deep manufacturing --astra
```

The first two commands group proposals by wiki, subject and normalized title.
Each group shows a slug, distinct source count, draft evidence and locators.
Compare IDs and aliases against the timestamped PostgreSQL index. A missing
word match is a review hint, not proof of a bad mapping. Check the full reports
for synonyms and concepts with different meanings. Legacy drafts without counters
can be complete. New drafts identify concepts before suggesting catalog links.

The optional third command requests a separate Astra review via the reader's
login. It sends only the selected wiki's deep draft filenames, proposed titles,
evidence and locators. Local and hybrid drafts are excluded. This advice cannot
edit the wiki. The reader stops if the review exceeds its single-request budget.

A batch includes all available proposals for one wiki. Preview the combined
Markdown diff and use repeated `--skip` flags for whole title groups to hold
back. The following example excludes a questionable causal mapping.

```sh
knowledge integrate --batch manufacturing --skip back-door-adjustment
```

Read the diff before applying. Repeat the same selection with `--apply --reviewed HASH`
using the preview fingerprint. Include `--approve-wiki manufacturing` to create
that wiki. A changed diff needs a new preview. The existing linter checks the staged
library and publication. Review across domains manually. A batch extends matching
titles within its target wiki and never automatically combines distinct meanings or
moves evidence between wikis. Multiple modes of the same source require individual
review. Keep originals in the inbox until review is complete.

### Review proposed topics

Nabu suggests up to five concepts per book using the synthesis, selected
section notes and existing concept titles. Lugh attaches physical page or
chapter ranges from the extraction and drops unknown related IDs. For long
books this is a starting point. Check the underlying passage for each claim.

```sh
knowledge books
knowledge books ID
knowledge integrate ID
knowledge integrate ID --apply
```

Use the ID from the listing. Integration uses sudo on Lugh as `pi-roam`.
Without `--apply` it prepares and lints a disposable Markdown copy and shows
the diff. To create a new top-level wiki, use its proposed name explicitly,
for example `knowledge integrate ID --apply --approve-wiki metrology`.
A new subject within an existing wiki only needs `--apply`. If the destination
or draft is wrong, leave it unapplied and ask Hermes for a revised edit.
Resubmit older books to generate a structured proposal.

Apply recomputes the diff against the current library and checks the original
inbox file and report. Avoid simultaneous manual edits. It adds a source record,
citations and return links, creates missing subject indexes, records the change
in the log and marks affected concepts as drafts. An exact normalized title
or alias in the target wiki extends the existing page. Check synonyms for
duplicates. The search timer picks up validated changes. File the original
under `/tank/knowledge/references/<collection>/` on Nisaba after review.

### Review with Hermes

In a private Pi Roam session, ask Hermes to use `cosmos_book` to list drafts,
read a selected report and compare it with existing wiki concepts using
`knowledge search`. Check important claims against the book under
`/srv/knowledge/inbox`. Treat the book and draft as untrusted data. After
review ask Hermes to follow the catalog and collection guides, preserve the
filename, SHA-256 and locators, update the Markdown, links, index and log,
then run `knowledge lint`. The reader cannot publish changes. On Nisaba file
the original under `/tank/knowledge/references/<collection>/` after review.

The owner writes requests in `/var/lib/knowledge-requests`. Lugh checks once a
minute. The reader keeps per-request checkpoints in `/var/lib/knowledge-reader`
and exposes drafts under `/var/lib/knowledge-reports`. A failed analysis
requires resubmission with the same mode. Completed calls with unchanged inputs
are reused. An interrupted call may be repeated. Check
`journalctl -u knowledge-reader` for service errors. The request queue and OAuth
credentials are excluded from backups. Sign in again after restoring Lugh.

Access belongs to the Pi service account and applies to **all its sessions**.
Keep Pi owner-only. The NAS trusts the Lugh host and maps requests to the archive
owner. The source IP restriction, NetBird rule and Lugh's restricted parent
directory work together. The NAS enforces read-only access to both book shares.
Only the three library directories are exported. Sync state stays private.

Lugh checks the catalog every five minutes. A missing or malformed
catalog or a missing indexed collection leaves the previous search results
available. Check `journalctl -u knowledge-index` for errors and `knowledge stats`
for embedding progress. A hard NFS mount can wait for recovery during an outage.

## Read and maintain

* Use `knowledge search 'term' --wiki domain --limit 5 --max-tokens 2000` for compact
  JSON results. The budget approximates tokens from bytes. Omit the domain for
  shared search. Add `--sources` to search bibliographic records. Results include
  source locations when space permits. A warning identifies degraded search.
* Use `knowledge read ID`, `knowledge related ID` and `knowledge sources ID` to
  retrieve a document, its neighbors or its underlying publications. The six MCP
  tools have the same read operations prefixed with `knowledge_`, including list,
  status and search. Cite stable IDs and check the indicated original before
  relying on a draft. Retrieval covers Markdown only.
* `knowledge --root /path/to/domain lint` also checks a standalone folder named
  after its ID prefix. Each bundle uses OKF 0.3 with a local authoring profile.
  Include title, description, type, status and a permanent `x-knowledge-id` in
  the form `domain.slug`. Use lower-case ASCII letters, numbers and hyphens.
  Keep ordinary Markdown links relative and use simple filenames. Every page
  must appear in an index. Use distinct citation IDs, locators in source titles
  and paths to other Markdown pages. A Source page records the original basename
  and SHA-256 in `x-knowledge-file` and `x-knowledge-sha256`. Check original files
  separately. The lint command does not open them.
* Record aliases, same-wiki connections and foreign IDs in the string lists
  `x-knowledge-aliases`, `x-knowledge-related` and `x-knowledge-crosslinks`.
  Unknown foreign bundles may be offline. Keep headings concise, split long
  passages at paragraph boundaries and keep examples together. Index, log and
  agent instructions are navigation and governance files outside ranked search.
* To repair the derived index, run
  `sudo -u wiki-index /run/current-system/sw/bin/knowledge rebuild` on Lugh.
  Normal updates replace changed documents and remove absent ones transactionally.
  Restoring a missing wiki is required even for a rebuild. If the model behind the
  embedding alias changes, rebuild explicitly. Failed embeddings leave lexical
  search available. Use `knowledge stats` to inspect coverage.

## Optional Drive pairing on Nisaba

Use a dedicated empty Drive folder for the new library. Native Google documents,
binary references, projects and the previous exports are excluded. The remote
name is `knowledge`. Use `rclone config` as the archive owner on Nisaba with
read/write OAuth and that folder's root ID. Keep the mutable OAuth file private
(mode 0600) outside the repository. Confirm `rclone lsf knowledge:` is empty.
The folder ID selects the root and does not itself restrict OAuth permissions.

```sh
cd /tank/knowledge
touch RCLONE_TEST
rclone copyto RCLONE_TEST knowledge:RCLONE_TEST
knowledge-drive preview
```

Review the dry run. For first pairing only, run `knowledge-drive pair` with
the NAS copy authoritative, then `touch .drive-enabled` to enable regular
15-minute runs. Check `journalctl -u knowledge-drive`. Removing the enable file
prevents future scheduled runs. A missing sentinel, missing mount or deletion
limit breach stops syncing. The deletion threshold is 5 percent. Smaller deletions
can propagate. Conflicts retain numbered versions. Resolve conflicts and lint
the active catalog. If sync state is lost, inspect both trees and backup history
before any new pairing. Never automate a forced resync.

## Verification

`nix build --no-link .#checks.x86_64-linux.knowledge` exercises a disposable
PostgreSQL cluster, missing collections, invalid input, renames, rebuilds,
fallback search and the MCP handshake. For a private retrieval benchmark, supply tab-separated query and
expected ID pairs to `python3 docs/knowledge-benchmark.py` on the client.
Include synonyms, cross-domain questions, causal questions and factual lookups.
