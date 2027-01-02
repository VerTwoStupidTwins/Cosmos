# Cosmos

NixOS configuration for a small homelab: one flake, built with flake-parts and import-tree, so every `.nix` file under
`modules/` is a module. Hosts are named after gods; each host's config lives in `modules/hosts/<host>/`.

## Hosts

| | Host | Role | Hardware |
| :-: | --- | --- | --- |
| <a href="modules/hosts/lugh/README.md"><img src="assets/hosts/lugh/lugh.png" alt="Lugh" width="160"></a> | [**lugh**](modules/hosts/lugh/README.md) | Infrastructure server: monitoring, builds and binary cache, web apps, game streaming | Ryzen 9 5900X, 128 GB, Arc B580 |
| <a href="modules/hosts/nabu/README.md"><img src="assets/hosts/nabu/nabu.png" alt="Nabu" width="160"></a> | [**nabu**](modules/hosts/nabu/README.md) | Radiance on AMD, 404 Engine on NVIDIA and auxiliary inference on CPU | Xeon W-2145, 128 GB ECC, 2× Tesla P100, RX 7900 XT |
| | [**odin**](modules/hosts/odin/README.md) | Main laptop | ASUS Zenbook 14 (i5-1240P, 8 GB) |
| <a href="modules/hosts/tenjin/README.md"><img src="assets/hosts/tenjin/tenjin.png" alt="Tenjin" width="160"></a> | [**tenjin**](modules/hosts/tenjin/README.md) | Convertible laptop for notes and drawing | ThinkPad C13 Yoga Chromebook |
| <a href="modules/hosts/brigid/README.md"><img src="assets/hosts/brigid/brigid.png" alt="Brigid" width="160"></a> | [**brigid**](modules/hosts/brigid/README.md) | Home desktop: running the homelab, writing, streamed games | GMKtec NucBox G10 (Ryzen 5 3500U, 12 GB) |
| <a href="modules/hosts/nisaba/README.md"><img src="assets/hosts/nisaba/nisaba.png" alt="Nisaba" width="160"></a> | [**nisaba**](modules/hosts/nisaba/README.md) | NAS: bcachefs array, backup target, media *(planned)* | Ryzen 3 PRO 4350G, 64 GB, 2 TB NVMe, 3× 14 TB HDD, 2× 512 GB SSD |
| <a href="modules/hosts/kuebiko/README.md"><img src="assets/hosts/kuebiko/kuebiko.png" alt="Kuebiko" width="160"></a> | [**kuebiko**](modules/hosts/kuebiko/README.md) | Camera recorder: Frigate *(planned)* | |
| | [**macuil**](modules/hosts/macuil/README.md) | Handheld: Steam gaming mode, games streamed from lugh *(not installed yet)* | ASUS ROG Ally X (Z1 Extreme, 24 GB) |

The built hosts are on a NetBird mesh, back up daily with restic, and report to lugh's Prometheus and Loki.

## Layout

| Path | What's there |
| --- | --- |
| `modules/hosts/` | One folder per host: `system.nix`, `disko.nix`, the `facter.json` hardware report |
| `modules/base/` | What every host gets: Nix settings, SSH, NetBird, sops, users |
| `modules/desktop/` | niri, the Quickshell bar, theme, apps |
| `modules/server/`, `modules/laptop/`, `modules/gpu/` | Role and hardware modules |
| `modules/features/` | Standalone services and feature groups in infrastructure, networking, observability, media and Pi |
| `modules/llama/`, `modules/llm/` | llama.cpp builds per backend and llama-swap |
| `modules/inventory.nix` | Typed host metadata declared in each host’s system.nix |
| `modules/checks/` | Cross-host consistency checks |
| `modules/topology.nix` | The homelab map (nix-topology) |
| `secrets/` | sops-encrypted secrets, one file per host |
| `assets/hosts/<host>/` | Each host's picture for these READMEs and its icon for the homepage |

## Editing

Run `emacs-term FILE` in a shell or over SSH. On a desktop, use the Emacs
launcher, `Mod+Ctrl+E` in Niri, or `emacs-gui FILE`. The first client starts Emacs on demand.
Clients under the same account on one host share buffers. Use `C-x #`
to finish a Git commit or other editor request, or `C-x 5 0` to close a
frame. Restart the daemon after a configuration change with `M-x kill-emacs`
once you have saved your buffers, then open a new client.

