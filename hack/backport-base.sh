#!/usr/bin/env bash
#
# Bring the UBI9 base and the staleness gate to a release branch.
#
# The release branches publish :4.18 .. :4.23, and they were all still
# building on quay.io/openshift/origin-must-gather:latest. Fixing only main
# would have left every version-tagged image on a base last rebuilt in
# February, which is the thing that prompted this work.
#
# A release branch pins oc to its own minor rather than tracking stable, so
# the 4.18 image ships an oc 4.18 client. That is the whole point of having
# the branch. If stable-X.Y is not on mirror.openshift.com yet (unreleased
# minors), the pin is left as stable with a comment -- same as release-4.23.
#
#   hack/backport-base.sh release-4.18 release-4.19 ...
#   hack/backport-base.sh --all
#   hack/backport-base.sh --onto-head release-4.18
#
# Run from a clean tree on main. Each branch is reset and cleaned first:
# leftovers from the previous branch leaking into the next one is a mistake
# this repo has already made once.
#
# --onto-head skips the reset to origin/<branch> and applies onto the current
# tip of that branch. Used by hack/sync-upstream.sh after backport.sh so the
# just-refreshed tree is not wiped.

set -eu -o pipefail

cd "$(git rev-parse --show-toplevel)"

SOURCE_REF=main

ONTO_HEAD=0
branches=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--onto-head)
		ONTO_HEAD=1
		shift
		;;
	--all)
		mapfile -t branches < <(git for-each-ref --format='%(refname:short)' 'refs/heads/release-*' | sort -V)
		shift
		;;
	*)
		branches+=("$1")
		shift
		;;
	esac
done

if [[ ${#branches[@]} -eq 0 ]]; then
	echo "usage: ${BASH_SOURCE[0]##*/} [--onto-head] [--all | release-4.18 ...]" >&2
	exit 2
fi

if [[ -n "$(git status --porcelain)" ]]; then
	echo "working tree is dirty; commit or stash first" >&2
	exit 1
fi

start_branch="$(git rev-parse --abbrev-ref HEAD)"
staging="$(mktemp -d)"
trap 'rm -rf "${staging}"; git checkout -q "${start_branch}" 2>/dev/null || true' EXIT

# Take the files to port from the source ref rather than the worktree, so the
# script does not depend on which branch happens to be checked out.
# backport_base_edits.py is staged too: the release branch does not have it,
# so it has to be run from here rather than from the checked-out tree.
for f in Dockerfile.base Dockerfile.overlay hack/check-base.sh \
	tests/check_base.bats hack/backport_base_edits.py; do
	mkdir -p "${staging}/$(dirname "$f")"
	git show "${SOURCE_REF}:$f" >"${staging}/$f"
done

oc_client_available() {
	# stable-4.18 and friends are real paths on mirror.openshift.com; a bare
	# "4.18" is a 404. Unreleased minors (5.1+, 4.23 for a while) 404 too.
	local pin="$1"
	local url="https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/${pin}/openshift-client-linux.tar.gz"
	local code
	code="$(curl -sS -o /dev/null -w '%{http_code}' --head --retry 2 "${url}" || true)"
	[[ "${code}" == "200" ]]
}

for branch in "${branches[@]}"; do
	version="${branch#release-}"
	oc_pin="stable-${version}"
	if oc_client_available "${oc_pin}"; then
		echo "=== ${branch} (oc pinned to ${oc_pin})"
		use_stable_fallback=0
	else
		echo "=== ${branch} (${oc_pin} not on mirror yet; tracking stable)"
		use_stable_fallback=1
	fi

	git checkout -q "${branch}"
	if [[ "${ONTO_HEAD}" -eq 0 ]]; then
		git reset -q --hard "origin/${branch}"
		git clean -qfd
	fi

	cp "${staging}/hack/check-base.sh" hack/check-base.sh
	chmod +x hack/check-base.sh
	cp "${staging}/tests/check_base.bats" tests/check_base.bats
	cp "${staging}/Dockerfile.overlay" Dockerfile.overlay

	if [[ "${use_stable_fallback}" -eq 0 ]]; then
		sed "s/^ARG OC_VERSION=stable$/ARG OC_VERSION=${oc_pin}/" \
			"${staging}/Dockerfile.base" >Dockerfile.base
		grep -q "^ARG OC_VERSION=${oc_pin}$" Dockerfile.base
		oc_commit_line="oc is pinned to ${oc_pin} rather than tracking stable, so
		the ${version} image ships a ${version} client to match the
		collection scripts on this branch."
	else
		# Same situation release-4.23 hit: pin path 404s until the minor
		# publishes clients. Keep tracking stable and say why.
		sed "/^# stable tracks the current oc release/c\\
# The other release branches pin oc to their own minor. ${version} has no client on\\
# mirror.openshift.com yet -- ${oc_pin}, latest-${version} and candidate-${version} are\\
# all 404 -- so this tracks stable until one is published, at which point this\\
# becomes ARG OC_VERSION=${oc_pin} like the rest." \
			"${staging}/Dockerfile.base" >Dockerfile.base
		grep -q "^ARG OC_VERSION=stable$" Dockerfile.base
		oc_commit_line="${oc_pin} is not on mirror.openshift.com yet, so oc
		tracks stable until a ${version} client is published -- same as
		release-4.23 did before its pin existed."
	fi

	python3 "${staging}/hack/backport_base_edits.py" "${version}"

	git add -A Dockerfile.base Dockerfile.overlay hack/check-base.sh \
		tests/check_base.bats Makefile .github/workflows/ci.yml
	git commit -q -F - <<-EOF
		Stop building ${version} on a stale base; build a current one from UBI9

		This image adds only shell scripts, so every CVE a scan reports
		against it comes from its base -- and :${version} was still being
		published on quay.io/openshift/origin-must-gather:latest, last
		rebuilt in February. All of that staleness showed up as though it
		were ours.

		There is no fresher public must-gather image to use instead;
		latest is the newest tag it publishes. Dockerfile.base builds one
		from registry.access.redhat.com/ubi9/ubi-minimal, which Red Hat
		rebuilds continuously and which needs no pull credentials.

		${oc_commit_line}

		Dockerfile.overlay's BASE loses its default, so a build that does
		not say what it is layering onto fails instead of quietly picking
		something months old, and hack/check-base.sh fails past 60 days
		with CI running it before publishing.

		Co-Authored-By: Claude Opus 5 <noreply@anthropic.com>
	EOF

	echo "    committed $(git rev-parse --short HEAD)"
done

echo
echo "done. Review with: git log --oneline ${branches[0]} -1"
echo "Push with:        git push origin ${branches[*]}"
