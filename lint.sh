#!/usr/bin/env bash
# Runs flatpak-builder-lint on the manifest and, if it exists, the build dir.
# Never fails: findings are reported as warnings (GitHub Actions annotations
# when run there). Needs jq and the org.flatpak.Builder Flatpak.
# Usage: ./lint.sh [manifest] [build-dir]
# LINT_CMD overrides the linter command (default: via flatpak run).
set -uo pipefail

MANIFEST="${1:-no.mifi.losslesscut.yaml}"
BUILDDIR="${2:-build-dir}"
LINT_CMD="${LINT_CMD:-flatpak run --command=flatpak-builder-lint org.flatpak.Builder}"

# Findings that cannot be satisfied outside Flathub's pipeline. The linter wants
# screenshot URLs under https://dl.flathub.org/media, which Flathub's publish
# step rewrites; a local or CI build keeps the upstream URL.
IGNORE='["appstream-external-screenshot-url"]'

warn() {
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    echo "::warning title=flatpak-builder-lint::$1"
  else
    echo "warning: $1"
  fi
}

lint() {
  local kind="$1" target="$2" out
  # shellcheck disable=SC2086
  out="$($LINT_CMD "$kind" "$target" 2>&1)"
  [[ -z "$out" ]] && { echo "lint $kind: no findings"; return; }
  if ! jq -e . >/dev/null 2>&1 <<<"$out"; then
    warn "lint $kind did not produce JSON: ${out//$'\n'/ }"
    return
  fi
  local msgs
  msgs="$(jq -r --argjson ignore "$IGNORE" \
    '((.errors // []) + (.warnings // []))[] | select(. as $c | $ignore | index($c) | not)' <<<"$out")"
  if [[ -z "$msgs" ]]; then
    echo "lint $kind: no findings (ignored: $(jq -r --argjson i "$IGNORE" '$i | join(", ")' <<<null))"
    return
  fi
  while IFS= read -r code; do
    warn "lint $kind: $(jq -r --arg c "$code" '(.info // [])[] | select(startswith($c + ":"))' <<<"$out" | head -n1 | grep . || echo "$code")"
  done <<<"$msgs"
}

lint manifest "$MANIFEST"
if [[ -d "$BUILDDIR" ]]; then
  lint builddir "$BUILDDIR"
else
  echo "lint builddir: skipped, no $BUILDDIR"
fi
exit 0
