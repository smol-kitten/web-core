#!/usr/bin/env bash
# Does prep_base (PHP compiled from source, about 25 minutes per Ubuntu version) need a new build?
#
# Everything that decides its content goes into one key: Dockerfile_prep_base, the PHP version and
# checksum, the extension versions, and the digest of the Ubuntu base image. The key is a label on
# the published image (webcore.prep.key). Same key = the published image is what a build would
# produce again, so the build is skipped.
# Not in the key: updates of the Ubuntu -dev packages between two monthly base images. PHP links
# these libraries dynamically, and the runtime images get their updates every day.
#
# Usage: prep-base-inputs.sh             (needs a registry login and docker buildx)
#   VERSION          Ubuntu version                                            (required)
#   REPO             for example ghcr.io/smol-kitten                           (required)
#   PHP_VERSION, PHP_SHA256                                                    (required)
#   IMAGICK_VERSION, SSH2_VERSION, REDIS_VERSION, MEMCACHED_VERSION
#                    empty = could not be resolved: keep the published image; an error when there
#                    is none, or with FORCE
#   FORCE            "true" = build, whatever the key says                     (default false)
# Output: key=, base_digest= and build=true|false in $GITHUB_OUTPUT.
#
# Tests: .github/scripts/test-prep-base-inputs.sh
set -euo pipefail

: "${VERSION:?}" "${REPO:?}" "${PHP_VERSION:?}" "${PHP_SHA256:?}"
missing=""
for v in IMAGICK_VERSION SSH2_VERSION REDIS_VERSION MEMCACHED_VERSION; do
  [ -n "${!v:-}" ] || missing="$missing $v"
done
dockerfile="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../Dockerfile_prep_base"

# Without the base digest there is no key and nothing to pin the build to: stop.
base_digest=$(docker buildx imagetools inspect "$REPO/ubuntu-base:$VERSION" --format '{{.Manifest.Digest}}')
[[ $base_digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::ubuntu-base:$VERSION has no readable digest"; exit 1; }

key=$({
  sha256sum < "$dockerfile"
  printf '%s\n' "base=$base_digest" "php=$PHP_VERSION" "php_sha256=$PHP_SHA256" \
    "imagick=${IMAGICK_VERSION:-}" "ssh2=${SSH2_VERSION:-}" "redis=${REDIS_VERSION:-}" "memcached=${MEMCACHED_VERSION:-}"
} | sha256sum | cut -d' ' -f1)

# An image that cannot be read, or has no label, counts as different: build.
published=$(docker buildx imagetools inspect "$REPO/prep_base:$VERSION" --format '{{json .Image}}' 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
if "config" not in d:      # index: one entry per platform
    d = d.get("linux/amd64") or next(iter(d.values()))
print(((d.get("config") or {}).get("Labels") or {}).get("webcore.prep.key") or "")
' 2>/dev/null) || published=""

if [ -n "$missing" ]; then
  if [ "${FORCE:-false}" = "true" ] || [ -z "$published" ]; then
    echo "::error::prep_base:$VERSION must be built, but these versions are unknown:$missing"; exit 1
  fi
  echo "::warning::prep_base:$VERSION: versions unknown:$missing; keeping the published image"
  build=false why="extension versions unknown, published image kept"
elif [ "${FORCE:-false}" = "true" ]; then build=true why="forced"
elif [ "$published" = "$key" ]; then build=false why="inputs unchanged"
else build=true why="published key is ${published:-missing}"; fi

echo "prep_base:$VERSION key $key: build=$build ($why)"
{ echo "key=$key"; echo "base_digest=$base_digest"; echo "build=$build"; } >> "${GITHUB_OUTPUT:-/dev/null}"
echo "- \`prep_base:$VERSION\`: build=$build ($why)" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
