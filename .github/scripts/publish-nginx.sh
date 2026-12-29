#!/usr/bin/env bash
# Build, check and publish all nginx tags of one Ubuntu version (docker-bake.hcl).
#
#   1. Build every tag in one go, so all of them share the layers of the core image, and push the
#      images by digest only. No tag points at them yet.
#   2. Check each pushed image (verify-nginx-tag.sh).
#   3. Only when all are good: point the tags at them. This copies nothing, it writes one small
#      manifest per tag. If anything failed before, every tag keeps its previous image.
#
# Environment: VERSION, REPO (for example ghcr.io/smol-kitten), UBUNTU_IMAGE, BUILDER_IMAGE,
#   BASE_DIGEST, BUILDER_DIGEST (labels), BUILD_ID; optional WANT_PHP. Needs a buildx builder with
#   the docker-container driver (setup-buildx-action; name it in BUILDX_BUILDER, because runners on
#   one machine can share the current builder), a registry login, and python3.
set -euo pipefail

: "${VERSION:?}" "${REPO:?}" "${UBUNTU_IMAGE:?}" "${BUILDER_IMAGE:?}" "${BASE_DIGEST:?}" "${BUILDER_DIGEST:?}" "${BUILD_ID:?}"
export VERSION REPO UBUNTU_IMAGE BUILDER_IMAGE BASE_DIGEST BUILDER_DIGEST BUILD_ID
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."

tmp=$(mktemp -d)
pulled=()
cleanup() {
  # Do not leave the pulled images in the runner's image store.
  [ ${#pulled[@]} -eq 0 ] || docker rmi "${pulled[@]}" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

build() { # extra bake arguments
  docker buildx bake -f docker-bake.hcl --pull --progress plain --metadata-file "$tmp/meta.json" \
    --set '*.tags=' \
    --set "*.output=type=image,name=$REPO/nginx,push-by-digest=true,name-canonical=true,push=true" "$@"
}

# No cache: a cached apt layer would miss today's updates. The second try, after a network error
# for example, continues from the steps that the first try finished minutes ago.
build --no-cache || { echo "::warning::nginx $VERSION: build failed, second try"; build; }

python3 - "$tmp/meta.json" > "$tmp/digests" <<'PY'
import json, sys
for name, m in sorted(json.load(open(sys.argv[1])).items()):
    if isinstance(m, dict) and "containerimage.digest" in m:
        print(name, m["containerimage.digest"])
PY
want=$(docker buildx bake -f docker-bake.hcl --print 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["target"]))')
[ "$(wc -l < "$tmp/digests")" = "$want" ] || { echo "::error::expected $want images, got: $(cat "$tmp/digests")"; exit 1; }

while read -r variant digest; do
  docker pull -q "$REPO/nginx@$digest"
  pulled+=("$REPO/nginx@$digest")
  bash "$here/verify-nginx-tag.sh" "$REPO/nginx@$digest" "$variant" "${WANT_PHP:-}" </dev/null
done < "$tmp/digests"

while read -r variant digest; do
  tag="$REPO/nginx:$VERSION"
  [ "$variant" = core ] || tag="$tag-$variant"
  docker buildx imagetools create --tag "$tag" "$REPO/nginx@$digest" </dev/null
  echo "published $tag"
done < "$tmp/digests"