Opening Emacs without a file shows the dashboard. Press `SPC d` in normal mode
to return to it. Use `TAB` and `RET` or the displayed shortcuts. Keys `1` through
`5` reopen recent local files. Press `r` to refresh and `q` to close.
On the dashboard, `e` toggles the file tree, `w` selects a window, `v` splits
right and `s` splits below. The usual `SPC` shortcuts still work.

Evil normal mode uses Space followed by `f` for files, `b` for buffers,
`p` for project files, `/` for ripgrep, `g` for Magit, `a` for Org Agenda
and `c` for Org Capture. Markdown and Org files keep their own formats.
The desktop uses the wallpaper palette, with Modus Vivendi as a fallback.

On Odin, use `SPC k` to browse the live knowledge library on Lugh over SSH
or `SPC K` to search all wikis. This read-only view needs NetBird access.
Use `TAB` and `Shift-TAB` to move between links and `RET` to open a collection,
page, related entry or source. Press `s` to search the current wiki, `/` to
search all, `b` to go back, `h` for collections, `g` to refresh or `q` to close.

### Editing and navigation

Pause after `SPC`, `SPC w` or `SPC t` to see the available keys. The file
tabs are shared by clients of one daemon. An asterisk marks unsaved edits.
The dashboard hides both tabs and the mode line. In a file, the mode line
shows Evil state, buffer name, position and available Git and diagnostic
information. Graphical Treemacs uses the desktop Nerd Fonts. Terminal
clients use the standard text tree.

| Keys in normal mode | Action |
| --- | --- |
| `SPC P` | Add the current project to Treemacs and focus it |
| `SPC e`, `SPC E` | Toggle the tree, reveal a file in the workspace |
| `SPC j`, `SPC J` | Jump to visible text or a line using Avy |
| `SPC w w` | Pick a window in this frame with Ace Window |
| `SPC w v`, `SPC w s` | Split and focus the new window on the right or below |
| `SPC w h/j/k/l` | Focus the window left, down, up or right |
| `SPC w =`, `SPC w d`, `SPC w o` | Balance windows, close this window or keep only this window |
| `SPC w u`, `SPC w r` | Undo or redo a window layout change |
| `SPC t p`, `SPC t n`, `SPC t t` | Previous file tab, next file tab or toggle the strip |
| `SPC t i`, `SPC t r` | Toggle indentation guides or colored delimiters |
| `SPC t l`, `SPC t h` | Toggle line numbers or current-line highlighting |
| `SPC t a`, `SPC t f` | Toggle navigation pulses or reload the desktop palette |
| `u`, `C-r`, `SPC u` | Undo, redo or explore the current buffer's undo tree |

In Treemacs use `j/k` to move, `l` or `RET` to enter and `h` to collapse.
In Vundo use `h/l` to move back or forward, `j/k` to change branches,
`RET` to accept or `q` to cancel. Undo history stays in memory.
Code guides start automatically in local programming buffers under 1 MiB.

### Personal notes and agenda

Use `SPC c` in normal mode or `c` on the dashboard. Choose `t` for a task,
`n` for a note or `j` for a journal entry under today's date. Type the heading
and any additional lines, then press `C-c C-c` to save or `C-c C-k` to cancel.
Selected text is included in the capture.

The files stay in `~/org/` on the current host. They are separate from the
shared knowledge library. Use `SPC n t`, `SPC n n` or `SPC n j` to open
`tasks.org`, `notes.org` or `journal.org`. Use `SPC n s` to search the folder.

On a task heading, use `SPC n x` to choose TODO, NEXT, WAIT, DONE or CANCELLED.
Use `SPC n S` to schedule work and `SPC n d` to set a deadline.
`SPC A` or dashboard `a` opens today's schedule, next actions, inbox and waiting
list. Scheduled tasks stay on the calendar. `SPC a` opens the agenda menu.
Choose `a` for the next seven days, `t` for all open tasks or `h` for today.

Use `SPC n q` to query tasks, `SPC n p` for a Pomodoro timer and `SPC n b`
for a graphical time-block view. `SPC n J` starts a separate daily journal in
`~/org/daily/`. In an Org note, `SPC n i` pastes an image, `SPC n l` fetches
the title of a clipboard URL, `SPC n T` expands a transclusion and `SPC n a`
starts Org Noter.

### Linked notes

