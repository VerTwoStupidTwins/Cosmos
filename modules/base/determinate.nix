# modules/base/determinate.nix
# Determinate Nix on every host: Determinate's validated Nix build and its daemon, determinate-nixd, in place of the
# nixpkgs nix-daemon. Same Nix base (2.35.6), so no store-schema change and rollback is safe.
{ inputs, ... }:
let
  # Alloy's OTLP/HTTP receiver on every host (observed.nix), which passes the traces on to Tempo on lugh. Nix adds
  # /v1/traces itself; when nothing listens there it prints a warning and carries on, no slower.
  otlpEndpoint = "http://127.0.0.1:4319";
in
{
  flake.modules.nixos.base = {
    imports = [ inputs.determinate.nixosModules.default ];

    # OpenTelemetry traces of evaluation, builds, substitutions, HTTP requests and daemon connections (Determinate Nix
    # 3.23+). The daemon ignores what clients send, so it gets its own settings (nix.custom.conf); the CLI reads the
    # endpoint from its environment, in every login shell and SSH session (nh, rebuild-<host>). No sampling: every
    # trace is kept.
    nix.settings = {
      otlp = true;
      otlp-endpoint = otlpEndpoint;
    };
    environment.sessionVariables.OTEL_EXPORTER_OTLP_ENDPOINT = otlpEndpoint;
    # The build checks the generated file by running `nix config show` with it and failing on any warning. With otlp
    # on, that command tries to send its own trace, finds no receiver in the build sandbox, and warns. Unknown
    # settings still fail the build.
    nix.checkAllErrors = false;

    # Keeps nixpkgs#… and <nixpkgs> on the system's nixpkgs; the module would otherwise point them at nixpkgs-weekly.
    nix.registry.nixpkgs.flake = inputs.nixpkgs;

    # nh clean already collects garbage on a schedule; Determinate's disk-driven GC on top would be a second policy.
    # Crash reports go to Determinate's Sentry by default.
    environment.etc."determinate/config.json".text = builtins.toJSON {
      garbageCollector.strategy = "disabled";
      telemetry.sentry.endpoint = null;
    };
  };

  # Services don't see session variables. Not systemd's global environment either: it would reach every service that
  # speaks OpenTelemetry (Loki, Tempo and Pyroscope among them) and could set them tracing themselves into Tempo. So
  # only the two that run Nix for the owner: CI's jobs (forgejo.nix) and Hermes' commands (hermes.nix), both on lugh.
  # Hermes' own traces name their endpoint explicitly (127.0.0.1:4318), so the variable doesn't move them.
  flake.modules.nixos.forgejo.services.forgejo-runner.instances.lugh.settings.runner.envs.OTEL_EXPORTER_OTLP_ENDPOINT =
    otlpEndpoint;
  flake.modules.nixos.hermes.services.hermes-agent.environment.OTEL_EXPORTER_OTLP_ENDPOINT =
    otlpEndpoint;

  # The builder fetches Determinate Nix from its own cache instead of building it from source; Attic passes it on to
  # every other host through cache-pull.
  flake.modules.nixos.builder.nix.settings = {
    extra-substituters = [ "https://install.determinate.systems" ];
    extra-trusted-public-keys = [ "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=" ];
  };
}
