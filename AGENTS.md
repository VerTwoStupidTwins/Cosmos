# Working in this repository

How to change this repository: for Hermes, Claude Code, or any other coding agent. What the homelab is and which host
does what is in README.md and each host's `modules/hosts/<host>/README.md`.

This repository is public: it mirrors to GitHub. Nothing personal goes in a Nix file, a comment or a commit message:
no home location, real names, email addresses, account IDs or anything else that identifies the owner or their
household. Such values go in sops (see Secrets) and are substituted at runtime. Before every commit, read the diff and
the message with that in mind.

## How the flake is built

- flake-parts with import-tree: every `.nix` file under `modules/` is a flake-parts module, loaded automatically.
  There is no list of files to add a new one to.
- A feature is declared as `flake.modules.nixos.<name>` (or `homeManager.<name>`) in its own file, usually
  `modules/features/<name>.nix`. A host turns it on by importing `nixos.<name>` in `hosts.<host>.imports`
  (`modules/hosts/<host>/system.nix`). `modules/hosts.nix` turns `hosts.*` into `nixosConfigurations`.
- Shared ground: `modules/base/` (every host), `modules/desktop/`, `modules/server/`, `modules/laptop/`,
  `modules/gpu/`. llama.cpp builds per backend are in `modules/llama/`, llama-swap in `modules/llm/`.
- Code that isn't Nix lives beside the module that builds it: Rust tools in `modules/features/agent-tools/<tool>/`
  (built with `rustPlatform.buildRustPackage` and their `Cargo.lock`), Python plugins and scripts in a folder named
  after their module.
- Secrets: `secrets/<host>.yaml` is readable by that host and the admin key, `secrets/common.yaml` by every host
  (`.sops.yaml` says exactly who). Modules refer to them through `sops.secrets.<name>` and `sops.templates`.

## Style

- Each Nix file starts with a comment naming its path (`# modules/features/infrastructure/forgejo.nix`) and what it is for.
- Comments are plain sentences that say why something is the way it is: the problem it avoids, the measurement behind
  a number, what breaks if it changes. Not what the next line does.
- Pin anything fetched (`rev` + `hash`) and say in a comment where it comes from.
- Prefer options and modules from nixpkgs and the flake inputs over hand-written systemd units and scripts.
- Formatting is `nix fmt` (nixfmt-tree). Unused bindings fail deadnix.

## Checking a change

Run these in the checkout, inside the dev shell (direnv loads it on the desktops; elsewhere `nix develop`), which
carries sops and installs the Git hooks.

- On a desktop with SSH access to lugh, prefer `cosmos-check <host>`, `cosmos-check`, `cosmos-test <tool>` and
  `cosmos-build <host>` to offload evaluation and builds. Stage new files first. See README.md for snapshot and
  comparison behavior. Use the local commands below when SSH is unavailable.
- Quick: evaluate the host you changed without building it. This takes about a minute and catches type errors,
  missing options and wrong paths:
  `nix eval --raw .#nixosConfigurations.<host>.config.system.build.toplevel.drvPath`
- A full build of a host: `rebuild-<host> build` on a desktop (every host but the desktop itself builds on lugh), or
  `nix build --no-link .#nixosConfigurations.<host>.config.system.build.toplevel` anywhere else. For a pull request,
  CI does this for every host.
- Declare local web monitoring in `web.sites.<name>.monitoredUnits` and `listener` (see README.md). Keep
  standalone and remote backend checks on the host running them. Use `cosmos.serviceRegistry` in flake reports.
- Register active Rust tools in `modules/features/agent-tools/packages.nix`. Take `agentTools` in the outer flake
  module and use `(agentTools pkgs).memory` (for example) inside the host module. Build one with
  `nix build --no-link .#agent-memory` or all with `nix build --no-link .#checks.x86_64-linux.agent-tools`.
- Rust tools: `cargo check` and `cargo test` in the tool's folder (`nix shell nixpkgs#cargo nixpkgs#rustc` if they're
  not on PATH), then the host evaluation, since Nix builds them from `Cargo.lock`.
- A change to a shared module (`base`, `desktop`, `server`, …) affects several hosts: evaluate each of them.
- The pre-commit hooks run formatting and deadnix. A misformatted file is fixed in place and the commit stops: look at
  the change, add it, commit again. CI on Forgejo runs the same hooks and builds every host on each push.

