#!/usr/bin/env bash
# Tests for rebuild-decision.sh. No network, no real docker: a fake "docker" on PATH serves
# registry answers from a fixture directory. Run: bash .github/scripts/test-rebuild-decision.sh
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=.github/scripts/rebuild-decision.sh
source "$here/rebuild-decision.sh"

fails=0 count=0
check() { # NAME WANT GOT
  count=$((count + 1))
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "       want: $2"; echo "       got:  $3"; fails=$((fails + 1)); fi
}

A=sha256:$(printf 'a%.0s' {1..64}); B=sha256:$(printf 'b%.0s' {1..64})
P=sha256:$(printf 'c%.0s' {1..64}); Q=sha256:$(printf 'd%.0s' {1..64})

# ---- 1. decision table (pure function) ---------------------------------------------------
#                    force exists lbl_base cur_base lbl_bld cur_bld age max pending
check "up to date -> ask for package check" "check packages" \
  "$(decide false true  "$A" "$A" "$P" "$P" 1 8 unchecked)"
check "up to date, 0 pending -> skip" "skip base digests unchanged, no package upgrade pending" \
  "$(decide false true  "$A" "$A" "$P" "$P" 1 8 0)"
check "fixed package pending -> rebuild" "rebuild 3 package upgrade(s) pending" \
  "$(decide false true  "$A" "$A" "$P" "$P" 0 8 3)"
check "ubuntu-base digest changed -> rebuild" "rebuild ubuntu-base digest changed" \
  "$(decide false true  "$A" "$B" "$P" "$P" 0 8 0)"
check "prep_base digest changed -> rebuild" "rebuild prep_base digest changed" \
  "$(decide false true  "$A" "$A" "$P" "$Q" 0 8 0)"
check "package check failed -> rebuild" "rebuild package check failed" \
  "$(decide false true  "$A" "$A" "$P" "$P" 0 8 error)"
check "package check empty -> rebuild" "rebuild package check failed" \
  "$(decide false true  "$A" "$A" "$P" "$P" 0 8 "")"
check "no base label -> rebuild" "rebuild image has no webcore.base.digest label" \
  "$(decide false true  ""   "$A" "$P" "$P" 0 8 0)"
check "no builder label -> rebuild" "rebuild image has no webcore.builder.digest label" \
  "$(decide false true  "$A" "$A" ""   "$P" 0 8 0)"
check "label 'unknown' -> rebuild" "rebuild image has no webcore.base.digest label" \
  "$(decide false true  unknown "$A" "$P" "$P" 0 8 0)"
check "image missing -> rebuild" "rebuild published image not found or not readable" \
  "$(decide false false ""   "$A" ""   "$P" "" 8 unchecked)"
check "base digest not resolvable -> rebuild" "rebuild ubuntu-base digest not resolvable" \
  "$(decide false true  "$A" ""   "$P" "$P" 0 8 0)"
check "builder digest not resolvable -> rebuild" "rebuild prep_base digest not resolvable" \
  "$(decide false true  "$A" "$A" "$P" ""   0 8 0)"
check "too old -> rebuild" "rebuild image is 9 days old (limit 8)" \
  "$(decide false true  "$A" "$A" "$P" "$P" 9 8 0)"
check "age unknown -> rebuild" "rebuild image age unknown" \
  "$(decide false true  "$A" "$A" "$P" "$P" "" 8 0)"
check "forced -> rebuild" "rebuild forced" \
  "$(decide true  true  "$A" "$A" "$P" "$P" 0 8 0)"
check "no builder stage (static/bun), 0 pending -> skip" "skip base digests unchanged, no package upgrade pending" \
  "$(decide false true  "$A" "$A" ""   n/a  0 8 0)"
check "no builder stage, base changed -> rebuild" "rebuild ubuntu-base digest changed" \
  "$(decide false true  "$B" "$A" ""   n/a  0 8 0)"

