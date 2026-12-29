#!/usr/bin/env bash
# Decision step of the daily security update: which published images must be rebuilt today?
#
# An image is skipped only when all of this is proven:
#   - the published tag exists and can be inspected,
#   - it was built on the ubuntu-base digest (and, for nginx, the prep_base digest) that the
#     registry serves now (labels webcore.base.digest / webcore.builder.digest, set at build time),
#   - it is not older than MAX_AGE_DAYS,
#   - "apt-get dist-upgrade" inside the published image would install or upgrade nothing.
# Everything else is a rebuild: a missing label, a registry error, a failed package check.
# So a changed base digest or a fixed package leads to a rebuild in the same daily run.
#
# The nginx tags of one Ubuntu version are one unit: they are built together and share the layers
# of the core image. If one of them must be rebuilt, all are. They must also carry the same
# webcore.build.id label. The package check runs only on NGINX_LEAVES, the variants that together
# contain every package of the others; with the same build id, the others are then covered too.
#
# Usage:   rebuild-decision.sh            (reads the environment below; needs docker with buildx,
#                                         and python3 to read the image config)
#   OWNER            registry owner, images are ghcr.io/$OWNER/<name>          (required)
#   VERSIONS         Ubuntu versions, space-separated                          (required)
#   NGINX_VARIANTS   nginx variants, space-separated, "plain" = core image     (required)
#   NGINX_LEAVES     variants that get the package check                       (default: all)
#   BUN_BASE_VERSION Ubuntu version under bun:latest                           (default 24.04)
#   FORCE            "true" = rebuild everything; reads no image config        (default false)
#   MAX_AGE_DAYS     rebuild anything older than this                          (default 8)
#   REGISTRY         registry host                                             (default ghcr.io)
# Output: one "DECISION <image> <rebuild|skip> <reason>" line per image on stdout; the build
# matrices (JSON lists; nginx has one entry per Ubuntu version) as nginx=, static=, bun= plus rebuild_count=/skip_count= in $GITHUB_OUTPUT;
# a table in $GITHUB_STEP_SUMMARY. This script never builds, pushes or deletes anything.
#
# Tests: .github/scripts/test-rebuild-decision.sh

set -euo pipefail

# decide FORCE EXISTS LABEL_BASE CUR_BASE LABEL_BUILDER CUR_BUILDER AGE_DAYS MAX_AGE PENDING
#   CUR_BUILDER "n/a"       = image has no builder stage (static, bun)
#   PENDING     "unchecked" = package check not run yet; answer "check" asks the caller to run it
# Prints "<rebuild|skip|check> <reason>". Pure: no I/O besides stdout.
decide() {
  local force=$1 exists=$2 label_base=$3 cur_base=$4 label_builder=$5 cur_builder=$6
  local age=$7 max_age=$8 pending=$9
  local digest='^sha256:[0-9a-f]{64}$' int='^[0-9]+$'

  [ "$force" = "true" ] && { echo "rebuild forced"; return; }
  [ "$exists" = "true" ] || { echo "rebuild published image not found or not readable"; return; }
  [[ $cur_base =~ $digest ]] || { echo "rebuild ubuntu-base digest not resolvable"; return; }
  [[ $label_base =~ $digest ]] || { echo "rebuild image has no webcore.base.digest label"; return; }
  [ "$label_base" = "$cur_base" ] || { echo "rebuild ubuntu-base digest changed"; return; }
  if [ "$cur_builder" != "n/a" ]; then
    [[ $cur_builder =~ $digest ]] || { echo "rebuild prep_base digest not resolvable"; return; }
    [[ $label_builder =~ $digest ]] || { echo "rebuild image has no webcore.builder.digest label"; return; }
    [ "$label_builder" = "$cur_builder" ] || { echo "rebuild prep_base digest changed"; return; }
  fi
  [[ $age =~ $int ]] || { echo "rebuild image age unknown"; return; }
  [ "$age" -le "$max_age" ] || { echo "rebuild image is $age days old (limit $max_age)"; return; }
  [ "$pending" = "unchecked" ] && { echo "check packages"; return; }
  [[ $pending =~ $int ]] || { echo "rebuild package check failed"; return; }
  [ "$pending" -eq 0 ] || { echo "rebuild $pending package upgrade(s) pending"; return; }
  echo "skip base digests unchanged, no package upgrade pending"
}

# registry_digest REF -> digest of the tag; "absent" when the registry answers that the tag does
# not exist; nothing when it cannot be read (three tries). Only a clear "not found" counts as
# absent: a registry hiccup must never look like "tag does not exist".
registry_digest() {
  local i out
  for i in 1 2 3; do
    if out=$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>&1); then
      [[ $out =~ ^sha256:[0-9a-f]{64}$ ]] && { echo "$out"; return 0; }
    elif grep -Eqi '(: not found|manifest unknown)' <<<"$out"; then
      echo absent; return 0
    fi
    [ "$i" -lt 3 ] && sleep "${RETRY_SLEEP:-5}"
  done
  return 0
}

