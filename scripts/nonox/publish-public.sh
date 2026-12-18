#!/usr/bin/env bash
# Releases the private repo (levelpartner/nonox-cloud) to the public repo
# (levelpartner/nonox) as ONE squashed commit + tag. The only way code
# reaches the public repo. See private/REPO-RULES.md.
#
# Usage: scripts/nonox/publish-public.sh [--reset-history] v0.2.0 "Short release summary"
#        scripts/nonox/publish-public.sh --dry-run <dir>
# --dry-run writes the public tree to <dir> (which must not exist) after every
# check, from the current HEAD on any branch, and pushes nothing.
# --reset-history replaces the public history with this one commit and deletes
# every other tag (force push). Irreversible: breaks existing clones.
set -euo pipefail
reset=0; [ "${1:-}" = "--reset-history" ] && { reset=1; shift; }
dry=""; [ "${1:-}" = "--dry-run" ] && { dry="${2:?--dry-run needs a target dir}"; [ ! -e "$dry" ] || { echo "✖ $dry exists"; exit 1; }; set -- dry-run; }
version="${1:?version, e.g. v0.2.0}"; summary="${2:-Release $version}"
PUBLIC_REPO="${PUBLIC_REPO:-https://github.com/levelpartner/nonox.git}"
root="$(git rev-parse --show-toplevel)"; cd "$root"

if [ -z "$dry" ]; then
  [ -z "$(git status --porcelain)" ] || { echo "✖ working tree not clean"; exit 1; }
  [ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || { echo "✖ publish from main only"; exit 1; }
fi
src_sha="$(git rev-parse --short HEAD)"

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/export"
git archive HEAD | tar -x -C "$work/export"
rsync -a --delete --exclude-from=.publicignore "$work/export/" "$work/clean/"

# No sponsor or funding links in a release: strip "funding" from every
# package.json and lockfile, then fail if one is left.
find "$work/clean" -name node_modules -prune -o \( -name package.json -o -name package-lock.json \) -print | while read -r f; do
  node -e 'const fs=require("fs");const f=process.argv[1];const j=JSON.parse(fs.readFileSync(f,"utf8"));const strip=(o)=>{if(o&&typeof o==="object"){delete o.funding;Object.values(o).forEach(strip)}};strip(j);fs.writeFileSync(f,JSON.stringify(j,null,2)+"\n")' "$f"
done
if grep -rIl --include=package.json --include=package-lock.json '"funding"' "$work/clean" >/dev/null; then echo "✖ funding field left in a package file"; exit 1; fi

scripts/nonox/check-public-safe.sh "$work/clean" "private/publish-denylist.txt"
# Outside hosts, emails, GitHub owners and real-looking org numbers (private/third-party-allowlist.txt).
node private/scripts/third-party-scan.mjs --no-repo "$work/clean" > "$work/scan.txt" || { tail -40 "$work/scan.txt"; echo "✖ third-party scan failed"; exit 1; }
if [ -n "$dry" ]; then cp -R "$work/clean" "$dry"; echo "✓ dry run: public tree in $dry (nothing pushed)"; exit 0; fi

git clone -q "$PUBLIC_REPO" "$work/public"
if [ "$reset" = 1 ]; then
  old_tags="$(git -C "$work/public" tag)"
  git -C "$work/public" checkout -q --orphan fresh
  git -C "$work/public" tag -d $old_tags >/dev/null 2>&1 || true
fi
if git -C "$work/public" rev-parse -q --verify "refs/tags/$version" >/dev/null; then echo "✖ tag $version already exists in public"; exit 1; fi
find "$work/public" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
rsync -a "$work/clean/" "$work/public/"
cd "$work/public"
git add -A
if git diff --cached --quiet; then echo "nothing changed since the last release"; exit 0; fi
git -c user.name="NoNox release" -c user.email="noreply@github.com" commit -q -m "$version: $summary" -m "Released from the private development repository at $src_sha."
git tag -a "$version" -m "$version: $summary"
if [ "$reset" = 1 ]; then
  git push -q --force origin HEAD:main "$version"
  for t in $old_tags; do git push -q origin ":refs/tags/$t"; done
else
  git push -q origin HEAD:main "$version"
fi
echo "✓ published $version to $PUBLIC_REPO"
