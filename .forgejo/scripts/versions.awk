# .forgejo/scripts/versions.awk
# Turns one host's `nvd diff` into tab-separated rows for the weekly update's report (flake-update.sh):
#   kind  name  from  to  selected
# kind is change, downgrade, added or removed; selected is * when the host names the package itself (nvd's [U*]).
#
# nvd lists every output of a package ("3.25.0 x2, 3.25.0-doc, 3.25.0-man"), so the same bump reads as a wall of
# text. Here an output that is another one plus a suffix is dropped ("3.25.0-doc" next to "3.25.0"), and of a package
# with several versions only the ones that differ are kept (nss "3.112.5, 3.133 -> 3.112.5, 3.134" is 3.133 -> 3.134).

# Splits a version list into a[1..n], without counts and outputs that only add a suffix to another; returns n.
function clean(s, a,   raw, n, i, j, m, drop) {
	m = 0
	if (s == "" || s == "<none>") return 0
	n = split(s, raw, /, /)
	for (i = 1; i <= n; i++) sub(/ x[0-9]+$/, "", raw[i])
	for (i = 1; i <= n; i++) {
		drop = 0
		for (j = 1; j <= n; j++) {
			if (j == i) continue
			if (raw[j] == raw[i] && j < i) drop = 1
			if (length(raw[j]) < length(raw[i]) && substr(raw[i], 1, length(raw[j])) == raw[j] \
				&& substr(raw[i], length(raw[j]) + 1, 1) ~ /[-_]/) drop = 1
		}
		if (!drop) a[++m] = raw[i]
	}
	return m
}

function join(a, n,   i, s) {
	s = ""
	for (i = 1; i <= n; i++) s = s (i > 1 ? ", " : "") a[i]
	return s
}

/^\[[UDCAR][.*]\]/ {
	tag = substr($1, 2, 1)
	selected = substr($1, 3, 1) == "*" ? "*" : ""
	name = $3
	rest = $0
	sub(/^\[[^]]*\] +#[0-9]+ +[^ ]+ */, "", rest)
	# The system itself, and the NixOS version, which the inputs table already gives as the nixpkgs revision.
	if (name ~ /^nixos-system-/ || name == "nixos") next

	if (tag == "A" || tag == "R") {
		n = clean(rest, v)
		version = join(v, n)
		if (tag == "A") print "added\t" name "\t\t" version "\t" selected
		else print "removed\t" name "\t" version "\t\t" selected
		next
	}

	split("", f); split("", t); split("", fk); split("", tk)
	i = index(rest, " -> ")
	nf = clean(substr(rest, 1, i - 1), f)
	nt = clean(substr(rest, i + 4), t)
	# Only what differs between the two sides, unless that leaves nothing.
	for (x = 1; x <= nf; x++) for (y = 1; y <= nt; y++) if (f[x] == t[y]) { fk[x] = 1; tk[y] = 1 }
	m = 0; for (x = 1; x <= nf; x++) if (!(x in fk)) ff[++m] = f[x]; mf = m
	m = 0; for (y = 1; y <= nt; y++) if (!(y in tk)) tt[++m] = t[y]; mt = m
	from = mf || mt ? join(ff, mf) : join(f, nf)
	to = mf || mt ? join(tt, mt) : join(t, nt)
	split("", ff); split("", tt)
	print (tag == "D" ? "downgrade" : "change") "\t" name "\t" from "\t" to "\t" selected
}