# image_config REF -> "<created> <webcore.base.digest> <webcore.builder.digest> <webcore.build.id>" of the published
# image ("-" for a missing value), or nothing when the image cannot be read.
image_config() {
  docker buildx imagetools inspect "$1" --format '{{json .Image}}' 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
if "config" not in d and "created" not in d:      # index: one entry per platform
    d = d.get("linux/amd64") or next(iter(d.values()))
labels = (d.get("config") or {}).get("Labels") or {}
print(d.get("created") or "-", labels.get("webcore.base.digest") or "-", labels.get("webcore.builder.digest") or "-",
      labels.get("webcore.build.id") or "-")
' 2>/dev/null || true
}

# pending_upgrades REF -> number of packages "apt-get dist-upgrade" would install or upgrade in
# the published image, or "error" (also after APT_CHECK_TIMEOUT seconds, default 75; a check
# takes about 10 s). Simulation only (-s); apt lists go to tmpfs, not to disk.
# Error-Mode=any: a mirror that cannot be reached is an error, not "nothing to upgrade".
pending_upgrades() {
  local out
  if out=$(timeout "${APT_CHECK_TIMEOUT:-75}" docker run --rm --pull always --user 0 \
             --entrypoint /bin/sh --tmpfs /var/lib/apt/lists --tmpfs /var/cache/apt "$1" -c \
             'apt-get -o APT::Update::Error-Mode=any update >/dev/null 2>&1 && LC_ALL=C apt-get -s dist-upgrade' \
             2>/dev/null) \
     && grep -Eq '^[0-9]+ upgraded, [0-9]+ newly installed' <<<"$out"; then
    grep -c '^Inst ' <<<"$out" || true
  else
    echo error
  fi
  # Do not leave the pulled image in the runner's image store (they are several GB, and a
  # stale copy would stay behind after every rebuild). Fails harmlessly while a container uses it.
  docker rmi "$1" >/dev/null 2>&1 || true
}

digest_or_unknown() { if [[ $1 =~ ^sha256: ]] || [ "$1" = "n/a" ]; then echo "$1"; else echo unknown; fi; }

age_days() { # ISO timestamp -> whole days since then, or nothing
  local since now
  since=$(date -u -d "$1" +%s 2>/dev/null) || return 0
  now=$(date -u +%s)
  echo $(( (now - since) / 86400 ))
}

