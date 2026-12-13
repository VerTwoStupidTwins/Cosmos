#!/usr/bin/env bash
# .forgejo/scripts/flake-update.sh
# The weekly update (.forgejo/workflows/update.yml): updates flake.lock, builds every host before and after, and lists
# what changes on each (nvd). If anything does, it pushes the new lock to the update/flake-lock branch, opens or
# refreshes a pull request with the full lists, and sends a summary through ntfy. Everything it builds is in the
# binary cache by then, so merging and rebuilding mostly downloads.
#
# Each phase is its own workflow step (the first argument), so the Actions page shows where a run is and how long each
# part took. Inside the build steps every host says up front how much it has to build and download, its build log is
# folded under its name, and a line marks when it's done. A run that ran for hours with one step and silent builds
# (2026-12-13) gave no way to tell how much was left.
#
# Needs the GITHUB_* variables Forgejo Actions sets, and lugh's runner's credentials (modules/features/forgejo.nix): the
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

# Builds every host, saying for each what it has to do first: "[3/6] lugh: 35 to build, 12 to download (230 MiB)".
build_all() { # before|after
	local which=$1 started i=0 host plan n_build n_fetch size path t
	started=$(date +%s)
	mapfile -t list < <(hosts)
	for host in "${list[@]}"; do
		i=$((i + 1))
		phase "building the $which lock: $host ($i of ${#list[@]})"
		plan=$(nix build --dry-run --no-link "$(attr "$host")" 2>&1 || true)
		n_build=$(sed -n 's/.*these \([0-9]*\) derivations\{0,1\} will be built.*/\1/p' <<<"$plan")
		n_fetch=$(sed -n 's/.*these \([0-9]*\) paths\{0,1\} will be fetched.*/\1/p' <<<"$plan")
		size=$(sed -n 's/.*will be fetched (\([0-9.]* [KMGT]iB\) download.*/\1/p' <<<"$plan")
		if [ -z "$n_build$n_fetch" ]; then
			echo "$(stamp) [$i/${#list[@]}] $host: already built"
		else
			echo "$(stamp) [$i/${#list[@]}] $host: ${n_build:-0} to build, ${n_fetch:-0} to download${size:+ ($size)}"
		fi
		echo "::group::$host: build log"
		# The biggest names first would need sizes Nix doesn't know before building; these are in its own order.
		if [ -n "$n_build" ]; then
			echo "To build:"
			grep -E '^\s+/nix/store/.*\.drv$' <<<"$plan" | sed 's|.*/nix/store/[a-z0-9]*-|  |; s|\.drv$||' | head -40
		fi
		t=$(date +%s)
		path=$(nix build --no-link --print-out-paths --print-build-logs "$(attr "$host")")
		echo "::endgroup::"
		echo "$path" >"$state/$which-$host"
		echo "$(stamp) [$i/${#list[@]}] $host done in $(duration $(($(date +%s) - t)))"
	done
	finish_phase "Build the $which lock" "$started"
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
	echo "Steps: build the current lock, update the inputs, build the updated lock, compare and open the pull request."
	notify "Weekly update started" "Building every host before and after updating the inputs." "$run_url" "hourglass" low
	;;

build-before) build_all before ;;

update)
	started=$(date +%s)
	phase "updating the inputs"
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

build-after) build_all after ;;

report)
	started=$(date +%s)
	phase "comparing and opening the pull request"
	mapfile -t list < <(hosts)
	# Keep the updated builds from lugh's garbage collection until the pull request is merged (main's CI run keeps
	# them after that), replacing last week's.
	mkdir -p "$HOME/gcroots"
	for host in "${list[@]}"; do nix-store --add-root "$HOME/gcroots/update-$host" --realise "$(<"$state/after-$host")" >/dev/null; done

	# Per host: the nvd report, and a count of version changes.
	summary=()
	details=""
	headline=()
	for host in "${list[@]}"; do
		before=$(<"$state/before-$host")
		after=$(<"$state/after-$host")
		[ "$before" = "$after" ] && continue
		nix run nixpkgs#nvd -- diff "$before" "$after" >"$state/nvd-$host" || true
		updates=$(grep -cE '^\[U' "$state/nvd-$host" || true)
		added=$(grep -cE '^\[A' "$state/nvd-$host" || true)
		removed=$(grep -cE '^\[R' "$state/nvd-$host" || true)
		line="$host $updates updates"
		[ "$added" -gt 0 ] && line+=", $added added"
		[ "$removed" -gt 0 ] && line+=", $removed removed"
		summary+=("$line")
		echo "$line"
		# Packages the host names directly ([U*]) make the headline.
		while read -r name version; do headline+=("$name $version"); done < <(
			awk '/^\[U\*\]/ { print $3, $NF }' "$state/nvd-$host"
		)
		details+=$'\n'"<details><summary><b>$line</b></summary>"$'\n\n```\n'"$(cat "$state/nvd-$host")"$'\n```\n</details>\n'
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
	git commit -q -m "Update flake inputs ($date)" -m "$(sed -n 's/^• //p' "$state/inputs")" flake.lock
	git push -fq origin "$branch"

	title="Update flake inputs ($date)"
	body="Built on lugh: everything below is already in the binary cache, so merging and rebuilding mostly downloads.

**$(
		IFS=$'\n'
		echo "${summary[*]}"
	)**

### Inputs
\`\`\`
$(sed -n 's/^• //p' "$state/inputs")
\`\`\`

### What changes on each host
$details"

	existing=$(forgejo "$api/pulls?state=open&limit=50" | jq -r --arg b "$branch" '.[] | select(.head.ref == $b) | .number' | head -1)
	payload=$(jq -n --arg t "$title" --arg b "$body" --arg h "$branch" '{title: $t, body: $b, head: $h, base: "main"}')
	if [ -n "$existing" ]; then
		pr=$(forgejo -X PATCH -d "$payload" "$api/pulls/$existing" | jq -r .html_url)
	else
		pr=$(forgejo -X POST -d "$payload" "$api/pulls" | jq -r .html_url)
	fi
	echo "Pull request: $pr"
	echo "$pr" >"$state/pr"

	message=$(
		IFS=$'\n'
		echo "${summary[*]}"
	)
	if [ ${#headline[@]} -gt 0 ]; then
		message+=$'\n\n'"$(printf '%s\n' "${headline[@]}" | sort -u | head -8)"
	fi
	notify "Updates ready to review" "$message" "$pr" "package"
	finish_phase "Compare and open the pull request" "$started"
	;;

# The last two steps run whatever happened before them.
failed)
	where=$(cat "$state/phase" 2>/dev/null || echo "starting")
	echo "Stopped while $where."
	notify "Weekly update failed" "Stopped while $where. Tap for the log." "$run_url" "warning" high
	;;

summary)
	echo "Weekly update, run $GITHUB_RUN_NUMBER"
	if [ -f "$state/started" ]; then
		echo "Total: $(duration $(($(date +%s) - $(<"$state/started"))))"
	fi
	if [ -f "$state/times" ]; then
		while IFS='|' read -r name seconds; do printf '  %-36s %s\n' "$name" "$(duration "$seconds")"; done <"$state/times"
	fi
	[ -f "$state/inputs" ] && echo "Inputs moved: $(grep -c "Updated input" "$state/inputs" || true)"
	[ -f "$state/pr" ] && echo "Pull request: $(<"$state/pr")"
	rm -rf "$state"
	;;

*)
	echo "usage: $0 check|build-before|update|build-after|report|failed|summary" >&2
	exit 2
	;;
esac