Use `SPC r c` to capture a personal note. Choose `o` for Org or `m` for
Markdown and finish with `C-c C-c`. Org-roam and Md-roam share a local index
of `~/org/roam/`. Keep the generated ID and title in the Markdown front matter.
Use `SPC r f` to find a note, `SPC r i` to insert a link, `SPC r b` for backlinks
and `SPC r s` to search note contents. `SPC r r` syncs the index and `SPC r g`
toggles the local browser graph.

#### D&D campaign

Open `SPC r w` from the dashboard or normal state. Press `w` to work on a
setting alone, or `n` to name a campaign and pick an existing or new setting.
The menu shows the active selection, saved locally across Emacs restarts.

New campaigns open an editable campaign overview. Setting-only mode opens
the world overview. From `SPC r w`, press `o` for the campaign or `v` for
its setting without switching modes. These commands also create missing
overviews for older notebooks. Save with `SPC s` or `C-x C-s`.

Start with the world overview, starting location and inciting incident.
Use `TAB` on a heading to fold sections you want to leave for later. Each
`overview.org` is a regular Roam note with an ID. Campaigns link to their
original setting and record the setup details at creation. Editing details
later updates the dashboard metadata and leaves your notes untouched.

- `s` switches campaigns. `e` edits the setting, game system, start date and
  optional Foundry world ID. The ID is a reference only. Changing settings
  changes which lore you see and leaves the old setting intact.
- `d` lists the active notes. Use `TAB` and `RET` to visit one, `g` to refresh
  after a switch, and `q` to close.
- `c` captures a new title. Choose a template and finish with `C-c C-c`.
  Use `f` to find notes, `i` to insert a link and `l` for the library alone.
- `a` archives the active campaign and keeps its setting open. `r` restores
  an archived campaign. Neither action moves or deletes notes.

Templates route notes under `~/org/roam/dnd/` by who needs the information.

| Folder | Templates |
| --- | --- |
| `settings/<setting>/` | World lore (w), civilization (c), religion (r), faction (f), location (l), artifact (a) |
| `campaigns/<campaign>/` | Character (n), story arc (p), DM secret (s), idea (u), session history (h) |
| `library/` | Inspiration (i) |

For example, put a town in the setting and a party's deal with its mayor in
a campaign story arc. Leave the play log in Foundry. Change `draft` to
`canon` in the file tags when you settle a fact. Inspiration starts as
`reference`.

Campaign filtering is for navigation only. Standard Roam search, backlinks
(`b`) and the graph still include personal, archived and secret notes. Older
files under `~/org/roam/campaign/` stay in place and remain available via
`SPC r f`. Review notes before sharing.

On hosts with the knowledge client, follow an Org link such as
`[[knowledge:wiki.page][Reference]]` with `C-c C-o` using the actual page ID.
The shared Markdown library stays on Nisaba. Captures stay local to the host.

### Research in Emacs

Select a passage in Evil visual mode and press `SPC R r`. Enter search terms
and a note title. Only the search terms go to the knowledge client. The draft
contains the selected text and links to up to four matching wiki pages.
Review the excerpts and write your question. Press Escape and `SPC R a` to
send the draft body to Nabu. Choose `main/main` for Qwen or `radiance/nano`
for Mistral. Wait for the response and check its citations. Use `C-c C-c` to
save the Roam note or `C-c C-k` to cancel. This requires the knowledge client
and access to the mesh. There is no automatic cloud fallback.

| Keys | Action |
| --- | --- |
| `SPC R g`, `SPC R s` | Open gptel chat, send from the current buffer |
| `SPC R w` | Toggle Olivetti writing margins |
| `SPC R m`, `SPC R o` | Highlight selected text, open its marginal note |
| `SPC R e`, `SPC R E` | Enable or disable desktop agenda alerts for this Emacs session |
| `SPC R b`, `SPC R i`, `SPC R n` | Browse references, insert a citation, open or create a linked note |
| `SPC r d`, `SPC r D` | Capture in or open today's Roam note under `~/org/roam/daily/` |

Export a BibTeX bibliography to `~/org/references.bib` for Citar. Reference
notes live in `~/org/roam/references/` and highlights in `~/org/marginalia.org`.
The existing journal and shared library remain separate.

On a desktop, save the following as a browser bookmark URL. Click it to
review the current page URL, title and selection before saving to `notes.org`.

```javascript
javascript:location.href='org-protocol://capture?'+new URLSearchParams({url:location.href,title:document.title,body:String(window.getSelection())});void(0)
```

