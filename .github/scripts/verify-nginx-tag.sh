#!/usr/bin/env bash
# Check one nginx image before it is published (and in the PR test).
#
#   verify-nginx-tag.sh <image> <variant> [php-version]
#
# <variant> is "core" or a feature list such as "imagick-cron": exactly these features must be on.
set -euo pipefail

IMAGE=${1:?usage: verify-nginx-tag.sh <image> <variant> [php-version]}
VARIANT=${2:?variant missing}
WANT_PHP=${3:-}

fail() { echo "::error::$IMAGE ($VARIANT): $*"; exit 1; }

php=$(docker run --rm "$IMAGE" php -r 'echo PHP_VERSION;') || fail "php does not run"
echo "$VARIANT: PHP $php"
[ -z "$WANT_PHP" ] || [ "$php" = "$WANT_PHP" ] || fail "runs PHP $php, expected $WANT_PHP"

docker run --rm "$IMAGE" nginx -t || fail "nginx -t fails"

# Tools that app healthchecks call (ss / wget / pgrep; /etc/services for "ss ... :http").
docker run --rm "$IMAGE" sh -c '
  for b in ss wget pgrep bash; do command -v $b >/dev/null || { echo "missing: $b"; exit 1; }; done
  test -f /etc/services || { echo "missing: /etc/services"; exit 1; }' || fail "a healthcheck tool is missing"

# The features that are on must be exactly the ones the tag names.
list=$(docker run --rm "$IMAGE" webcore-enable --list) || fail "webcore-enable --list fails"
for f in imagick redis memcached ssh2 cron; do
  case "-$VARIANT-" in *"-$f-"*) want=on ;; *) want=off ;; esac
  grep -qx "$f $want" <<<"$list" || fail "feature $f is not $want"
done
echo "$VARIANT: ok ($(tr '\n' ',' <<<"$list" | sed 's/,$//'))"
