# modules/features/hermes/code-profile.nix
# Refresh the code profile after its parent so it inherits the current plugins and credentials.
{ inputs, ... }:
{
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      hermesPaths,
      hermesLinkedPlugins,
      ...
    }:
    let
      cfg = config.services.hermes-agent;
      inherit (hermesPaths) hermesHome codeHome cosmosClone;
      inherit (hermesLinkedPlugins) obsidianPlugin designSkillsPlugin;
      skillsDir = "${hermesHome}/skills";

      # Hermes copies its bundled skills out of the Nix store with the store's read-only modes, so it can't edit or
      # patch them. The modes aren't part of the hash Hermes uses to spot user edits, so this doesn't stop updates.
      unlockSkills = ''
        if [ -d ${skillsDir} ]; then
          find ${skillsDir} -user hermes \( -type d -o -type f \) ! -perm -u+w,g+w -exec chmod u+w,g+w {} + || true
        fi
      '';
      # The code profile: a second Hermes profile, served by the same gateway (Hermes multiplexes every profile in
      # profiles/), that changes the Cosmos repo in its own clone and opens pull requests (the repo's AGENTS.md says
      # how). The everyday profile hands it work through the code route (research-routing), and Desktop can open it
      # directly. It shares memory (our provider) and the MCP servers, but not the vault and figure tools, which coding
      # has no use for. Its skills, sessions, state and ChatGPT sign-in are its own, kept by Hermes.
      codeSettings = lib.recursiveUpdate cfg.settings {
        # Its terminal starts in the clone, which also makes the clone a trusted workspace, so rust-analyzer and the
        # other language servers that run project code check each edit there.
        terminal.cwd = cosmosClone;
        lsp.trusted_workspaces = [ cosmosClone ];
        # /rollback, from snapshots taken before each edit and destructive command.
        checkpoints.enabled = true;
        mcp_servers =
          lib.genAttrs
            [
              "notes"
              "inbox"
              "filing"
              "wiki"
              "campaign_research"
              "campaigns"
              "campaign_inbox"
              "figures"
              "campaign_figures"
              "blender"
              "freecad"
              "hosts"
              "incidents"
            ]
            (_: {
              enabled = false;
            });
        plugins.enabled = lib.remove "obsidian" cfg.settings.plugins.enabled;
        # It runs on main like the everyday profile, but thinks briefly: with a plan from ChatGPT its job is mostly
        # applying a diff, and a small fix without one still gets some reasoning. Thinking is chosen per request, so it
        # shares the loaded main with chats thinking at high. Its own subagents, for bounded pieces of a change, don't
        # think at all (main answered in 4 tokens without, 57 with). They had a coding model on lugh's B580 until
        # 2026-12-12, which Wolf stopped mid-task whenever a game streamed. Planning stays on ChatGPT; it never hands
        # work to itself.
        agent.reasoning_overrides.main = "low";
        # No cap on rounds: a change to the repo can take many, and the caps below stop the loops it has had.
        agent.max_turns = null;
        # Its own name for nabu, for two request settings only coding gets. On 2026-12-12 a homepage change ran 80
        # minutes: past about 65K of context main began thinking in circles (40,571 tokens in one 587 s step) until
        # Hermes' repetition guard cut it, 10 minutes into a loop. The cap ends any one step after 8,192 tokens
        # (about 2 minutes on main); a longer answer carries on in the next request, where the guard checks it. The
        # presence penalty completes the Qwen sampling preset main already runs with (temperature 1.0, top-p 0.95,
        # top-k 20), which pairs it with 1.5 against endless repetition; llama.cpp applies it over the last 64
        # tokens only, so code copied from earlier in the context isn't penalised.
        providers.nabu-code = {
          base_url = cfg.settings.model.base_url;
          api_key = cfg.settings.model.api_key;
          extra_body = {
            max_tokens = 8192;
            presence_penalty = 1.5;
          };
        };
        model.provider = "nabu-code";
        delegation = {
          reasoning_effort = "none";
          backends.research-routing.code_profile = null;
        };
      };
      # Hermes' own merge (Nix's keys win, keys Hermes wrote are kept), as for the default profile's config.yaml.
      configMerge = import "${inputs.hermes-agent}/nix/configMergeScript.nix" { inherit pkgs; };
    in
    {
      # Obsidian's plugin is an Agent Plugin (plugin.json, no plugin.yaml), which extraPlugins refuses, so it's linked
      # here. The Claude provider's copy, which this used to refresh, is removed: Hermes loads any model provider it
      # finds in plugins/, and that one would look for a Claude CLI that is no longer installed.
      system.activationScripts.hermes-home-private = lib.stringAfter [ "hermes-agent-setup" ] ''
        chmod 2750 ${hermesHome}
        ${unlockSkills}
        rm -rf ${hermesHome}/plugins/claude-subscription-directsdk
        ln -sfn ${obsidianPlugin} ${hermesHome}/plugins/obsidian
        ln -sfn ${designSkillsPlugin} ${hermesHome}/plugins/design-skills

        # The code profile (codeSettings), refreshed on every boot and switch: its config merged like the default's,
        # and the default's .env, SOUL.md and plugins copied over, since Hermes reads them per profile and the
        # plugins' links into the Nix store would otherwise go stale. Writing config.yaml is what makes the folder
        # a profile, the first time. Its home is kept out of the group's reach like the default's (2750): Hermes counts
        # a group-writable home as unsafe and won't relay Desktop's or the dashboard's chats to its gateway.
        install -d -o hermes -g hermes -m 2750 ${codeHome}
        chmod 2750 ${codeHome}
        ${configMerge} ${pkgs.writeText "code-config.json" (builtins.toJSON codeSettings)} ${codeHome}/config.yaml
        chown hermes:hermes ${codeHome}/config.yaml
        chmod 0660 ${codeHome}/config.yaml
        install -o hermes -g hermes -m 0600 ${hermesHome}/.env ${codeHome}/.env
        install -o hermes -g hermes -m 0640 ${hermesHome}/SOUL.md ${codeHome}/SOUL.md
        # The tracing plugin's config (without it the code profile's turns never reached Tempo) and the homelab map.
        install -o hermes -g hermes -m 0640 ${hermesHome}/hermes_otel.yaml ${codeHome}/hermes_otel.yaml
        install -o hermes -g hermes -m 0640 ${hermesHome}/homelab-map.md ${codeHome}/homelab-map.md
        rm -rf ${codeHome}/plugins
        cp -a ${hermesHome}/plugins ${codeHome}/plugins
        rm -f ${codeHome}/plugins/obsidian
        chown -hR hermes:hermes ${codeHome}/plugins
      '';

      # Hermes copies new bundled skills as it starts, so each start also unlocks the ones the previous start copied.
      # The repo carries no skills: they're Hermes' own, kept in its state and changed only by Hermes or the owner.
      systemd.services.hermes-agent.preStart = lib.mkAfter unlockSkills;
    };

}
