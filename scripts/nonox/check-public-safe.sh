#!/usr/bin/env bash
# Fails if a tree contains material that must not be public:
#   - imports from private/ in public code
#   - lines matching private/publish-denylist.txt (client names, internal addresses, account IDs)
#   - obvious secrets (gitleaks when installed, otherwise a pattern scan)
# Usage: scripts/nonox/check-public-safe.sh <dir> [denylist]
set -euo pipefail
dir="${1:?dir}"; deny="${2:-}"
fail=0

if grep -rIlE "(from|require\()\s*['\"](@/)?\.{0,2}/?private/" "$dir" --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' 2>/dev/null | grep -v '^.*/private/' ; then
  echo "✖ public code imports from private/"; fail=1
fi

if [ -n "$deny" ] && [ -s "$deny" ]; then
  if grep -rIniE -f <(grep -vE '^\s*(#|$)' "$deny") "$dir" 2>/dev/null | head -20; then
    echo "✖ denylisted text found (see $deny)"; fail=1
  fi
fi

if command -v gitleaks >/dev/null; then
  gitleaks dir "$dir" --no-banner --redact -v -c "$(dirname "$0")/gitleaks.toml" || { echo "✖ gitleaks found secrets"; fail=1; }
else
  # Fallback: high-signal patterns only (test fixtures in upstream use obvious fakes).
  if grep -rIlE "(sk_live_[0-9A-Za-z]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----[\r\n]*[A-Za-z0-9+/]{40}|xox[baprs]-[0-9A-Za-z-]{20,}|ghp_[0-9A-Za-z]{36}|re_[0-9A-Za-z]{20,}_[0-9A-Za-z]{10,}|postgres(ql)?://[^:@/\s]+:[^@\s{}<>$]{12,}@[a-z0-9.-]+\.(psdb|planetscale|neon|supabase)\.)" "$dir" --exclude-dir=node_modules --exclude-dir=.git 2>/dev/null | head; then
    echo "✖ possible secret found (install gitleaks for a full scan)"; fail=1
  fi
fi

[ "$fail" = 0 ] && echo "✓ public-safe: $dir"
exit "$fail"
