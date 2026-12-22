# modules/base/known-hosts.nix
# Each host's SSH host key, so every host knows the others without trust-on-first-use. A host's key is also its sops
# identity: ssh-to-age turns it into the age key for that host in .sops.yaml, which is how to check a key here. A reinstall
# that makes a new key changes both.
{ config, lib, ... }:
let
  hostKeys = config.cosmos.hostKeys;
  peers = config.cosmos.netbird.peers;
  # Other names a host answers SSH under: Forgejo's Git over SSH is lugh's sshd (modules/features/infrastructure/forgejo.nix).
  aliases.lugh = [ "git.gatica.one" ];
in
{
  options.cosmos.hostKeys = lib.mkOption {
    description = "Each host's ed25519 SSH host key (/etc/ssh/ssh_host_ed25519_key.pub), without the comment.";
    type = lib.types.attrsOf lib.types.str;
  };

  config.cosmos.hostKeys = {
    lugh = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIF3DM9wpr41MlWUe1+C05lht9vg1a9h1XNqFGBbw5oAU";
    nabu = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN0Rbun4edklZJ1+FXTYmOA/a+guYpFqYwal3HwZxgTd";
    tenjin = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOJF/cycor9+kykf4SVYNLraIPJ68HOsawS7ctmoB+eY";
    brigid = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM3KPH0WZe3fplK+dgBhCiekJc1xa6B/Zd7AvpbQ3qlS";
    kuebiko = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIATqxDuoNXq3nQONk+lZlqJGAdRwKx9SJ5NCu48B+wWp";
    nisaba = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAacHnT77hQ/dLVyAoaJC4x+ER5w/v8FvKjA6wagR5HP";
    macuil = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIODlFDscqfzAGJV6k+xmL/qivPrFWWhLMpVggpDFNp2y";
    odin = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMBto/ZJVtyPDnvAYtxv7Hqrov4Ahl0VMPq8BuGcjQls";
  };

  # Under its short name, its NetBird name, its NetBird address and any aliases.
  config.flake.modules.nixos.base.programs.ssh.knownHosts = lib.mapAttrs (host: key: {
    hostNames = [
      host
      "${host}.netbird.cloud"
    ]
    ++ lib.optional (peers ? ${host}) peers.${host}.ip
    ++ aliases.${host} or [ ];
    publicKey = key;
  }) hostKeys;
}
