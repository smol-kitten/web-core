#!/bin/bash
# Compare locally built nginx tags with the published ones.
#
#   tests/compare-published.sh <local-image-name> <published-image:version>
#
# Local images are <local-image-name>:<variant>. Compares the names of the installed packages (not
# their versions, which move with every security update), the PHP modules, the features, and the
# start settings of the image. Prints a warning per tag that differs; always exits 0.

set -uo pipefail

LOCAL="${1:?usage: compare-published.sh <local-image-name> <published-image:version>}"
PUBLISHED="${2:?published image missing}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

describe() {
    docker run --rm "$1" bash -c '
        dpkg-query -W -f "package \${Package}\n"
        php -m | sed "/^$/d; s/^/module /"
        webcore-enable --list | sed "s/^/feature /"
        sort /etc/webcore/enabled 2>/dev/null | sed "s/^/enabled /"' || return 1
    docker image inspect "$1" --format \
        'cmd {{json .Config.Cmd}}{{println}}env {{json .Config.Env}}{{println}}healthcheck {{json .Config.Healthcheck}}{{println}}workdir {{.Config.WorkingDir}}'
}

for v in core cron imagick imagick-cron redis-memcached-cron; do
    ref="$PUBLISHED"
    [ "$v" = core ] || ref="$ref-$v"
    if ! docker pull -q "$ref" >/dev/null || ! describe "$ref" > "$tmp/old" || ! describe "$LOCAL:$v" > "$tmp/new"; then
        echo "::warning::$v: could not be compared with $ref"
    elif diff "$tmp/old" "$tmp/new" > "$tmp/diff"; then
        echo "$v: same as $ref ($(grep -c '^package ' "$tmp/new") packages)"
    else
        echo "::warning::$v differs from $ref (< published, > this build)"
        cat "$tmp/diff"
    fi
    docker rmi "$ref" >/dev/null 2>&1
done
exit 0
