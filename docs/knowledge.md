# Portable knowledge

The author edits Markdown on Odin. Lugh keeps a validated copy for indexing in the
`wiki` schema of its existing `homelab` PostgreSQL database. Nabu supplies embeddings
and reranking. The separate application databases and personal memory tables play
no part in wiki ingestion or search. Keep the actual content outside Cosmos.

## Start on Odin

After merging locally, rebuild Lugh and Odin. Check that batch SSH to
`lugh.netbird.cloud` works from Odin. From the author's account on Odin run

```sh
knowledge lint
knowledge publish
knowledge status
knowledge list
knowledge search 'measurement uncertainty'
```

Only publish from the parent catalog at `~/Knowledge/wikis`. Its root index links
the individual bundles. Publishing sends all visible Markdown in that directory
over SSH, with a 32 MiB snapshot limit. Keep archives, binaries, projects and
secrets outside it. Validate again and republish after editing. Publishing reports
acceptance of the files. Indexing is asynchronous. The first status request can
fail until the schema has been populated. Compare document counts and wait for
embedded sections to catch up. Check `journalctl -u knowledge-index` on Lugh if
needed. A timer retries every 15 minutes. The host monitor reports failed units.

The SSH client on Odin also registers the read-only MCP server with Codex through
Home Manager. Restart Codex to discover it. In an owner-only Hermes session on Lugh
add a local stdio MCP server named `knowledge` with the program
`/run/current-system/sw/bin/knowledge` and the single argument `serve`. Ask for
`knowledge_list` first. Do not register it in shared sessions. Results become part
of the conversation. Automatic personal recall is unchanged.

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
  A missing collection is rejected during publication. If the model behind the
  embedding alias changes, rebuild explicitly. Failed embeddings leave lexical
  search available. Use `knowledge stats` to inspect coverage.

## Optional NAS handoff

Rebuilding Nisaba creates the private archive on the mounted array and includes
it in nightly Restic backups. Odin remains authoritative until an explicit handoff.
For the initial transfer, freeze edits, verify the remote destination is empty,
then run on Odin

```sh
rsync -a --ignore-existing ~/Knowledge/wikis ~/Knowledge/references nisaba.netbird.cloud:/tank/knowledge/
```

Verify with a checksum dry run, run `knowledge --root /tank/knowledge/wikis lint`
on Nisaba and verify a Restic snapshot before changing writers. To hand off,
publish with `knowledge --root /tank/knowledge/wikis publish` on Nisaba once
owner SSH access to Lugh is configured. Keep the Odin copy as a snapshot and
avoid concurrent publishers. The database never writes back to Markdown.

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
can propagate. Conflicts retain numbered versions. Resolve conflicts, lint, and
publish deliberately. If sync state is lost, inspect both trees and backup history
before any new pairing. Never automate a forced resync.

## Verification

`nix build --no-link .#checks.x86_64-linux.knowledge` exercises a disposable
PostgreSQL cluster, invalid input, renames, rebuilds, fallback search and the MCP
handshake. For a private retrieval benchmark, supply tab-separated query and
expected ID pairs to `python3 docs/knowledge-benchmark.py` on the client.
Include synonyms, cross-domain questions, causal questions and factual lookups.