# Property: over every combination of the facts, "skip" comes out only when all are good.
bad=0
for force in false true; do for exists in true false; do
for lb in "$A" "$B" ""; do for cb in "$A" ""; do
for lp in "$P" "$Q" ""; do for cp in "$P" "" n/a; do
for age in 0 8 9 ""; do for pend in 0 1 error ""; do
  v=$(decide "$force" "$exists" "$lb" "$cb" "$lp" "$cp" "$age" 8 "$pend")
  good=false
  if [ "$force" = false ] && [ "$exists" = true ] && [ "$lb" = "$A" ] && [ "$cb" = "$A" ] \
     && { [ "$cp" = n/a ] || { [ "$lp" = "$P" ] && [ "$cp" = "$P" ]; }; } \
     && { [ "$age" = 0 ] || [ "$age" = 8 ]; } && [ "$pend" = 0 ]; then good=true; fi
  case "${v%% *}" in
    skip)    [ "$good" = true ]  || bad=$((bad + 1)) ;;
    rebuild) [ "$good" = false ] || bad=$((bad + 1)) ;;
    *)       bad=$((bad + 1)) ;;
  esac
done; done; done; done; done; done; done; done
check "property: skip only when every fact is proven (3456 combinations)" 0 "$bad"

# ---- 2. whole script against a fake registry ------------------------------------------------
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat > "$work/bin/docker" <<'SHIM'
#!/usr/bin/env bash
# Fake docker: answers from $FIX/{digest,config,apt}/<ref with / and : replaced by _>.
key() { echo "${1//[\/:]/_}"; }
echo "$*" >> "$FIX/calls"
if [ "$1 $2 $3" = "buildx imagetools inspect" ]; then
  case "$6" in
    *Manifest.Digest*)
      f="$FIX/digest/$(key "$4")"
      if [ ! -e "$FIX/digest" ]; then echo "ERROR: registry unreachable" >&2; exit 1      # outage
      elif [ ! -e "$f" ]; then echo "ERROR: $4: not found" >&2; exit 1                    # no such tag
      elif [ "$(cat "$f")" = "UNREADABLE" ]; then echo "ERROR: 503 Service Unavailable" >&2; exit 1
      else cat "$f"; fi ;;
    *)                 cat "$FIX/config/$(key "$4")" 2>/dev/null || exit 1 ;;
  esac
