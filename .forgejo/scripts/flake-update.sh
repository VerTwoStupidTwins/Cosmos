#!/usr/bin/env bash
# .forgejo/scripts/flake-update.sh
# The weekly update (.forgejo/workflows/update.yml): updates flake.lock, builds every host before and after, and lists
# what changes on each (nvd). If anything does, it pushes the new lock to the update/flake-lock branch, opens or
# refreshes a pull request, and sends a summary through ntfy. Everything it builds is in the binary cache by then, so
# merging and rebuilding mostly downloads.
#
# The pull request says what changes, not only how much: which hosts need a reboot (a new kernel or kernel modules)
# and why, each input's old and new revision with a link to the commits between, one table of version changes with
# the hosts each happens on (versions.awk reads nvd's lists), the units a switch restarts on each host, and nvd's own
# lists folded at the end. Six folded nvd lists and a count were all it gave before, and the NVIDIA driver bump that
# left kuebiko's driver and libraries apart after a switch (2026-12-13) was a line in one of them.
#
# Each phase is its own workflow step (the first argument), so the Actions page shows where a run is and how long each
# part took. Inside the build steps every host says up front how much it has to build and download, its build log is
# folded under its name, and a line marks when it's done. A run that ran for hours with one step and silent builds
# (2026-12-13) gave no way to tell how much was left.
#
# Needs the GITHUB_* variables Forgejo Actions sets, and lugh's runner's credentials (modules/features/infrastructure/forgejo.nix): the
# ntfy, GitHub and Forgejo tokens. The branch is pushed with the job's own token (checkout's); the pull request is
# opened with the owner's, since Forgejo won't let a job token open one on a private repo.
set -euo pipefail

branch=update/flake-lock
api="$GITHUB_SERVER_URL/api/v1/repos/$GITHUB_REPOSITORY"
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_NUMBER"
credentials=/run/credentials/forgejo-runner-lugh.service
ntfy_token=$credentials/ntfy-token
# What the steps hand each other: the builds, the input changes, which phase and host is running, and how long each
# phase took.
state="${RUNNER_TEMP:-/tmp}/cosmos-update-$GITHUB_RUN_NUMBER"
mkdir -p "$state"

notify() { # title, message, click URL, tags, priority
	[ -r "$ntfy_token" ] || { echo "no ntfy token; not notifying"; return 0; }
	curl -fsS -o /dev/null -H "authorization: Bearer $(<"$ntfy_token")" -H "title: $1" -H "click: $3" -H "tags: $4" \
		-H "priority: ${5:-default}" --data-binary "$2" http://127.0.0.1:2586/homelab || true
}

# Forgejo's API, printing what went wrong (URL, status, its message) when a call fails.
forgejo() {
	local status
	status=$(curl -sS -o "$state/response" -w '%{http_code}' -H "authorization: token $(<"$credentials/forgejo-token")" -H 'content-type: application/json' "$@") || status=000
	if [ "$status" -ge 400 ] || [ "$status" = 000 ]; then
		echo "Forgejo API: ${*: -1} -> HTTP $status: $(head -c 500 "$state/response")" >&2
		return 1
	fi
	cat "$state/response"
}

duration() { # seconds -> "1h 04m", "12m 40s", "35s"
	local s=$1
	if [ "$s" -ge 3600 ]; then
		printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
	elif [ "$s" -ge 60 ]; then
		printf '%dm %02ds' $((s / 60)) $((s % 60))
	else
		printf '%ds' "$s"
	fi
}
# Elapsed since the run started, for each progress line.
stamp() { printf '[+%s]' "$(duration $(($(date +%s) - $(cat "$state/started"))))"; }
phase() { echo "$*" >"$state/phase"; }
finish_phase() { echo "$1|$(($(date +%s) - $2))" >>"$state/times"; }

hosts() { nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -r '.[]'; }
attr() { echo ".#nixosConfigurations.$1.config.system.build.toplevel"; }