## Remote development

From any directory in a trusted Cosmos worktree, use the dev shell (`nix develop` or direnv). The
deployment desktops also install these commands on rebuild. They use your usual SSH login to lugh.
The dev shell installs Git hooks locally. Host evaluation and builds run on lugh.

| Command | Work on lugh |
| --- | --- |
| `cosmos-check` | Build every x86_64-linux flake check, continuing after individual failures |
| `cosmos-check odin` | Evaluate one host and print its system derivation without building it |
| `cosmos-build lugh` | Build a host and print its output path, without switching or copying it back |
| `cosmos-test memory` | Build one agent package, including Cargo tests on a cache miss |
| `cosmos-diff main` | Compare the local Git ref with the worktree across all host derivations |

Nix snapshots tracked files including unstaged edits. Use `git add` for new files first. Untracked
files and Git history stay local. Only run trusted changes. The snapshot includes tracked secrets in
their encrypted form. Keep plaintext secrets out of tracked files and builds.

Each run uses a private temporary directory on lugh. The directory is removed on normal exit or failure.
Nix store paths remain subject to garbage collection. Logs are stored under
`${XDG_STATE_HOME:-~/.local/state}/cosmos` on the caller. Treat logs as private.

Both sides of a diff use path flakes without Git revision metadata. Hosts embedding a source snapshot
can change even if services are identical. A successful diff exits zero even when it reports changes.
Use the existing `rebuild-<host>` workflow for deployment from a clean main checkout.

## Generated reports

Build the Markdown reports from the current checkout. They describe the configured systems, including machines
awaiting installation. The web directory lists the proxy host for each site, which can differ from the application host.

```sh
nix build .#host-inventory --out-link result-hosts
nix build .#service-directory --out-link result-services
cat result-hosts result-services
```

When adding a host, declare `cosmos.inventory.<name>` alongside `hosts.<name>`. Set `monitoring` to `always` for
continuous monitoring, `intermittent` to skip downtime alerts and ping probes, or `off` to skip collection.
Keep the `nixos.observed` import, exporter settings, station access and explicit NetBird grants in sync.
CI checks these relationships and builds both reports.

## Service registry

Run `nix build .#service-registry --out-link result-registry` for a JSON snapshot of the current worktree.
Read `hosts.lugh.sites` for web routes, `hosts.lugh.units` for monitored systemd services and dependencies,
and `hosts.lugh.listeners` for expected TCP listeners. This describes declarations. Use the host monitor to
check live status. The version 1 export omits unit commands, environments, widgets and raw upstream URLs.

Declare a web route once in the feature that owns it. For a local application the site can opt into
monitoring its unit and checking its existing proxy port.

```nix
web.sites.inventory = {
  inherit port;
  monitoredUnits = [ "homebox" ];
  listener = "homebox";
  healthPath = "/api/v1/status";
};
```

The unit names and listener label can differ from the site name. Keep remote backend checks on the
backend host. Keep standalone ports and non-web units under `monitor`. Homepage and Prometheus use the
same generated health URL. CI validates site URLs, backend hosts, local units and listener mappings.

The flake reads `cosmos.serviceRegistry.<host>` for documentation, network, dependency and backup checks.
The JSON field `backupScheduled` describes the host job. Consult backup coverage for individual state paths.
Backup selection, firewall rules and NetBird grants remain explicit.

## Knowledge library

[Edit portable Markdown wikis on Nisaba and search them from Odin](docs/knowledge.md). Lugh indexes them in PostgreSQL using models on Nabu.

## Secrets coverage

Run `nix build .#secrets-coverage --out-link result-secrets` and read `result-secrets` for host counts
and potentially unused keys. Check consumers outside the flake before removing any key. The report
contains key names, so keep it out of public logs and Git.

Run `cosmos-check` for all checks on lugh or `nix build -L --no-link .#checks.x86_64-linux.secrets-coverage`
for this check alone. CI checks the following against the evaluated NixOS configurations.

- Secret aliases resolve to keys in the host file or `common.yaml`.
- Each flat YAML file has encrypted values, an encrypted MAC and age envelopes. Recipient sets match
  the first matching rule in `.sops.yaml` and the named anchors for the admin and intended hosts.
- Secrets and rendered templates use known owners and groups with modes `0400` or `0440`.
- Enabled systemd services using `EnvironmentFile` or `LoadCredential` under `/run/secrets/` or
  `/run/secrets-for-users/` refer to declared paths.