elif [ "$1" = "run" ]; then
  for a in "$@"; do case "$a" in reg.test/*) cat "$FIX/apt/$(key "$a")" 2>/dev/null || exit 1 ;; esac; done
elif [ "$1" = "rmi" ]; then
  exit 0
else
  exit 1
fi
SHIM
chmod +x "$work/bin/docker"

now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old=$(date -u -d '10 days ago' +%Y-%m-%dT%H:%M:%SZ)
apt_out() { # N pending upgrades
  local i; for ((i = 0; i < $1; i++)); do echo "Inst libfoo$i [1.0] (1.1 Ubuntu:24.04/noble-security [amd64])"; done
  echo "$1 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
}
fixture() { # fresh registry where everything is up to date
  export FIX="$work/fix"; rm -rf "$FIX"; mkdir -p "$FIX"/{digest,config,apt}
  local v s
  for v in 24.04 26.04; do
    echo "$A" > "$FIX/digest/reg.test_o_ubuntu-base_$v"
    echo "$P" > "$FIX/digest/reg.test_o_prep_base_$v"
    for s in "" -imagick; do
      echo "{\"created\":\"$now\",\"config\":{\"Labels\":{\"webcore.base.digest\":\"$A\",\"webcore.builder.digest\":\"$P\",\"webcore.build.id\":\"b1\"}}}" > "$FIX/config/reg.test_o_nginx_$v$s"
      apt_out 0 > "$FIX/apt/reg.test_o_nginx_$v$s"
    done
    echo "{\"created\":\"$now\",\"config\":{\"Labels\":{\"webcore.base.digest\":\"$A\"}}}" > "$FIX/config/reg.test_o_static_$v"
    apt_out 0 > "$FIX/apt/reg.test_o_static_$v"
  done
  # bun as a multi-platform answer (keyed by platform), as imagetools prints an index
  echo "{\"linux/amd64\":{\"created\":\"$now\",\"config\":{\"Labels\":{\"webcore.base.digest\":\"$A\"}}}}" > "$FIX/config/reg.test_o_bun_latest"
  apt_out 0 > "$FIX/apt/reg.test_o_bun_latest"
}
run() { # -> sets $out (GITHUB_OUTPUT content) and $log (stdout)
  out=$work/out; : > "$out"
  log=$(PATH="$work/bin:$PATH" GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY=/dev/null RETRY_SLEEP=0 \
        REGISTRY=reg.test OWNER=o VERSIONS="24.04 26.04" NGINX_VARIANTS="plain imagick" \
        NGINX_LEAVES="${LEAVES:-}" FORCE="${FORCE:-false}" bash "$here/rebuild-decision.sh")
}
field() { # KIND EXPR(python, entry list is m) -> value from the matrix in GITHUB_OUTPUT
  grep "^$1=" "$out" | cut -d= -f2- | python3 -c "import json,sys; m=json.load(sys.stdin); print($2)"
}
tags() { field "$1" "' '.join(e['tag'] for e in m)"; }
versions() { field nginx "' '.join(e['version'] for e in m)"; }
total() { grep '^TOTAL' <<<"$log"; }

fixture; run
check "all up to date: nothing rebuilt, 7 skipped" "TOTAL rebuild=0 skip=7" "$(total)"
check "all up to date: empty matrices" "[] [] []" "$(grep -E '^(nginx|static|bun)=' "$out" | cut -d= -f2- | xargs)"
check "all up to date: every image got a package check" 7 "$(grep -c '^run ' "$FIX/calls")"

fixture; apt_out 2 > "$FIX/apt/reg.test_o_nginx_24.04-imagick"; run
check "fixed package in one variant: all tags of that version are rebuilt, together" "24.04" "$(versions)"
check "fixed package in one variant: totals" "TOTAL rebuild=2 skip=5" "$(total)"
check "fixed package in one variant: the reason names it" 2 "$(grep -c 'nginx:24.04.* rebuild imagick: 2 package upgrade' <<<"$log")"
check "rebuild entry pins both base images by digest" "reg.test/o/ubuntu-base@$A reg.test/o/prep_base@$P $A $P" \
  "$(field nginx "' '.join(m[0][k] for k in ('base_ref','builder_ref','base_digest','builder_digest'))")"

fixture; echo "$B" > "$FIX/digest/reg.test_o_ubuntu-base_24.04"; run
check "ubuntu-base:24.04 digest changed: all 24.04 images + bun rebuilt, 26.04 untouched" \
  "24.04|reg.test/o/static:24.04|reg.test/o/bun:latest" \
  "$(versions)|$(tags static)|$(tags bun)"
check "base digest change needs no image pull" 3 "$(grep -c '^run ' "$FIX/calls")"

fixture; echo "$Q" > "$FIX/digest/reg.test_o_prep_base_26.04"; run
check "prep_base:26.04 digest changed: the 26.04 nginx images rebuilt, static not" \
  "26.04|" "$(versions)|$(tags static)"

fixture; rm "$FIX/apt/reg.test_o_static_26.04"; run
check "package check fails (pull or apt error): rebuild" "reg.test/o/static:26.04" "$(tags static)"

fixture; echo "E: garbage" > "$FIX/apt/reg.test_o_static_26.04"; run
check "package check prints no apt summary line: rebuild" "reg.test/o/static:26.04" "$(tags static)"

fixture; rm "$FIX/config/reg.test_o_nginx_26.04"; run
check "published image missing: rebuild" "26.04" "$(versions)"

fixture; echo '{"created":"'"$now"'","config":{"Labels":{}}}' > "$FIX/config/reg.test_o_nginx_26.04"; run
check "image without labels: rebuild" "26.04" "$(versions)"

fixture; sed -i 's/"b1"/"b2"/' "$FIX/config/reg.test_o_nginx_26.04-imagick"; run
check "tags from different builds (publishing stopped half way): rebuild" "26.04" "$(versions)"

fixture; sed -i 's/,"webcore.build.id":"b1"//' "$FIX"/config/reg.test_o_nginx_24.04*; run
check "tags without a build id (separately built images): rebuild" "24.04" "$(versions)"

fixture; LEAVES=imagick run
check "NGINX_LEAVES: only the leaves get a package check (2 nginx + 2 static + bun)" 5 "$(grep -c '^run ' "$FIX/calls")"
fixture; apt_out 1 > "$FIX/apt/reg.test_o_nginx_26.04-imagick"; LEAVES=imagick run
check "NGINX_LEAVES: a pending package in a leaf rebuilds the version" "26.04" "$(versions)"

fixture; sed -i "s/$now/$old/" "$FIX/config/reg.test_o_bun_latest"; run
check "image older than the limit: rebuild" "reg.test/o/bun:latest" "$(tags bun)"

fixture; echo UNREADABLE > "$FIX/digest/reg.test_o_ubuntu-base_26.04"; run
check "ubuntu-base digest not resolvable: rebuild attempt, tag reference as fallback" \
  "reg.test/o/static:26.04 reg.test/o/ubuntu-base:26.04 unknown" \
  "$(field static "' '.join(m[0][k] for k in ('tag','base_ref','base_digest'))")"

fixture; echo UNREADABLE > "$FIX/digest/reg.test_o_prep_base_26.04"; run
check "prep_base cannot be read (registry error): its nginx images are rebuilt, never skipped" \
  "26.04" "$(versions)"
check "prep_base cannot be read: tag reference as fallback, label 'unknown'" \
  "reg.test/o/prep_base:26.04 unknown" "$(field nginx "' '.join(m[0][k] for k in ('builder_ref','builder_digest'))")"

fixture; rm "$FIX/digest/reg.test_o_prep_base_26.04"; run
check "prep_base tag does not exist ('not found'): nginx of that version skipped, rest unchanged" \
  "TOTAL rebuild=0 skip=7" "$(total)"
check "prep_base tag does not exist: reason is printed" 2 "$(grep -c 'skip prep_base:26.04 does not exist in the registry' <<<"$log")"

fixture; rm "$FIX/digest/reg.test_o_prep_base_26.04"; FORCE=true run
check "prep_base tag does not exist, force: rebuilt all the same" "TOTAL rebuild=7 skip=0" "$(total)"

# Registry outage, no FORCE: nothing can be read, so nothing may be skipped.
fixture; rm -rf "$FIX"/{digest,config,apt}; run
check "registry outage without force: every image is rebuilt, none skipped" "TOTAL rebuild=7 skip=0" "$(total)"

fixture; apt_out 0 > "$FIX/apt/x"; run
check "the pulled image is removed after its package check" 7 "$(grep -c '^rmi reg.test/' "$FIX/calls")"

fixture; FORCE=true run
check "force: everything rebuilt" "TOTAL rebuild=7 skip=0" "$(total)"
check "force: no image config read, no image pulled" 0 "$(grep -Ec '^run |json \.Image' "$FIX/calls")"

# The fallback of the workflow: decision step broken (here: no registry answers at all) -> FORCE.
fixture; rm -rf "$FIX"/{digest,config,apt}; FORCE=true run
check "fallback (force) during a registry outage: still everything rebuilt" "TOTAL rebuild=7 skip=0" "$(total)"

echo
echo "$((count - fails))/$count passed"
[ "$fails" -eq 0 ]
