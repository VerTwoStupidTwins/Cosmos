out=$STATE_DIRECTORY/media.prom
tmp=$(mktemp -p "$STATE_DIRECTORY")
jf() {
  curl -fsS --max-time 10 \
    -H "Authorization: MediaBrowser Token=\"$(cat "$CREDENTIALS_DIRECTORY/jellyfin-api-key")\"" \
    "http://127.0.0.1:@jellyfin@$1"
}
{
  if sessions=$(jf "/Sessions?activeWithinSeconds=120"); then
    echo "jellyfin_up 1"
    jq -r '
      [.[] | select(.NowPlayingItem)] as $s
      | "jellyfin_streams{method=\"DirectPlay\"} \([$s[] | select(.PlayState.PlayMethod == "DirectPlay")] | length)",
        "jellyfin_streams{method=\"DirectStream\"} \([$s[] | select(.PlayState.PlayMethod == "DirectStream")] | length)",
        "jellyfin_streams{method=\"Transcode\"} \([$s[] | select(.PlayState.PlayMethod == "Transcode")] | length)",
        "jellyfin_streams_paused \([$s[] | select(.PlayState.IsPaused)] | length)",
        "jellyfin_sessions \(length)"' <<<"$sessions"
    jf /Items/Counts | jq -r '
      "jellyfin_library_items{type=\"movies\"} \(.MovieCount)",
      "jellyfin_library_items{type=\"series\"} \(.SeriesCount)",
      "jellyfin_library_items{type=\"episodes\"} \(.EpisodeCount)",
      "jellyfin_library_items{type=\"books\"} \(.BookCount)"' || true
  else
    echo "jellyfin_up 0"
  fi
  for gt in /sys/class/drm/card*/device/tile*/gt*; do
    [ -r "$gt/gtidle/idle_residency_ms" ] || continue
    name=$(cat "$gt/gtidle/name")
    echo "xe_gt_idle_residency_ms_total{gt=\"$name\"} $(cat "$gt/gtidle/idle_residency_ms")"
    echo "xe_gt_frequency_mhz{gt=\"$name\"} $(cat "$gt/freq0/act_freq")"
  done
} >"$tmp"
chmod 644 "$tmp"
mv "$tmp" "$out"
