#!/usr/bin/env bash
# Tags a new release. Pushing the tag runs .github/workflows/release.yml, which builds the app
# and creates the GitHub release with the tag message as its notes.
#
# Usage: scripts/release.sh [patch|minor|major] [-m "release note"] [--dry-run] [--yes]
#   patch (default) 1.0.0 -> 1.0.1, minor -> 1.1.0, major -> 2.0.0
#   -m       release note; one line per bullet is fine. Default: commit subjects since the last tag.
#   --dry-run  show the version and notes, change nothing
#   --yes      don't ask for confirmation
set -euo pipefail
cd "$(dirname "$0")/.."

BUMP=patch NOTE="" DRY=0 YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    patch|minor|major) BUMP="$1" ;;
    -m) shift; NOTE="${1:?-m needs a note}" ;;
    --dry-run) DRY=1 ;;
    --yes|-y) YES=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done

REMOTE=origin BRANCH=main
die() { echo "error: $*" >&2; exit 1; }

# Releases come from an up-to-date, clean main so the tag matches what's on GitHub.
[ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || die "switch to $BRANCH first"
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "commit or stash your changes first"
git fetch --quiet --tags "$REMOTE" "$BRANCH"
[ "$(git rev-parse HEAD)" = "$(git rev-parse "$REMOTE/$BRANCH")" ] || die "$BRANCH differs from $REMOTE/$BRANCH; pull or push first"

# Current version = highest vX.Y.Z tag (local and fetched remote tags).
CURRENT="$(git tag -l 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
IFS=. read -r MAJ MIN PAT <<<"${CURRENT:-v0.0.0}"
MAJ="${MAJ#v}"
case "$BUMP" in
  major) MAJ=$((MAJ + 1)); MIN=0; PAT=0 ;;
  minor) MIN=$((MIN + 1)); PAT=0 ;;
  patch) PAT=$((PAT + 1)) ;;
esac
NEXT="v$MAJ.$MIN.$PAT"
git rev-parse -q --verify "refs/tags/$NEXT" >/dev/null && die "tag $NEXT already exists"

RANGE="${CURRENT:+$CURRENT..}HEAD"
[ -n "$(git rev-list "$RANGE")" ] || die "no commits since $CURRENT"
if [ -z "$NOTE" ]; then
  NOTE="$(git log --no-merges --reverse --pretty='- %s' "$RANGE")"
fi
[ -n "$CURRENT" ] && CHANGELOG="https://github.com/NhatDung/rn-devtools/compare/$CURRENT...$NEXT" || CHANGELOG=""
MESSAGE="RN DevTools $NEXT

$NOTE${CHANGELOG:+

Full changelog: $CHANGELOG}"

echo "Current: ${CURRENT:-none}  ->  Next: $NEXT ($BUMP)"
echo "----- release notes -----"
echo "$MESSAGE"
echo "-------------------------"
[ "$DRY" = 1 ] && { echo "Dry run: nothing changed."; exit 0; }

if [ "$YES" != 1 ]; then
  read -r -p "Create and push tag $NEXT? [y/N] " ok
  [ "$ok" = y ] || [ "$ok" = Y ] || die "aborted"
fi

git tag -a "$NEXT" -m "$MESSAGE"
git push "$REMOTE" "$NEXT"
echo "Pushed $NEXT. GitHub Actions is building the release:"
echo "  https://github.com/NhatDung/rn-devtools/actions/workflows/release.yml"