main() {
  : "${OWNER:?}" "${VERSIONS:?}" "${NGINX_VARIANTS:?}"
  local registry=${REGISTRY:-ghcr.io} force=${FORCE:-false} max_age=${MAX_AGE_DAYS:-8}
  local leaves=${NGINX_LEAVES:-$NGINX_VARIANTS}
  local bun_base=${BUN_BASE_VERSION:-24.04}
  local prefix="$registry/$OWNER"
  local nginx="" static="" bun="" rebuilds=0 skips=0
  local summary=${GITHUB_STEP_SUMMARY:-/dev/null} output=${GITHUB_OUTPUT:-/dev/null}
  declare -A base_digest builder_digest

  {
    echo "### Daily security update: rebuild decision"
    echo
    echo "| Image | Decision | Reason |"
    echo "|---|---|---|"
  } >> "$summary"

  # published IMAGE -> sets exists, created, label_base, label_builder, build_id and age
  published() {
    local cfg
    exists=false created="" label_base="" label_builder="" build_id="" age=""
    [ "$force" = "true" ] && return 0
    cfg=$(image_config "$1")
    [ -n "$cfg" ] || return 0
    exists=true
    read -r created label_base label_builder build_id <<<"$cfg"
    age=$(age_days "$created")
  }

  # evaluate KIND IMAGE VERSION BASE_VERSION   (static and bun: one image, one decision)
  evaluate() {
    local kind=$1 image=$2 version=$3 cur_base=${base_digest[$4]:-}
    local base_ref="$prefix/ubuntu-base:$4" verdict entry
    local exists created label_base label_builder build_id age
    [[ $cur_base =~ ^sha256: ]] && base_ref="$prefix/ubuntu-base@$cur_base"

    published "$image"
    verdict=$(decide "$force" "$exists" "$label_base" "$cur_base" "" n/a "$age" "$max_age" unchecked)
    if [ "${verdict%% *}" = "check" ]; then
      verdict=$(decide "$force" "$exists" "$label_base" "$cur_base" "" n/a "$age" "$max_age" "$(pending_upgrades "$image")")
    fi
    report "$image" "${verdict%% *}" "${verdict#* }"
    [ "${verdict%% *}" = "rebuild" ] || return 0

    # Tags and digests only ([A-Za-z0-9._:/@-]), so plain string assembly is valid JSON.
    entry=$(printf '{"version":"%s","tag":"%s","base_ref":"%s","base_digest":"%s"}' \
              "$version" "$image" "$base_ref" "$(digest_or_unknown "$cur_base")")
    case $kind in
      static) static="${static:+$static,}$entry" ;;
      bun)    bun="${bun:+$bun,}$entry" ;;
    esac
  }

  # evaluate_nginx VERSION   (all nginx tags of the version: one decision)
  evaluate_nginx() {
    local version=$1 cur_base=${base_digest[$1]:-} cur_builder=${builder_digest[$1]:-}
    local base_ref="$prefix/ubuntu-base:$1" builder_ref="$prefix/prep_base:$1"
    local variant image verdict entry why="" first_id=""
    local exists created label_base label_builder build_id age
    [[ $cur_base =~ ^sha256: ]] && base_ref="$prefix/ubuntu-base@$cur_base"
    [[ $cur_builder =~ ^sha256: ]] && builder_ref="$prefix/prep_base@$cur_builder"

    # A version whose prep_base was never published cannot be built: skip it, but only when the
    # registry says so ("not found"). A prep_base that cannot be read is no reason to skip: the
    # decision below then says rebuild. FORCE rebuilds in every case.
    if [ "$cur_builder" = "absent" ] && [ "$force" != "true" ]; then
      for variant in $NGINX_VARIANTS; do
        report "$(nginx_tag "$version" "$variant")" skip "prep_base:$version does not exist in the registry (run build.yml first)"
      done
      return 0
    fi

    # Labels and age first (registry lookups only), then the package check, which pulls an image.
    for variant in $NGINX_VARIANTS; do
      image=$(nginx_tag "$version" "$variant")
      published "$image"
      verdict=$(decide "$force" "$exists" "$label_base" "$cur_base" "$label_builder" "$cur_builder" "$age" "$max_age" unchecked)
      if [ "${verdict%% *}" = "rebuild" ]; then why="$variant: ${verdict#* }"; break; fi
      [ -n "$first_id" ] || first_id=$build_id
      if [ "$build_id" = "-" ] || [ "$build_id" != "$first_id" ]; then
        why="$variant: not from the same build as the other tags (webcore.build.id)"; break
      fi
    done
    if [ -z "$why" ]; then
      for variant in $leaves; do
        verdict=$(decide false true "$cur_base" "$cur_base" "$cur_builder" "$cur_builder" 0 "$max_age" \
                    "$(pending_upgrades "$(nginx_tag "$version" "$variant")")")
        if [ "${verdict%% *}" = "rebuild" ]; then why="$variant: ${verdict#* }"; break; fi
      done
    fi

    for variant in $NGINX_VARIANTS; do
      if [ -n "$why" ]; then report "$(nginx_tag "$version" "$variant")" rebuild "$why"
      else report "$(nginx_tag "$version" "$variant")" skip "base digests unchanged, no package upgrade pending"; fi
    done
    [ -n "$why" ] || return 0
    entry=$(printf '{"version":"%s","base_ref":"%s","base_digest":"%s","builder_ref":"%s","builder_digest":"%s"}' \
              "$version" "$base_ref" "$(digest_or_unknown "$cur_base")" "$builder_ref" "$(digest_or_unknown "$cur_builder")")
    nginx="${nginx:+$nginx,}$entry"
  }

  nginx_tag() { if [ "$2" = "plain" ]; then echo "$prefix/nginx:$1"; else echo "$prefix/nginx:$1-$2"; fi; }

  report() { # IMAGE DECISION REASON
    echo "DECISION $1 $2 $3"
    echo "| \`$1\` | $2 | $3 |" >> "$summary"
    if [ "$2" = "rebuild" ]; then rebuilds=$((rebuilds + 1)); else skips=$((skips + 1)); fi
  }

  local version
  for version in $VERSIONS; do
    base_digest[$version]=$(registry_digest "$prefix/ubuntu-base:$version")
    builder_digest[$version]=$(registry_digest "$prefix/prep_base:$version")
  done
  [ -n "${base_digest[$bun_base]+x}" ] || base_digest[$bun_base]=$(registry_digest "$prefix/ubuntu-base:$bun_base")

  for version in $VERSIONS; do
    evaluate_nginx "$version"
    evaluate static "$prefix/static:$version" "$version" "$version"
  done
  evaluate bun "$prefix/bun:latest" "$bun_base" "$bun_base"

  {
    echo
    echo "**$rebuilds to rebuild, $skips skipped.**"
  } >> "$summary"
  {
    echo "nginx=[$nginx]"
    echo "static=[$static]"
    echo "bun=[$bun]"
    echo "rebuild_count=$rebuilds"
    echo "skip_count=$skips"
  } >> "$output"
  echo "TOTAL rebuild=$rebuilds skip=$skips"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