# Builds one host, saying first what it has to do: "[3/8] lugh: 35 to build, 12 to download (230 MiB)". Each host is
# its own workflow step, so a host that fails is the red step with its name on it. The other hosts still build (their
# steps say if: !cancelled()), so one run shows every host that's broken, and the failure notice names them.
build_host() { # before|after, host
	local which=$1 host=$2 i=0 n h plan n_build n_fetch size path t
	mapfile -t list < <(hosts)
	n=${#list[@]}
	for h in "${list[@]}"; do
		i=$((i + 1))
		[ "$h" = "$host" ] && break
	done
	phase "building the $which lock: $host ($i of $n)"
	t=$(date +%s)
	plan=$(nix build --dry-run --no-link "$(attr "$host")" 2>&1 || true)
	n_build=$(sed -n 's/.*these \([0-9]*\) derivations\{0,1\} will be built.*/\1/p' <<<"$plan")
	n_fetch=$(sed -n 's/.*these \([0-9]*\) paths\{0,1\} will be fetched.*/\1/p' <<<"$plan")
	size=$(sed -n 's/.*will be fetched (\([0-9.]* [KMGT]iB\) download.*/\1/p' <<<"$plan")
	if [ -z "$n_build$n_fetch" ]; then
		echo "$(stamp) [$i/$n] $host: already built"
	else
		echo "$(stamp) [$i/$n] $host: ${n_build:-0} to build, ${n_fetch:-0} to download${size:+ ($size)}"
	fi
	# The biggest names first would need sizes Nix doesn't know before building; these are in its own order.
	# sed -n, not head: head stops reading after 40 lines, the sed before it dies of SIGPIPE, and with pipefail
	# that ended the whole run (2026-12-20, on the first host with more than a screenful to build).
	if [ -n "$n_build" ]; then
		echo "To build:"
		grep -E '^\s+/nix/store/.*\.drv$' <<<"$plan" | sed 's|.*/nix/store/[a-z0-9]*-|  |; s|\.drv$||' | sed -n 1,40p
	fi
	echo "::group::$host: build log"
	if ! path=$(nix build --no-link --print-out-paths --print-build-logs "$(attr "$host")"); then
		echo "::endgroup::"
		echo "$host" >>"$state/failed-$which"
		finish_phase "Build the $which lock" "$t"
		echo "$(stamp) [$i/$n] $host failed after $(duration $(($(date +%s) - t))); its build log is folded above." >&2
		exit 1
	fi
	echo "::endgroup::"
	echo "$path" >"$state/$which-$host"
	finish_phase "Build the $which lock" "$t"
	echo "$(stamp) [$i/$n] $host done in $(duration $(($(date +%s) - t)))"
}

# The top-level inputs that moved, as table rows: old and new revision with their dates, and a link to the commits in
# between where the forge has one. Nested inputs (determinate/nix…) follow their parent and are left out.
input_rows() { # old lock, new lock
	jq -nr --slurpfile old "$1" --slurpfile new "$2" '
		def short: if .rev then .rev[0:7] elif .url then (.url | sub("^[a-z+]+://[^/]+/(f/pinned/)?"; "") | sub("/[^/]*$"; "")) else "?" end;
		def day: if .lastModified then (.lastModified | strftime("%Y-%m-%d")) else "" end;
		def locked($lock; $name): $lock.nodes[$lock.nodes[$lock.root].inputs[$name] // ""].locked // {};
		$old[0] as $o | $new[0] as $n |
		$n.nodes[$n.root].inputs | to_entries[] | select(.value | type == "string") | .key as $name |
		locked($o; $name) as $a | locked($n; $name) as $b |
		select($a.narHash != $b.narHash) |
		"| \($name) | \($a | short) (\($a | day)) | \($b | short) (\($b | day)) | " +
		(if $b.type == "github" and $a.rev then "[commits](https://github.com/\($b.owner)/\($b.repo)/compare/\($a.rev)...\($b.rev))"
		 elif $b.type == "gitlab" and $a.rev then "[commits](https://gitlab.com/\($b.owner)/\($b.repo)/-/compare/\($a.rev)...\($b.rev))"
		 else "" end) + " |"'
}

# A unit's content with its drop-ins, to tell whether a switch would restart or reload it.
unit_hash() { cat "$1/$2" "$1/$2.d"/*.conf 2>/dev/null | sha256sum | cut -c1-16; }

# The system units a switch from one build to the other starts, stops or restarts (or reloads, for those that ask
# for it): those whose unit file or drop-ins differ. Read from the unit files, so it can't know which are running.
unit_changes() { # before, after -> "restart unit" / "start unit" / "stop unit"
	local b=$1/etc/systemd/system a=$2/etc/systemd/system name
	{ ls "$b"; ls "$a"; } | { grep -E '\.(service|socket|timer|mount|path)$' || true; } | sort -u | while read -r name; do
		if [ ! -e "$b/$name" ]; then
			echo "start $name"
		elif [ ! -e "$a/$name" ]; then
			echo "stop $name"
		elif [ "$(unit_hash "$b" "$name")" != "$(unit_hash "$a" "$name")" ]; then
			echo "restart $name"
		fi
	done
}

# A new kernel or new kernel modules take a reboot: a switch changes the userspace beside the running kernel, which
# is how the NVIDIA libraries on kuebiko came apart from its loaded driver (2026-12-13) until it rebooted.
needs_reboot() { # before, after
	local f
	for f in kernel kernel-modules; do
		if [ "$(readlink -f "$1/$f")" != "$(readlink -f "$2/$f")" ]; then return 0; fi
	done
	return 1
}

# The package table: every change once, with the hosts it happens on ("all" when it's every host that changes), a
# package's parts folded into it when they move together (determinate-nix-cmd, -expr… into determinate-nix), and major
# version jumps marked. Reads "host kind name from to selected" rows.
package_tables() { # number of hosts that change
	sort -t$'\t' -k3,3 -k2,2 -k1,1 | awk -F'\t' -v nhosts="$1" '
		function major(a, b,   x, y) {
			split(a, x, /[.-]/); split(b, y, /[.-]/)
			return a ~ /\./ && x[1] ~ /^[0-9]+$/ && y[1] ~ /^[0-9]+$/ && x[1] + 0 < 1000 && x[1] != y[1]
		}
		{
			key = $2 "\t" $3 "\t" $4 "\t" $5
			if (!(key in hosts)) { order[++n] = key; hosts[key] = $1; count[key] = 1 }
			else { hosts[key] = hosts[key] ", " $1; count[key]++ }
			if ($6 == "*") sel[key] = 1
		}
		END {
			# Fold parts into the package they belong to: same versions, same hosts, name = package + "-…".
			for (i = 1; i <= n; i++) {
				split(order[i], k, "\t")
				for (j = i - 1; j >= 1; j--) {
					if (order[j] in folded) continue
					split(order[j], p, "\t")
					if (index(k[2], p[2] "-") == 1 && k[1] == p[1] && k[3] == p[3] && k[4] == p[4] && hosts[order[i]] == hosts[order[j]]) {
						folded[order[i]] = 1; parts[order[j]]++; break
					}
				}
			}
			for (i = 1; i <= n; i++) {
				key = order[i]
				if (key in folded) continue
				split(key, k, "\t")
				on = count[key] == nhosts && nhosts > 1 ? "all" : hosts[key]
				name = k[2] (parts[key] ? " (+" parts[key] " parts)" : "")
				if (sel[key]) name = "**" name "**"
				if (k[1] == "change" || k[1] == "downgrade") {
					# nvd orders "0-unstable-<commit>" versions by the hash, so those "downgrades" mean nothing.
					note = k[1] == "downgrade" && k[3] !~ /unstable-/ ? "downgrade" : major(k[3], k[4]) ? "major" : ""
					changes = changes "| " name " | " k[3] " | " k[4] " | " note " | " on " |\n"
				} else {
					other = other "| " name " | " k[1] " | " (k[1] == "added" ? k[4] : k[3]) " | " on " |\n"
				}
			}
			if (changes != "") printf "### Version changes\nBold: named in the host config, not only pulled in.\n\n| Package | From | To | | On |\n|---|---|---|---|---|\n%s\n", changes
			if (other != "") printf "### Added and removed\n| Package | | Version | On |\n|---|---|---|---|\n%s\n", other
		}'
}

case "${1:-}" in
check)
	date +%s >"$state/started"
	phase "checking credentials"
	# Before any building: the pull request step needs the token, and a problem with it would only show at the end.
	if [ ! -r "$credentials/forgejo-token" ] || ! forgejo "$api" >/dev/null; then
		echo "The Forgejo token is missing or can't read $GITHUB_REPOSITORY; stopping before building." >&2
		exit 1
	fi
	echo "Hosts: $(hosts | xargs)"
	# Each host is a step of its own in the workflow, written out by hand, so a host added to the flake but not there
	# would never be built or compared. Stop now rather than open a pull request that leaves it out.
	workflow=.forgejo/workflows/update.yml
	for which in before after; do
		missing=$(comm -23 <(hosts | sort) <(sed -n "s/.*flake-update\.sh build $which \([a-z0-9-]*\).*/\1/p" "$workflow" | sort))
		extra=$(comm -13 <(hosts | sort) <(sed -n "s/.*flake-update\.sh build $which \([a-z0-9-]*\).*/\1/p" "$workflow" | sort))
		if [ -n "$missing$extra" ]; then
			echo "$workflow's '$which' steps don't match the flake's hosts.${missing:+ Missing: $(xargs <<<"$missing").}${extra:+ Not a host: $(xargs <<<"$extra").}" >&2
			exit 1
		fi
	done
	echo "Steps: build each host on the current lock, update the inputs, build each host on the updated lock, compare and open the pull request."
	notify "Weekly update started" "Building every host before and after updating the inputs." "$run_url" "hourglass" low
	;;

# One host at a time, each its own step: build before|after <host>.
build) build_host "$2" "$3" ;;

update)
	started=$(date +%s)
	phase "updating the inputs"
	cp flake.lock "$state/flake.lock.before"
	# Without a token GitHub allows 60 API requests an hour per address, and Nix then quietly keeps the old revisions.
	github_token=$credentials/github-token
	if [ -r "$github_token" ]; then
		NIX_CONFIG="access-tokens = github.com=$(<"$github_token")${NIX_CONFIG:+$'\n'$NIX_CONFIG}" nix flake update 2>"$state/inputs"
	else
		nix flake update 2>"$state/inputs"
	fi
	cat "$state/inputs"
	if grep -q "using cached version" "$state/inputs"; then
		echo "Some inputs couldn't be checked (see above), so this update would be incomplete; stopping." >&2
		exit 1
	fi
	finish_phase "Update the inputs" "$started"
	if git diff --quiet flake.lock; then
		echo "No input has moved; nothing to do."
		echo "moved=false" >>"$GITHUB_OUTPUT"
	else
		echo "$(stamp) $(grep -c "Updated input" "$state/inputs") inputs moved."
		echo "moved=true" >>"$GITHUB_OUTPUT"
	fi
	;;

report)
	started=$(date +%s)
	phase "comparing and opening the pull request"
	mapfile -t list < <(hosts)
	# Keep the updated builds from lugh's garbage collection until the pull request is merged (main's CI run keeps
	# them after that), replacing last week's.
	mkdir -p "$HOME/gcroots"
	for host in "${list[@]}"; do nix-store --add-root "$HOME/gcroots/update-$host" --realise "$(<"$state/after-$host")" >/dev/null; done

	# Per host: the nvd report as rows (versions.awk), the units a switch touches, and whether it needs a reboot.
	summary=()
	host_rows=""
	reboots=()
	units=""
	details=""
	: >"$state/packages"
	for host in "${list[@]}"; do
		before=$(<"$state/before-$host")
		after=$(<"$state/after-$host")
		[ "$before" = "$after" ] && continue
		nix run nixpkgs#nvd -- diff "$before" "$after" >"$state/nvd-$host" || true
		awk -f .forgejo/scripts/versions.awk "$state/nvd-$host" >"$state/rows-$host"
		sed "s/^/$host\t/" "$state/rows-$host" >>"$state/packages"
		changed=$(grep -cE '^(change|downgrade)' "$state/rows-$host" || true)
		added=$(grep -c '^added' "$state/rows-$host" || true)
		removed=$(grep -c '^removed' "$state/rows-$host" || true)
		unit_changes "$before" "$after" >"$state/units-$host"
		n_units=$(wc -l <"$state/units-$host")

		reboot=""
		if needs_reboot "$before" "$after"; then
			# What moved the kernel or its modules, from this host's own changes.
			why=$(awk -F'\t' '$2 ~ /^(linux|nvidia|bcachefs|zfs)|kernel/ && $2 !~ /^initrd/ && $1 != "added" && $1 != "removed" { print $2 " " $3 " → " $4 }' "$state/rows-$host" |
				paste -sd ';' | sed 's/;/, /g')
			reboots+=("$host: ${why:-kernel modules changed}")
			reboot="yes"
		fi

		line="$host: $changed changed"
		[ "$added" -gt 0 ] && line+=", $added added"
		[ "$removed" -gt 0 ] && line+=", $removed removed"
		[ -n "$reboot" ] && line+=", reboot"
		summary+=("$line")
		echo "$line"
		host_rows+="| $host | $changed | $added | $removed | $n_units | ${reboot:+**yes**} |"$'\n'
		if [ "$n_units" -gt 0 ]; then
			units+=$'\n'"<details><summary>$host: $n_units units</summary>"$'\n\n'"$(sort "$state/units-$host" | awk '
				$1 != last { if (last != "") print ""; printf "**%s:** ", ($1 == "restart" ? "Restart or reload" : $1 == "start" ? "Start" : "Stop"); last = $1; sep = "" }
				{ printf "%s`%s`", sep, $2; sep = ", " }
				END { print "" }')"$'\n</details>\n'
		fi
		details+=$'\n'"<details><summary>$host</summary>"$'\n\n```\n'"$(cat "$state/nvd-$host")"$'\n```\n</details>\n'
	done

	if [ ${#summary[@]} -eq 0 ]; then
		echo "The lock moved, but no host's system changes; nothing to review."
		finish_phase "Compare and open the pull request" "$started"
		exit 0
	fi

	# The new lock on the update branch (replacing last week's if it wasn't merged).
	date=$(date +%F)
	git config user.name "Cosmos CI"
	git config user.email "ci@git.gatica.one"
	git checkout -B "$branch"
	input_rows "$state/flake.lock.before" flake.lock >"$state/input-rows"
	git commit -q -m "Update flake inputs ($date)" \
		-m "$(awk -F' [|] ' '{ print $1 ": " $2 " -> " $3 }' "$state/input-rows" | sed 's/^| //')" flake.lock
	git push -fq origin "$branch"

	title="Update flake inputs ($date)"
	n_changed=${#summary[@]}
	reboot_text=""
	if [ ${#reboots[@]} -gt 0 ]; then
		reboot_text="### Needs a reboot
A switch alone leaves these on the old kernel with new userspace; use \`boot\` and reboot, or reboot after switching.

$(printf -- '- %s\n' "${reboots[@]}")
"
	fi
	body="Built on lugh: everything below is already in the binary cache, so merging and rebuilding mostly downloads.

| Host | Packages changed | Added | Removed | Units changed | Reboot |
|---|---|---|---|---|---|
$host_rows
$reboot_text
### Inputs
| Input | From | To | |
|---|---|---|---|
$(<"$state/input-rows")

$(package_tables "$n_changed" <"$state/packages")

### Units a switch starts, stops or restarts
Units whose files change, so a switch acts on them if they're running.
$units

### nvd on each host
$details"

	existing=$(forgejo "$api/pulls?state=open&limit=50" | jq -r --arg b "$branch" '.[] | select(.head.ref == $b) | .number' | head -1)
	# The body goes through files, not arguments: with every host changing it outgrew Linux's 128 KiB limit on one
	# argument ("jq: Argument list too long", 2026-12-20). --data-binary keeps its newlines, which -d @file drops.
	printf '%s' "$body" >"$state/body"
	jq -n --arg t "$title" --rawfile b "$state/body" --arg h "$branch" '{title: $t, body: $b, head: $h, base: "main"}' >"$state/payload"
	if [ -n "$existing" ]; then
		pr=$(forgejo -X PATCH --data-binary @"$state/payload" "$api/pulls/$existing" | jq -r .html_url)
	else
		pr=$(forgejo -X POST --data-binary @"$state/payload" "$api/pulls" | jq -r .html_url)
	fi
	echo "Pull request: $pr"
	echo "$pr" >"$state/pr"

	# The phone gets what needs acting on first (reboots), the counts, then the packages the hosts name themselves.
	message=""
	if [ ${#reboots[@]} -gt 0 ]; then
		message+="Reboot after: $(printf '%s\n' "${reboots[@]}" | cut -d: -f1 | paste -sd, | sed 's/,/, /g')"$'\n\n'
	fi
	message+=$(
		IFS=$'\n'
		echo "${summary[*]}"
	)
	headline=$(awk -F'\t' '$6 == "*" && ($2 == "change" || $2 == "downgrade") { print $3 " " $4 " → " $5 }' "$state/packages" | sort -u | sed -n 1,8p)
	[ -n "$headline" ] && message+=$'\n\n'"$headline"
	notify "Updates ready to review" "$message" "$pr" "package"
	finish_phase "Compare and open the pull request" "$started"
	;;

# The last two steps run whatever happened before them.
failed)
	where=$(cat "$state/phase" 2>/dev/null || echo "starting")
	broken=""
	for which in before after; do
		if [ -s "$state/failed-$which" ]; then
			broken+="${broken:+; }$which the update: $(paste -sd, "$state/failed-$which" | sed 's/,/, /g')"
		fi
	done
	if [ -n "$broken" ]; then
		echo "Hosts that failed to build: $broken."
		notify "Weekly update failed" "Failed to build ($broken). Tap for the log." "$run_url" "warning" high
	else
		echo "Stopped while $where."
		notify "Weekly update failed" "Stopped while $where. Tap for the log." "$run_url" "warning" high
	fi
	;;

summary)
	echo "Weekly update, run $GITHUB_RUN_NUMBER"
	if [ -f "$state/started" ]; then
		echo "Total: $(duration $(($(date +%s) - $(<"$state/started"))))"
	fi
	if [ -f "$state/times" ]; then
		# Each host's build adds a line for its lock; one total per phase, in the order they ran.
		awk -F'|' '!($1 in t) { order[++n] = $1 } { t[$1] += $2 } END { for (i = 1; i <= n; i++) print order[i] "|" t[order[i]] }' "$state/times" |
			while IFS='|' read -r name seconds; do printf '  %-36s %s\n' "$name" "$(duration "$seconds")"; done
	fi
	[ -f "$state/inputs" ] && echo "Inputs moved: $(grep -c "Updated input" "$state/inputs" || true)"
	[ -f "$state/pr" ] && echo "Pull request: $(<"$state/pr")"
	rm -rf "$state"
	;;

*)
	echo "usage: $0 check|build before|after <host>|update|report|failed|summary" >&2
	exit 2
	;;
esac
