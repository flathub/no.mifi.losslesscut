#!/usr/bin/env bash
# Needs mikefarah yq v4 (preinstalled on GitHub runners), not the Python yq,
# plus python3 with aiohttp and pyyaml for flatpak-node-generator.
#
# Completes a bot PR that bumped the LosslessCut source archive: the external
# data checker only changes the archive URL and hash, so generated-sources.json
# (the offline Yarn/Electron sources) would be stale. This regenerates it from
# the yarn.lock of the new release and pushes the result to the PR branch.
#
# Usage: ./complete-update.sh [--check]
#   --check  Regenerate for the currently pinned release and fail if the result
#            differs from the committed file. Never commits or pushes. Use it to
#            prove that the generator invocation reproduces generated-sources.json.
# Env:
#   GENERATOR_REPO, GENERATOR_SHA  flatpak-builder-tools checkout to use (required)
#   GENERATOR_ARGS                 extra flatpak-node-generator arguments
#   BASE_REF                       if set (PR base branch), do nothing unless the
#                                  source archive differs from origin/$BASE_REF
#   FORCE=1                        regenerate even if the archive is unchanged
set -euo pipefail

: "${GENERATOR_REPO:?}"
: "${GENERATOR_SHA:?}"
GENERATOR_ARGS="${GENERATOR_ARGS:-}"
MANIFEST="${MANIFEST:-no.mifi.losslesscut.yaml}"
OUTPUT="${OUTPUT:-generated-sources.json}"
CHECK=0
[[ "${1:-}" == "--check" ]] && CHECK=1
ROOT="$(pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SRC_SEL='.modules[] | select(.name == "lossless-cut") | .sources[] | select(tag == "!!map") | select(.type == "archive")'

# 1. The release the manifest pins
URL="$(yq "$SRC_SEL | .url" "$MANIFEST")"
SHA512="$(yq "$SRC_SEL | .sha512" "$MANIFEST")"
[[ "$URL" =~ ^https://github\.com/mifi/lossless-cut/archive/v?([0-9]+(\.[0-9]+)+)\.tar\.gz$ ]] \
  || { echo "Cannot read the LosslessCut release from url '${URL}' in $MANIFEST" >&2; exit 1; }
VERSION="${BASH_REMATCH[1]}"
[[ "$SHA512" =~ ^[0-9a-f]{128}$ ]] || { echo "Cannot read sha512 from $MANIFEST" >&2; exit 1; }

# 2. Skip PRs that do not touch the LosslessCut release (libvips, ffmpeg bumps)
if [[ $CHECK -eq 0 && "${FORCE:-}" != 1 && -n "${BASE_REF:-}" ]]; then
  git fetch --quiet --depth=1 origin "$BASE_REF"
  BASE_URL="$(git show "FETCH_HEAD:$MANIFEST" | yq "$SRC_SEL | .url")"
  if [[ "$URL" == "$BASE_URL" ]]; then
    echo "LosslessCut release unchanged (${VERSION}), nothing to regenerate"
    exit 0
  fi
fi
echo "Generating sources for LosslessCut ${VERSION}"

# 3. Fetch the release exactly as the manifest does, and verify the hash
curl -fsSL --retry 3 -o "$WORK/src.tar.gz" "$URL"
echo "${SHA512}  $WORK/src.tar.gz" | sha512sum --check --status \
  || { echo "sha512 of ${URL} does not match the manifest" >&2; exit 1; }
mkdir "$WORK/src"
tar -xzf "$WORK/src.tar.gz" -C "$WORK/src" --strip-components=1
[[ -f "$WORK/src/yarn.lock" ]] || { echo "No yarn.lock in release ${VERSION}" >&2; exit 1; }

# 4. Generator at the pinned commit
git clone --quiet "$GENERATOR_REPO" "$WORK/generator"
git -C "$WORK/generator" checkout --quiet "$GENERATOR_SHA"
python3 -m pip install --quiet aiohttp pyyaml

# 5. Generate the offline sources (run in the source dir: the generator reads .yarnrc.yml next to the lockfile)
# shellcheck disable=SC2086
(cd "$WORK/src" && PYTHONPATH="$WORK/generator/node" python3 -m flatpak_node_generator \
  $GENERATOR_ARGS yarn yarn.lock -o "$WORK/generated-sources.json")
[[ -s "$WORK/generated-sources.json" ]] || { echo "Generator produced no output" >&2; exit 1; }
cp "$WORK/generated-sources.json" "$ROOT/$OUTPUT"

if [[ $CHECK -eq 1 ]]; then
  if git diff --quiet -- "$OUTPUT"; then
    echo "OK: $OUTPUT is reproduced exactly for LosslessCut ${VERSION}"
    exit 0
  fi
  git --no-pager diff --stat -- "$OUTPUT"
  echo "FAIL: regenerating $OUTPUT for LosslessCut ${VERSION} changes it" >&2
  exit 1
fi

# 6. Commit and push to the PR branch
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add "$OUTPUT"
if git diff --cached --quiet; then
  echo "Nothing to commit"
  exit 0
fi
git commit -m "Regenerate sources for LosslessCut ${VERSION}"
git push origin "HEAD:$(git rev-parse --abbrev-ref HEAD)"