The check reads encrypted files and declaration metadata without an admin key. It cannot verify the
MAC, prove that recipients can decrypt, or infer access through arbitrary scripts or runtime paths.

## Backup coverage

Run `nix build .#backup-coverage --out-link result-coverage` and read `result-coverage` for a Markdown report
of the paths selected by each scheduled Restic job to nisaba. Run `nix build -L .#checks.x86_64-linux.backup-coverage`
to enforce the same checks as CI. Neither operation reads live service data or contacts a backup repository.

The report discovers enabled systemd units with StateDirectory and writable absolute OCI bind mounts outside
/dev, /run, /proc and /sys. It also checks recovery paths for PostgreSQL dumps, Minecraft archives, Forgejo,
Pi Roam, notes and RomM. Add other essential paths to `required` in [the check](modules/checks/backup.nix) when a
service keeps data elsewhere. A missing required path always fails CI.

[The baseline](modules/checks/backup/review.json) records existing gaps, including deliberately excluded data.
CI rejects new gaps, missing schedules and stale entries. When a path is uncovered, review its recovery needs
before adding it to the host's backup paths or recording an exception for that exact service, path and host.
Remove the corresponding baseline entry when coverage improves.

Selection only checks the declared directory or file against configured roots and absolute exclusions with
simple component wildcards. Descendant exclusions, cache tags, missing files, symlinks, named volumes and data
written outside declared paths need separate review. Verify actual snapshots and restores independently.

## Service startup dependencies

Build the Markdown report with `nix build .#service-dependencies --out-link result-dependencies` and read
`result-dependencies`. Run `nix build -L .#checks.x86_64-linux.service-dependencies` for the regression tests
and the same validation CI runs. The report remains available when a dependency check fails.

For each host, the check inspects service ordering cycles and direct service dependencies in NixOS
`systemd.services`. Cosmos expects Requires and BindsTo service dependencies to have explicit ordering
through After or the prerequisite's Before. A disabled wanted service also fails the check. A package-only
unit, alias or template instance may need explicit handling if it has no matching NixOS service declaration.

[Startup expectations](modules/checks/dependencies/contracts.py) preserve storage and database relationships
even when an edit removes both the requirement and its ordering. Keep these expectations in sync when
moving a service. The report distinguishes clients that only wait for schema setup or request it through Wants.
Those clients can start after setup fails.

Absolute OCI bind sources, including read-only data, are matched to the deepest declared filesystem.
The check skips store paths, runtime and device trees and named volumes. It expects RequiresMountsFor on
optional (nofail) mounts and treats ordinary filesystems as boot mounts. Declare critical mount points in the
expectations too, so removing a filesystem cannot silently fall back to the root disk.

This static check cannot verify live mounts, directory contents, database readiness or units generated
outside the inspected NixOS settings.

## Network coverage

Run `nix build .#network-coverage --out-link result-network` and read `result-network` for the Markdown report.
Run `nix build -L .#checks.x86_64-linux.network-coverage` for the same check and regression tests as CI.
The report remains available when the validation finds errors.

The check follows remote web upstreams, static mesh scrapes, ping and DNS probes, and telemetry from monitored
hosts to lugh. It compares destination ports with declared NetBird grants and the destination's global and
`nb-wt0` firewall rules. Same-host traffic skips the mesh checks. The expected proxy and exporter sets also
catch removed routes. Missing grants, blocked routes and duplicate TCP claims in `monitor.ports` or the
NAS media port map fail CI. Review broad grants and unused ports separately, since other clients can need them.

[The audit](modules/checks/network/audit.py) expects the current infrastructure, NAS and recorder roles,
the always-on hosts in CosmosServers and monitored hosts in CosmosWatched. Changing these expectations
never edits NetBird. Keep explicit grants in [the policy declarations](modules/netbird-policies.nix).
External groups with unknown membership cannot prove a route.

This is a static check. It does not inspect actual listeners, custom packet filtering, dynamic discovery,
HTTP probes, external group membership or the live dashboard. Use the existing NetBird drift view for the
live comparison. The report covers the modeled routes only.

## NetBird management

Run `nix run .#netbird-plan` with the auditor credential to preview the current checkout against NetBird.
See [NetBird management](docs/netbird-management.md) for MCP tools, protected resources and the optional
owner-approved writer on lugh.
