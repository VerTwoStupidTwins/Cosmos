# The package supplies the worker directory and each command shares this client.
set -euo pipefail
action=${0##*/}
action=${action#cosmos-}
usage() {
  echo "Usage: cosmos-check [HOST] | cosmos-build HOST | cosmos-test TOOL | cosmos-diff REF"
}
if [[ ${1-} == --help ]]; then usage; exit 0; fi
case "$action:$#" in
  check:0) target=all ;;
  check:1|build:1|test:1)
    [[ $1 =~ ^[a-z][a-z0-9-]*$ && $1 != all ]] || { usage >&2; exit 2; }
    target=$1 ;;
  diff:1) target=all ;;
  *) usage >&2; exit 2 ;;
esac

root=$(git rev-parse --show-toplevel)
cd "$root"
[[ -f flake.lock && -f modules/hosts.nix ]] || { echo "Run in a Cosmos checkout" >&2; exit 2; }
umask 077
logs=${XDG_STATE_HOME:-$HOME/.local/state}/cosmos
mkdir -p "$logs"
log=$(mktemp "$logs/$action-XXXXXXXX.log")
echo "Log: $log" >&2

snapshot() {
  nix flake prefetch --json "$1" | jq -er '.storePath | capture("^/nix/store/(?<path>[a-z0-9]{32}-source)$").path'
}

run_remote() {
  local current base=none revision
  current=$(snapshot .)
  local sources=("$current")
  if [[ $action == diff ]]; then
    revision=$(git rev-parse --verify --end-of-options "$1^{commit}")
    base=$(snapshot "git+file://$root?rev=$revision")
    echo "Base: $revision"
    if [[ $base == "$current" ]]; then echo "Identical source snapshots"; return; fi
    sources+=("$base")
  fi
  echo "Sending $current to lugh for $action ($target)"
  # Only validated names cross the remote shell. Extract before starting Nix so a partial transfer fails.
  # A long window lets the second snapshot reuse the first snapshot’s large binary assets.
  tar -cf - -C "${workerDir:?}" worker.sh -C /nix/store "${sources[@]}" |
    zstd -q --long=27 -3 |
    ssh -T -o ForwardAgent=no -o ConnectTimeout=15 lugh "bash -euo pipefail -c '
      dir=\$(mktemp -d /tmp/cosmos.XXXXXXXX)
      trap \"chmod -R u+w -- \$dir && rm -rf -- \$dir\" EXIT
      cd \"\$dir\"
      zstd -qd | tar -xf -
      bash worker.sh $action $target $current $base
    '"
}
run_remote "$@" 2>&1 | tee "$log"
