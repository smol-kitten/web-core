#!/usr/bin/env bash
# Tests for prep-base-inputs.sh with a fake "docker". No network. Run: bash .github/scripts/test-prep-base-inputs.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat > "$work/bin/docker" <<'SHIM'
#!/usr/bin/env bash
# $BASE = digest of ubuntu-base, $LABEL_JSON = image config of prep_base (empty = not readable)
case "$4 $6" in
  *ubuntu-base*) [ -n "$BASE" ] || exit 1; echo "$BASE" ;;
  *prep_base*)   [ -n "$LABEL_JSON" ] || exit 1; echo "$LABEL_JSON" ;;
esac
SHIM
chmod +x "$work/bin/docker"

fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want '$2', got '$3')"; fails=$((fails + 1)); fi; }

A=sha256:$(printf 'a%.0s' {1..64}); B=sha256:$(printf 'b%.0s' {1..64})
run() { # [NAME=value...] -> sets $build and $key
  : > "$work/out"
  env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY=/dev/null VERSION=26.04 REPO=r/o \
    PHP_VERSION=8.4.1 PHP_SHA256=x IMAGICK_VERSION=1 SSH2_VERSION=1 REDIS_VERSION=1 MEMCACHED_VERSION=1 \
    BASE="$A" LABEL_JSON="${json:-}" "$@" bash "$here/prep-base-inputs.sh" >/dev/null 2>&1 || { build=error key=""; return 0; }
  build=$(sed -n 's/^build=//p' "$work/out"); key=$(sed -n 's/^key=//p' "$work/out")
}
label() { echo "{\"config\":{\"Labels\":{\"webcore.prep.key\":\"$1\"}}}"; }

json=""; run; first=$key
check "image not readable: build" true "$build"
json='{"config":{"Labels":{}}}'; run
check "image without the label: build" true "$build"
json=$(label "$first"); run
check "same inputs: skip" false "$build"
json="{\"linux/amd64\":$(label "$first")}"; run
check "same inputs, image index: skip" false "$build"
json=$(label "$first")
for change in PHP_VERSION=8.4.2 PHP_SHA256=y IMAGICK_VERSION=2 SSH2_VERSION=2 REDIS_VERSION=2 MEMCACHED_VERSION=2 "BASE=$B"; do
  run "$change"; check "${change%%=*} changed: build" true "$build"
done
run FORCE=true
check "forced: build" true "$build"
run REDIS_VERSION=
check "PECL version unknown, image published: keep it" false "$build"
run REDIS_VERSION= FORCE=true
check "PECL version unknown, forced: error" error "$build"
json=""; run REDIS_VERSION=
check "PECL version unknown, no published image: error" error "$build"
json=$(label "$first")
run BASE=
check "ubuntu-base digest not readable: error, no skip" error "$build"
[ "$fails" -eq 0 ] && echo "all passed"
[ "$fails" -eq 0 ]
