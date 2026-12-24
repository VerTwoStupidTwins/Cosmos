# modules/checks/secrets.nix
# Only send file metadata to the checker. Unit environments and rendered templates can contain credentials.
{ config, lib, ... }:
let
  describe =
    _: system:
    let
      c = system.config;
      access = file: {
        inherit (file) mode path;
        ownerKnown =
          if file.owner != null then
            builtins.hasAttr file.owner c.users.users
          else
            file.uid == 0
            || (file.uid != null && lib.any (user: user.uid == file.uid) (builtins.attrValues c.users.users));
        groupKnown =
          if file.group != null then
            builtins.hasAttr file.group c.users.groups
          else
            file.gid == 0
            || (
              file.gid != null && lib.any (group: group.gid == file.gid) (builtins.attrValues c.users.groups)
            );
      };
      managed =
        path:
        lib.any (prefix: lib.hasPrefix prefix path) [
          "/run/secrets/"
          "/run/secrets-for-users/"
        ];
      references =
        _: unit:
        let
          sc = unit.serviceConfig;
          env = map (lib.removePrefix "-") (lib.toList (sc.EnvironmentFile or [ ]));
          credentials = map (value: lib.last (lib.splitString ":" value)) (
            lib.toList (sc.LoadCredential or [ ])
          );
        in
        lib.filter managed (env ++ credentials);
    in
    {
      secrets = lib.mapAttrs (
        _: file:
        access file
        // {
          inherit (file) key;
          source = lib.removePrefix "${toString ../../secrets}/" (toString file.sopsFile);
        }
      ) c.sops.secrets;
      templates = lib.mapAttrs (_: file: access file) c.sops.templates;
      services = lib.filterAttrs (_: paths: paths != [ ]) (
        lib.mapAttrs references (lib.filterAttrs (_: unit: unit.enable) c.systemd.services)
      );
    };
in
{
  perSystem =
    { pkgs, ... }:
    let
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      input = pkgs.writeText "secret-metadata.json" (
        builtins.toJSON (lib.mapAttrs describe config.flake.nixosConfigurations)
      );
      run = "${lib.getExe python} -B ${./secrets}/coverage.py ${input} ${../../.sops.yaml} ${../../secrets}";
    in
    {
      packages.secrets-coverage = pkgs.runCommand "secrets-coverage.md" { } ''
        ${run} > "$out"
      '';
      checks.secrets-coverage = pkgs.runCommand "secrets-coverage-check" { } ''
        ${lib.getExe python} -B ${./secrets}/test_coverage.py
        ${run} --check
        touch "$out"
      '';
    };
}