## Secrets

- Use the dev shell's `sops`: `sops set secrets/<file>.yaml '["key"]' '"value"'`. The admin key comes from
  1Password (`SOPS_AGE_KEY_CMD`), so the owner approves each use there.
- Make random values with `od -An -tx1 -N32 /dev/urandom | tr -d ' \n'` (there is no openssl). Never print a secret.
  To check that one is set, count its length: `sops -d --extract '["key"]' secrets/<file>.yaml | wc -c`.
- A new secret needs the right file for who reads it, and `owner`/`mode` on `sops.secrets.<name>` when a service
  other than root reads it.

## Git

The repository lives on Forgejo (git.gatica.one, the `origin` remote), which mirrors to GitHub. Main is what the
hosts run.

### Branches and pull requests

An agent working on its own (Hermes, from a request in chat) never commits to main. It works on a branch and opens a
pull request, and the owner merges it:

1. Start from a fresh main: `git fetch origin` and a worktree on a new branch named `agent/<topic>`, for example
   `git worktree add .worktrees/<topic> -b agent/<topic> origin/main`. One branch per request.
2. Enter the dev shell once in the new worktree (`nix develop -c true`): until then the Git hooks refuse to commit.
3. Make the change, check it (see Checking a change), and commit in small steps that each make sense alone.
4. Push the branch (`git push -u origin agent/<topic>`) and open a pull request against main. Its description says:
   what changed and why, which hosts it affects, how it was checked, and what the owner has to do by hand before or
   after merging (secrets to add, a NetBird policy, a DNS record, a file to put in a store).
5. CI builds every host on the pull request. If it fails, fix it on the same branch. Answer review comments on the
   same branch too, with new commits rather than rewritten ones.
6. Once it is merged, remove the worktree and the branch.

An agent working beside the owner in their own checkout (Claude Code on a desktop) commits to main when the owner
asks it to. A commit on main pushes itself to Forgejo (a post-commit hook). The push runs in the background, so the
hook's "push to Forgejo… Passed" only means it started. More than one agent commits to main, and when another's
commit got there first the hook rebases yours onto it and pushes again, unless that's not safe (uncommitted changes,
a conflict), when it leaves things as they were and tells the owner. Before saying a commit is on main, wait a few
seconds and check: `git fetch origin && git status -sb` must not say "ahead". If it does, `git pull --rebase` and
`git push` (your commits only, never ones already pushed).

### Commits

- Messages: a subject in the form `Area: what changes`, in plain words, sentence case, no full stop, for example
  `nabu: Qwen4 35B as main, Defiant Fable 9B as helper and vision`. Then a body, wrapped at about 80 characters, that
  says why: what was measured or tried, and what the owner still has to do.
- Authorship: Hermes commits as itself (its own name and address). When a plan subagent wrote the change (its diff),
  Hermes ends the body with a `Co-Authored-By:` line naming the model that plan says it ran on; when it didn't, the
  commit carries none. An agent committing in the owner's name ends the body with a `Co-Authored-By:` line naming
  itself and the model it really runs on. Never copy one from another commit: the lines are the record of which
  model did which work.
- Before each commit, check what is staged (`git diff --cached --name-only`): an earlier `git add` may have left
  something there. Commit one at a time rather than chaining several commits in one command, and after any signing
  error, run `git log -1` before retrying: the commit may have gone through.
- Never rewrite history that is already pushed (`git branch -r --contains <commit>`), and never force-push main. If
  something private reached a pushed commit, stop and tell the owner.

## Secrets an agent can't reach

An agent without the admin key (Hermes) can't read or change `secrets/`. When a change needs a new secret, refer to it
in Nix by the name it will have, and list it in the pull request (file, key, what goes in it) for the owner to add
before merging.

## Deploying

The owner deploys, not agents. Each host runs a commit from main, so a host's health report names exactly what is
live: the change is built (by CI for a pull request, or `rebuild-<host> build`), committed or merged, then the owner
runs `rebuild-<host>` (switch) from a clean tree. Changes to Hermes' settings or MCP servers also need hermes-agent
and hermes-backend restarted on lugh. When you finish a change, say which hosts need a rebuild and anything else the
owner has to do by hand.
