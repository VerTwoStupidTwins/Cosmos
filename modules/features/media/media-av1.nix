# modules/features/media/media-av1.nix
{ config, ... }:
let
  media = config.cosmos.media.root;
  # What it re-encodes, under /tank/media/library, in this order: each run walks them from the start, so TV that arrived
  # since the last run goes before the movies carry on. TV passed on the TV first (300 episodes, 41% of the size);
  # movies are all 1080p SDR, so there's no HDR metadata to lose. Adult came once those two were done (2026-12-14): 117
  # 8-bit SDR h264 files, 284 GB. Anime last (2026-12-19, ~3,300 files, 6.7 TB of h264 and 1.2 TB of HEVC), once
  # its files could be re-linked in Shoko: see below.
  libraries = [
    "tv"
    "movies"
    "adult"
    "anime-tv"
    "anime-movies"
  ];
  shokoPort = config.cosmos.media.ports.shoko;
  # av1_qsv's quality (lower is better and bigger), tried in turn: a file whose encode falls short on VMAF is encoded
  # again a step lower. On a 9 Mb/s Blade Runner 2099 episode 26/22/19 came out at 0.17/0.41/0.75 of the size and
  # 92.0/95.2/96.4 VMAF; Arcane mostly passes at 26.
  qualities = [
    26
    22
    19
  ];
  # What an encode must score against its original: on average over the sampled frames, and at the 5th percentile, so
  # a few bad seconds (a dark or busy scene the average hides) fail it too. Blade Runner's 26 scored 85.9 there, 22 90.7.
  minVmaf = 93;
  minP5 = 88;
  # An encode must also come out at most this share of the original's size, or it isn't worth the second generation.
  maxRatio = "0.90";
  uid = 2703;
  # When it runs: around the clock since 2026-12-12, while Sonarr Anime fills a ~1,700-episode backlog (01:00-17:00
  # before, 03:00-07:00 until 2026-12-08). Each run has this many hours, then stops between files or mid-encode; the
  # hourly timer starts the next, which also picks up what was imported meanwhile. The card shares the evening with
  # Jellyfin's transcodes.
  hours = 24;
