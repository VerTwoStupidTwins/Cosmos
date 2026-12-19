#!/usr/bin/env -S nix shell nixpkgs#bash nixpkgs#curl nixpkgs#jq nixpkgs#yq-go nixpkgs#unzip nixpkgs#coreutils -c bash
# modules/features/minecraft/update-pack.sh
#
# Writes pack.json (next to this script) for the Minecraft server and the Prism instance, from a CurseForge pack's
# server zip: ./update-pack.sh ~/Downloads/Craftoria-Server-1.37.0.zip
#
# The server zip holds no mods, only ServerStarter's config: the client pack's address, the NeoForge version and the
# client-only mods to leave off a server. The client pack's manifest gives every file a direct CDN link, the ones
# CurseForge keeps from launchers included, so each file is downloaded once here and pinned by its hash. That is what
# lets Nix build the server without a CurseForge login, and Prism get the files it would send you to a browser for.
set -euo pipefail

server_zip=$(realpath "$1")
out="$(dirname "$(realpath "$0")")/pack.json"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

unzip -q -d server "$server_zip"
cfg=server/server-setup-config.yaml
pack_url=$(yq '.install.modpackUrl' "$cfg")
neoforge=$(yq '.install.loaderVersion' "$cfg")
ignore=$(yq -o=json '[.install.formatSpecific.ignoreProject[]]' "$cfg")

echo "Pack: $pack_url"
curl -sSfL -o pack.zip "$pack_url"
unzip -q -d pack pack.zip manifest.json
manifest=pack/manifest.json

# One line per file: project, file, URL, hash, the file's own name, and what it is. A zip is a resource pack unless
# it has a shaders folder at the top (then a shader pack); CurseForge's manifest doesn't say which.
mkdir files
fetch() {
  local project=$1 file=$2 url=$3 path name kind
  path="files/$file"
  curl -sSfL --retry 3 -o "$path" "$url"
  name=$(basename "$url")
  name=$(printf '%b' "${name//%/\\x}")
  case "$name" in
    *.jar) kind=mod ;;
    *) if unzip -Z1 "$path" | grep -q '^shaders/'; then kind=shaderpack; else kind=resourcepack; fi ;;
  esac
  jq -cn --argjson project "$project" --argjson file "$file" --arg url "$url" \
    --arg sha256 "$(sha256sum "$path" | cut -d' ' -f1)" --arg name "$name" --arg kind "$kind" \
    '{$project, $file, $url, $sha256, $name, $kind}'
  rm "$path"
}
export -f fetch
jq -r '.files[] | "\(.projectID)\n\(.fileID)\n\(.downloadUrl)"' "$manifest" |
  xargs -d '\n' -n3 -P16 bash -c 'fetch "$@"' _ > files.jsonl
echo "Files: $(wc -l < files.jsonl) of $(jq '.files | length' "$manifest")"
[ "$(wc -l < files.jsonl)" -eq "$(jq '.files | length' "$manifest")" ] || { echo "Some downloads failed" >&2; exit 1; }

jq -n --slurpfile manifest "$manifest" --slurpfile files files.jsonl --arg url "$pack_url" \
  --arg sha256 "$(sha256sum pack.zip | cut -d' ' -f1)" --arg neoforge "$neoforge" --argjson ignore "$ignore" '
  $manifest[0] as $m | {
    name: $m.name,
    version: $m.version,
    minecraft: $m.minecraft.version,
    neoforge: $neoforge,
    pack: { $url, $sha256 },
    serverIgnore: $ignore,
    files: ($files | sort_by(.file)),
  }' > "$out"
echo "Wrote $out"
