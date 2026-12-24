# A path flake gives both snapshots the same revision metadata, including on dirty worktrees.
set -euo pipefail
action=$1 target=$2 current="path:$PWD/$3" base="path:$PWD/$4"
echo "Running on $(hostname)"
build() {
  nix build --no-write-lock-file --no-link --print-out-paths --print-build-logs "$@"
}
systems() {
  nix eval --no-write-lock-file --raw "$1#nixosConfigurations" --apply '
    hosts: builtins.concatStringsSep "\n" (builtins.attrValues (builtins.mapAttrs
      (name: host: name + " " + host.config.system.build.toplevel.drvPath) hosts)) + "\n"'
}
case "$action" in
  check)
    if [[ $target == all ]]; then
      names=$(nix eval --no-write-lock-file --raw "$current#checks.x86_64-linux" \
        --apply 'checks: builtins.concatStringsSep "\n" (builtins.attrNames checks)')
      [[ -n $names ]] || exit 1
      args=()
      while read -r name; do args+=("$current#checks.x86_64-linux.$name"); done <<<"$names"
      build --keep-going "${args[@]}"
    else
      nix eval --no-write-lock-file --raw "$current#nixosConfigurations.$target.config.system.build.toplevel.drvPath"
      echo
    fi ;;
  build) build "$current#nixosConfigurations.$target.config.system.build.toplevel" ;;
  test) build "$current#packages.x86_64-linux.agent-$target" ;;
  diff)
    systems "$base" > baseline
    systems "$current" > worktree
    if diff -U0 baseline worktree; then echo "No host derivations changed"; else [[ $? == 1 ]]; fi ;;
  *) exit 2 ;;
esac
