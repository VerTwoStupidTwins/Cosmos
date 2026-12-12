# modules/features/languagetool.nix
{
  # LanguageTool, a spelling, grammar and style checker, at grammar.gatica.one over NetBird only. Editors and browsers
  # use it in place of languagetool.org: Obsidian's LanguageTool plugin and the browser extension take
  # https://grammar.gatica.one as a custom server ("/v2" is added by the client). It has no accounts, and its clients
  # can't sign in, so it isn't behind the oauth2-proxy gate; NetBird's owner-only access is what guards it.
  #
  # With LanguageTool's English n-gram data, which catches confused words (their/there, affect/effect) by how often
  # each appears in context. It's 9 GB to download and 15 GB unpacked, read from disk (the kernel caches what's used),
  # so it costs disk, not memory. It's fetched once at first start, not through the Nix store: 15 GB there would be
  # uploaded to the binary cache and copied on every rebuild that touched it.
  flake.modules.nixos.languagetool =
    { config, pkgs, ... }:
    let
      port = 8081;
      ngrams = {
        dir = "/var/lib/languagetool-ngrams";
        # The newest English set; languagetool.org publishes no checksum, so the size and the zip's own CRCs are checked.
        url = "https://languagetool.org/download/ngram-data/ngrams-en-20150817.zip";
        size = 8961853713;
      };
    in
    {
      services.languagetool = {
        enable = true;
        inherit port;
        # Browser extensions call it from other sites' pages.
        allowOrigin = "*";
        settings = {
          cacheSize = 5000;
          # The directory holding en/.
          languageModel = ngrams.dir;
        };
        # The JVM's heap; one person's texts, with the n-gram lookups, fit easily in 3 GB.
        jvmOptions = [ "-Xmx3g" ];
      };

      # Downloads and unpacks the n-gram data if it isn't there yet, then starts LanguageTool. It runs in the background
      # (not a oneshot), so a switch doesn't wait hours for it. A broken download resumes on the next try.
      systemd.services.languagetool-ngrams = {
        description = "Download LanguageTool's English n-gram data";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        path = [
          pkgs.curl
          pkgs.unzip
          pkgs.coreutils
          config.systemd.package
        ];
        unitConfig.ConditionPathExists = "!${ngrams.dir}/en";
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "5min";
        };
        script = ''
          mkdir -p ${ngrams.dir}
          cd ${ngrams.dir}
          curl --fail --location --silent --show-error --continue-at - --output ngrams.zip.partial ${ngrams.url}
          if [ "$(stat -c %s ngrams.zip.partial)" != ${toString ngrams.size} ]; then
            echo "download is the wrong size; starting again next time" >&2
            rm -f ngrams.zip.partial
            exit 1
          fi
          unzip -tq ngrams.zip.partial
          rm -rf unpack && mkdir unpack
          unzip -q ngrams.zip.partial -d unpack
          mv unpack/en en
          rm -rf unpack ngrams.zip.partial
          chmod -R a+rX en
          systemctl start --no-block languagetool.service
        '';
      };

      # Read by LanguageTool's dynamic user. Until the data is there LanguageTool stays down (it won't start without its
      # language model directory); the download starts it when it's done.
      systemd.services.languagetool.unitConfig.ConditionPathExists = "${ngrams.dir}/en";

      topology.self.services.languagetool = {
        name = "LanguageTool";
        info = "grammar.gatica.one";
        details.role.text = "Spelling and grammar checking for Obsidian, Zed and the browser.";
      };

      web.sites.grammar = {
        inherit port;
        healthPath = "/v2/languages";
        # It has no page of its own, so the card is mostly its up/down dot; it links to the language list.
        homepage = {
          name = "LanguageTool";
          group = "Everyday";
          icon = "si-languagetool";
          description = "Grammar checking for Obsidian and the browser";
          path = "/v2/languages";
        };
      };

      monitor = {
        units = [ "languagetool" ];
        ports.languagetool = port;
      };
    };
}
