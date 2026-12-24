# modules/features/hermes/vaults.nix
# Each vault tool needs its own socket and write boundary.
{ agentTools, ... }:
{
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.hermes-agent;
      # The owner's Obsidian vaults, where they sync (notes.nix), and their search indexes (memory-store.nix).
      campaignsVault = config.notes.extraVaultPaths.campaigns;
      # The notes tool serving one vault: its search by meaning, then the serve flags.
      vaultServer = vault: collection: serveArgs: {
        inherit vault;
        command = lib.getExe config.notes.package;
        args = [
          "--vault"
          vault
          "serve"
        ]
        ++ serveArgs
        ++ config.memory.vaultSearchArgs collection;
      };

      # The figures tool (agent-tools/figures): diagrams Hermes draws as SVG, images from the web and pictures the owner
      # sent, saved into a vault's _attachments/Figures for notes to embed. Add only, like the inbox tools. --art-dir is
      # where the art tool kept the pictures nabu's image model drew until 2026-12-15, still there to keep by name.
      inherit (agentTools pkgs) figures;
      figuresServer = vault: {
        inherit vault;
        command = lib.getExe figures;
        args = [
          "--vault"
          vault
          "--art-dir"
          "${cfg.stateDir}/art"
          "--fonts"
          "${pkgs.dejavu_fonts}/share/fonts"
        ];
      };
      # The tools that write the vaults, each run in a unit of its own (hermes-vault-<name>@, below) that may write its
      # vault, while Hermes and everything it runs see the vaults read-only. Hermes reaches each over a socket, so its
      # own file and terminal tools can't change a note around the tools' rules: the inbox and research folders take
      # new notes only, and edits and moves wait for the owner.
      vaultTools = {
        notes = vaultServer config.notes.vault "notes" [ ];
        inbox = vaultServer config.notes.vault "notes" [ "--create-only" ];
        filing = vaultServer config.notes.vault "notes" [ "--filing" ];
        wiki = vaultServer config.notes.vault "notes" [
          "--inbox"
          "Wiki"
          "--create-only"
        ];
        campaign_research = vaultServer campaignsVault "notes-campaigns" [
          "--inbox"
          "Research"
          "--create-only"
        ];
        campaigns = vaultServer campaignsVault "notes-campaigns" [ ];
        campaign_inbox = vaultServer campaignsVault "notes-campaigns" [ "--create-only" ];
        figures = figuresServer config.notes.vault;
        campaign_figures = figuresServer campaignsVault;
      };
      vaultSocket = name: "/run/hermes-vault/${name}.sock";
      # What Hermes runs for a vault tool: a pipe to its socket.
      vaultClient = name: {
        command = lib.getExe pkgs.socat;
        args = [
          "STDIO"
          "UNIX-CONNECT:${vaultSocket name}"
        ];
      };
    in
    {
      # Each vault tool (vaultTools): one instance per connection, talking MCP over the socket, as hermes but able to
      # write only its own vault.
      systemd.services = lib.mapAttrs' (
        name: tool:
        lib.nameValuePair "hermes-vault-${name}@" {
          description = "Hermes' ${name} vault tool";
          serviceConfig = {
            ExecStart = lib.escapeShellArgs ([ tool.command ] ++ tool.args);
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
            User = "hermes";
            Group = "hermes";
            SupplementaryGroups = [ "notes" ];
            # New notes and figures stay writable by the notes group, for the vault's sync.
            UMask = "0007";
            ProtectSystem = "strict";
            ReadWritePaths = [ tool.vault ];
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        }
      ) vaultTools;
      systemd.sockets = lib.mapAttrs' (
        name: _:
        lib.nameValuePair "hermes-vault-${name}" {
          wantedBy = [ "sockets.target" ];
          listenStreams = [ (vaultSocket name) ];
          socketConfig = {
            Accept = true;
            SocketUser = "hermes";
            SocketGroup = "hermes";
            SocketMode = "0600";
          };
        }
      ) vaultTools;
      services.hermes-agent = {
        # The Notes vault (its rules: Reference/How this vault works). Reading is free; editing and moving ask the owner
        # first (trust below), since nothing here has an undo.
        mcpServers.notes = vaultClient "notes" // {
          tools.exclude = [
            "create"
            "file_note"
            "discard_note"
          ];
        };
        # New notes go in its Inbox without asking: they never replace a note, and the owner reviews the inbox.
        mcpServers.inbox = vaultClient "inbox" // {
          tools.include = [ "create" ];
        };
        # Filing the Notes inbox, for the nightly job when nobody is there to ask. The owner's review mark is the
        # approval: file_note refuses a note still marked pending and discard_note deletes only one marked delete. A tick
        # in the tasks note is approval too: clear_done archives a note only once all its to-dos are ticked.
        mcpServers.filing = vaultClient "filing" // {
          tools.include = [
            "file_note"
            "discard_note"
            "clear_done"
          ];
        };
        # Research reports go into the Notes vault's Wiki folder: the notes tool reads and searches the whole vault but
        # can only add new notes there, never change one, so it needs no approval.
        mcpServers.wiki = vaultClient "wiki";
        # Research for the game (real geography, history, myth… as inspiration) goes into the campaigns vault's Research
        # folder the same way: add only, so no approval.
        mcpServers.campaign_research = vaultClient "campaign_research";
        # The campaigns vault (D&D 5e 2024 homebrew: Worlds/ and Campaigns/), split the same way: new notes in its inbox
        # freely, edits and moves asked for.
        mcpServers.campaigns = vaultClient "campaigns" // {
          tools.exclude = [ "create" ];
        };
        mcpServers.campaign_inbox = vaultClient "campaign_inbox" // {
          tools.include = [ "create" ];
        };
        # Figures for notes, one server per vault so a figure lands beside the notes that embed it. Research
        # subagents inherit these, so a report can carry its own diagrams and images.
        mcpServers.figures = vaultClient "figures";
        mcpServers.campaign_figures = vaultClient "campaign_figures";
        settings = {
          # Untrusted servers ask before every tool not marked read-only; our read tools carry that mark.
          mcp_servers = {
            notes.trust = "untrusted";
            campaigns.trust = "untrusted";
          };
        };
      };
    };

}