in
{
  # The library re-encoded to AV1 on nisaba's B50: every player in the house decodes AV1, so the files shrink by about half
  # and still play directly at half the bitrate. One file at a time, in runs of at most ${toString hours} hours started
  # hourly (a run still going keeps the next from starting); an interrupted file is simply done again by the next run.
  # The card also transcodes for Jellyfin, which it shares with this job.
  #
  # Each file: skipped if it's AV1 already, changed in the last hour (still being imported) or handled before. Otherwise
  # encoded on the card (video only; audio, subtitles and the rest copied), then kept only if it's as long as the
  # original, at most ${maxRatio} of its size, and scores at least ${toString minVmaf} VMAF against it on average and
  # ${toString minP5} at the 5th-percentile frame (on six 20-second clips); short on VMAF, it's encoded again at the next
  # quality down. A pass replaces the original under the same name, so Sonarr and Jellyfin see the same file. One that
  # fails at every quality, comes out too big or the wrong length is noted and left alone.
  #
  # Anime is matched to its episodes by Shoko, by hash, so an encode would lose its episode. Shoko's file watcher sees
  # the replaced file but keeps the old record, hash and size (it finds a record at that path and doesn't hash it
  # again), so its links survive but stale, until anything rehashes it. So for anime: a file is only encoded if Shoko
  # has it linked to episodes (one record, one location); once it's replaced, Shoko rehashes that record (it keeps
  # its ID, so Shokofin's view of it doesn't change), which drops its links, and the job links it again to the same
  # episodes. Tried by hand on three Soul Eater episodes on 2026-12-19. One Shoko hasn't linked is left for a later
  # run; one whose re-link fails is noted "unlinked", with the episodes it had, for linking by hand.
  #
  # The journal has a line per file (journalctl -u media-av1); Prometheus has the totals (av1_*). By hand:
  # systemctl start media-av1 runs it now, rather than at the next hour.
  flake.modules.nixos.media-av1 =
    { config, pkgs, ... }:
    let
      state = "/var/lib/media-av1";
      ffmpeg = pkgs.jellyfin-ffmpeg;

      encode = pkgs.writeShellApplication {
        name = "media-av1";
        runtimeInputs = [
          ffmpeg
          pkgs.coreutils
          pkgs.curl
          pkgs.findutils
          pkgs.gawk
          pkgs.jq
        ];
        text = ''
          work=${state}/work
          done_file=${state}/done.tsv
          metrics=${state}/metrics
          gpu=/dev/dri/renderD128
          libs=(${toString libraries})
          # Stops by itself ${toString hours} hours on, between files or by cutting the encode short: a clean exit, not a
          # failed unit.
          deadline=$(( $(date +%s) + ${toString hours} * 3600 ))
          left() { echo $(( deadline - $(date +%s) )); }
          mkdir -p "$work" "$metrics"
          rm -f "$work"/*
          touch "$done_file"

          # What was handled before, by path, size and modification time: an upgrade from Sonarr is a new file.
          declare -A handled
          while IFS=$'\t' read -r key _; do handled[$key]=1; done < "$done_file"

          # Totals for node_exporter, from the list of what was handled.
          publish() {
            awk -F'\t' '
              { n[$2]++; if ($2 == "encoded" || $2 == "unlinked") saved += $3 }
              END {
                print "# TYPE av1_files gauge"
                for (r in n) printf "av1_files{result=\"%s\"} %d\n", r, n[r]
                printf "av1_bytes_saved %d\n", saved
              }' "$done_file" > "$metrics/.av1.tmp"
            echo "av1_last_file_timestamp_seconds $(date +%s)" >> "$metrics/.av1.tmp"
            mv "$metrics/.av1.tmp" "$metrics/av1.prom"
          }
          # note <file> <result> <bytes saved> <detail>, keyed by the file as it now is.
          note() {
            printf '%s\t%s\t%s\t%s\n' "$(stat -c '%n|%s|%Y' "$1")" "$2" "$3" "$4" >> "$done_file"
            echo "$2: $1 ($4)"
            publish
          }
          probe() { ffprobe -v error -select_streams v:0 -show_entries "$1" -of csv=p=0 "$2" | head -1; }
          duration() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" | cut -d. -f1; }
          # enc <quality>: $f to $out, decoded on the card where it can; otherwise in software and handed to it (10-bit
          # stays 10-bit). Data tracks are left behind: MP4 has no tag for RTP hint or QuickTime timecode tracks, so
          # copying them failed the whole encode (two adult scenes, 2026-12-14), and no player reads them.
          enc() {
            timeout "$(left)" ffmpeg -nostdin -hide_banner -loglevel error -y \
              -init_hw_device "qsv=hw:$gpu" -hwaccel qsv -hwaccel_output_format qsv -i "$f" \
              -map 0 -map -0:d -c copy -c:v:0 av1_qsv -preset slower -global_quality "$1" "$out" && return 0
            [ "$(left)" -gt 60 ] || return 1
            case "$(probe stream=pix_fmt "$f")" in *10*) fmt=p010le ;; *) fmt=nv12 ;; esac
            timeout "$(left)" ffmpeg -nostdin -hide_banner -loglevel error -y \
              -init_hw_device "qsv=hw:$gpu" -filter_hw_device hw -i "$f" \
              -map 0 -map -0:d -c copy -vf "format=$fmt,hwupload=extra_hw_frames=64" \
              -c:v:0 av1_qsv -preset slower -global_quality "$1" "$out"
          }
          # score: VMAF of $out against $f on samples, as "mean 5th-percentile lowest-clip". Six 20-second clips spread
          # over the file (a short file whole), each original and encode decoded from the same moment (checked: a frame
          # off either way scores 37 to 76), every second frame scored, all the frames pooled. The whole file is encoded
          # with the same settings, so samples judge it fairly at a fraction of the decoding. A clip that can't be
          # scored makes the whole score 0.
          #
          # Frames are paired by count, not timestamp: about one in eight of an encode's timestamps comes out 1 ms off
          # the original's, and pairing by timestamp then set an encoded frame against the original's previous one,
          # every few frames, in some clips and not others. Doom (2005) scored 53.6 (5th percentile 2.1) in one clip
          # that way and 94.6 paired by count; six Blu-ray films were kept for it. Each clip starts halfway between two
          # frames, so a 1 ms difference can't change which frame comes first in either file.
          score() {
            local length clip i rate
            local -a starts
            length=$(duration "$f" || echo 0)
            rate=$(probe stream=r_frame_rate "$f" || echo 24/1)
            if [ "$length" -lt 240 ]; then starts=(0); clip=$length; else
              starts=(); for i in 0 1 2 3 4 5; do starts+=( $(( length * (2 * i + 1) / 12 - 10 )) ); done; clip=20
            fi
            for i in "''${!starts[@]}"; do
              starts[i]=$(awk -v s="''${starts[$i]}" -v r="$rate" \
                'BEGIN { split(r, q, "/"); fps = q[1] / (q[2] ? q[2] : 1); if (!(fps > 0)) fps = 24
                         printf "%.4f", (int(s * fps) + 0.5) / fps }')
            done
            rm -f "$work"/vmaf-*.json
            for i in "''${!starts[@]}"; do
              timeout "$(left)" ffmpeg -nostdin -hide_banner -loglevel error \
                -ss "''${starts[$i]}" -t "$clip" -i "$out" -ss "''${starts[$i]}" -t "$clip" -i "$f" -lavfi \
                "[0:v:0]settb=AVTB,setpts=N,format=yuv420p[d];[1:v:0]settb=AVTB,setpts=N,format=yuv420p[r];[d][r]libvmaf=n_subsample=2:n_threads=4:log_fmt=json:log_path=$work/vmaf-$i.json" \
                -f null - || return 0
            done
            jq -rs --argjson n "''${#starts[@]}" '
              def r: . * 10 | round / 10;
              map([.frames[].metrics.vmaf]) as $clips
              | ($clips | add | sort) as $all
              | if ($clips | length) != $n or any($clips[]; length == 0) then "0 0 0"
                else "\($all | add / length | r) \($all[$all | length * 0.05 | floor] | r) \($clips | map(add / length) | min | r)"
                end' "$work"/vmaf-*.json 2>/dev/null || true
          }

          # Shoko's API, with its key from the unit's credentials (never on a command line).
          api=http://127.0.0.1:${toString shokoPort}/api/v3
          shoko() {
            curl -sf -m 60 -H @<(printf 'apikey: %s\n' "$(< "$CREDENTIALS_DIRECTORY/shoko-api-key")") "$@"
          }
          # shoko_links <file>: its Shoko file ID and episode IDs ("file episode…"), or nothing if Shoko doesn't have it
          # linked to an episode, has it under more than one record or location, or can't be reached.
          shoko_links() {
            local rel=''${1#${media}/library/*/}
            shoko "$api/File/PathEndsWith?path=$(jq -rn --arg p "$rel" '$p | @uri')&includeXRefs=true&limit=10" |
              jq -r --arg p "$rel" '
                [.[] | select(any(.Locations[]; .RelativePath == $p))]
                | select(length == 1 and (.[0].Locations | length) == 1) | .[0]
                | [.ID] + [.SeriesIDs[].EpisodeIDs[].ID] | select(length > 1) | map(tostring) | join(" ")' || true
          }
          # shoko_relink <file> <file ID> <episode ID>…: rehash the replaced file's record and link it to its episodes
          # again. Waits for the new hash (the record's size turns to the file's), then a minute for Shoko's AniDB
          # lookup of it to finish, so it can't come after the link.
          shoko_relink() {
            local f=$1 id=$2 size i
            shift 2
            size=$(stat -c %s "$f")
            shoko -X POST "$api/File/$id/Rehash?priority=true" > /dev/null || return 1
            for i in $(seq 90); do
              [ "$(shoko "$api/File/$id" | jq -r .Size)" = "$size" ] && break
              [ "$i" -lt 90 ] || return 1
              sleep 10
            done
            sleep 60
            shoko -X POST -H 'Content-Type: application/json' "$api/File/$id/Link" \
              -d "$(jq -cn '{EpisodeIDs: ($ARGS.positional | map(tonumber))}' --args "$@")" > /dev/null || return 1
            sleep 10
            [ "$(shoko "$api/File/$id?include=XRefs" | jq '[.SeriesIDs[]?.EpisodeIDs[]?.ID] | length')" -ge $# ]
          }

          # Left behind if a replace was cut short.
          for lib in "''${libs[@]}"; do
            find "${media}/library/$lib" -name '.*.av1tmp' -delete
          done

          for lib in "''${libs[@]}"; do
            find "${media}/library/$lib" -type f \( -iname '*.mkv' -o -iname '*.mp4' \) -mmin +60 -print0 | sort -z |
            while IFS= read -r -d "" f; do
              [ -z "''${handled[$(stat -c '%n|%s|%Y' "$f")]:-}" ] || continue
              if [ "$(left)" -le 60 ]; then echo "Out of time for this run"; exit 0; fi
              codec=$(probe stream=codec_name "$f" || true)
              case "$codec" in
                av1) note "$f" av1 0 "already AV1"; continue ;;
                "") note "$f" failed 0 "no video stream"; continue ;;
              esac
              links=""
              case "$lib" in
                anime-*)
                  links=$(shoko_links "$f")
                  if [ -z "$links" ]; then echo "not linked in Shoko, left for a later run: $f"; continue; fi
                  ;;
              esac
              ext=''${f##*.}
              out="$work/out.$ext"
              before=$(stat -c %s "$f")

              # At each quality in turn until one passes; too big or the wrong length ends it there, since a lower
              # quality would only be bigger.
              result=kept detail="" short=()
              for q in ${toString qualities}; do
                if ! enc "$q"; then
                  rm -f "$out"
                  if [ "$(left)" -le 60 ]; then echo "Out of time for this run"; exit 0; fi
                  result=failed detail="encode failed at $q"; break
                fi
                after=$(stat -c %s "$out")
                ratio=$(awk -v a="$after" -v b="$before" 'BEGIN { printf "%.2f", a / b }')
                gap=$(( $(duration "$out" || echo 0) - $(duration "$f" || echo 0) ))
                if [ "''${gap#-}" -gt 2 ]; then detail="length differs by ''${gap}s at $q"; break; fi
                if awk -v r="$ratio" 'BEGIN { exit !(r > ${maxRatio}) }'; then detail="only down to $ratio at $q"; break; fi

                if [ "$(left)" -le 60 ]; then rm -f "$out"; echo "Out of time for this run"; exit 0; fi
                read -r vmaf p5 low <<< "$(score)"
                if [ "$(left)" -le 0 ]; then rm -f "$out"; echo "Out of time for this run"; exit 0; fi
                : "''${vmaf:=0}" "''${p5:=0}" "''${low:=0}"
                if awk -v v="$vmaf" -v p="$p5" 'BEGIN { exit !(v >= ${toString minVmaf} && p >= ${toString minP5}) }'; then
                  result=encoded
                  detail="at $q VMAF $vmaf (5th percentile $p5, lowest clip $low), $ratio of $(( before / 1048576 )) MB"
                  break
                fi
                short+=( "at $q VMAF $vmaf (5th percentile $p5, lowest clip $low) at $ratio" )
              done
              # What fell short on VMAF before it stopped.
              if [ "''${#short[@]}" -gt 0 ] && [ "$result" != encoded ]; then
                tried=$(printf '%s; ' "''${short[@]}")
                detail="''${tried%; }''${detail:+; then $detail}"
              fi

              if [ "$result" != encoded ]; then rm -f "$out"; note "$f" "$result" 0 "$detail"; continue; fi
              # Beside the original first (the work folder is on another drive), then over it in one step.
              tmp="$(dirname "$f")/.$(basename "$f").av1tmp"
              cp "$out" "$tmp"
              touch -r "$f" "$tmp"
              mv -f "$tmp" "$f"
              rm -f "$out"
              if [ -n "$links" ]; then
                # shellcheck disable=SC2086 # the file ID and episode IDs, one word each
                if ! shoko_relink "$f" $links; then
                  note "$f" unlinked $(( before - after )) "$detail; Shoko re-link failed: file ''${links%% *} to episodes ''${links#* }"
                  continue
                fi
              fi
              note "$f" encoded $(( before - after )) "$detail"
            done
          done
        '';
      };
    in
    {
      users.users.av1 = {
        isSystemUser = true;
        inherit uid;
        group = "media";
        extraGroups = [ "render" ];
      };

      # Its own key to Shoko's API, the same one lugh's Homepage reads.
      sops.secrets.shoko-api-key.sopsFile = ../../../secrets/nisaba.yaml;

      systemd.services.media-av1 = {
        description = "Re-encode the media library to AV1";
        requires = [ "media-subvolume.service" ];
        after = [ "media-subvolume.service" ];
        unitConfig.RequiresMountsFor = media;
        serviceConfig = {
          Type = "exec";
          User = "av1";
          Group = "media";
          SupplementaryGroups = [ "render" ];
          LoadCredential = "shoko-api-key:${config.sops.secrets.shoko-api-key.path}";
          UMask = "0002";
          StateDirectory = "media-av1";
          StateDirectoryMode = "0755";
          ExecStart = "${encode}/bin/media-av1";
          # It stops itself after ${toString hours} hours; this is only the backstop. The original is only touched once an encode has passed.
          RuntimeMaxSec = "${toString hours}h 15min";
          # Behind everything else for the CPU and disks (the VMAF check is on the CPU).
          Nice = 15;
          IOSchedulingClass = "idle";
        };
      };
      systemd.timers.media-av1 = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "hourly";
      };

      services.prometheus.exporters.node.extraFlags = [
        "--collector.textfile.directory=${state}/metrics"
      ];

      monitor.units = [ "media-av1" ];

      topology.self.services.media-av1 = {
        name = "AV1 encoding";
        info = "The library re-encoded to AV1 on the B50, around the clock";
      };
    };
}
