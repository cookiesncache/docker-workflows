#!/usr/bin/env bash
# shellcheck disable=SC2016 # the single quotes hold jq programs
# Tests pick.sh from the outside, with a stand-in registry (./docker) and GitHub API (./api.py), and its
# version helpers directly. No network and no Docker.
#
#   bash upstream-release/test/run.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
python3 -I "$here/api.py" "$tmp" "$tmp/port" & server=$!
trap 'kill "$server" 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 100); do [ -s "$tmp/port" ] && break; sleep 0.05; done
[ -s "$tmp/port" ] || { echo "the stand-in API did not start"; exit 1; }

mkdir "$tmp/bin"
install -m 755 "$here/docker" "$tmp/bin/docker"
fail=0 count=0
report() { # <ok|bad> <description> [detail]
    count=$((count + 1))
    if [ "$1" = ok ]; then echo "  PASS  $2"; else echo "  FAIL  $2: ${3:-}"; fail=1; fi
}

# ---------------------------------------------------------------------------
# Version helpers
# ---------------------------------------------------------------------------
# shellcheck source-path=SCRIPTDIR source=../pick.sh
source "$here/../pick.sh"
is() { # <yes|no> <description> <command...>
    local want="$1" what="$2" got=no
    shift 2
    if "$@"; then got=yes; fi
    if [ "$got" = "$want" ]; then report ok "$what"; else report bad "$what" "$* -> ${got}"; fi
}
is yes "version: release"                 version_ok 2026.7.1
is yes "version: build number"            version_ok 2026.7.1-1
is no  "version: beta"                    version_ok 2026.8.1-beta.2
is no  "version: empty"                   version_ok ""
is no  "version: path traversal"          version_ok ../../etc/passwd
is no  "version: command separator"       version_ok "2026.7.1;id"
is no  "version: second line"             version_ok $'2026.7.1\n::error::x'
is yes "order: a later build is newer"    newer 2026.7.1-1 2026.7.1
is yes "order: the next release is newer" newer 2026.8.1 2026.7.1-2
is yes "order: numbers, not text"         newer 2026.12.10 2026.12.9
is no  "order: same version"              newer 2026.7.1-1 2026.7.1-1
is yes "range: inside a suffixed bound"   affected 2026.2.19 "<= 2026.2.19-2"
is yes "range: the last affected build"   affected 2026.2.19-2 "<= 2026.2.19-2"
is no  "range: the fix is outside"        affected 2026.2.21 "<= 2026.2.19-2"
is yes "range: two bounds, inside"        affected 2026.6.7 ">= 2026.5.20, < 2026.6.9"
is yes "range: two bounds, at the lower"  affected 2026.5.20 ">= 2026.5.20, < 2026.6.9"
is no  "range: two bounds, below"         affected 2026.5.19 ">= 2026.5.20, < 2026.6.9"
is no  "range: < is strict"               affected 2026.6.9 ">= 2026.5.20, < 2026.6.9"
is no  "range: < is strict for a build"   affected 2026.6.9-1 ">= 2026.5.20, < 2026.6.9"
is yes "range: build of a bare bound"     affected 2026.6.6-1 "<= 2026.6.6"
is yes "range: exact"                     affected 2026.6.6 "= 2026.6.6"
is no  "range: exact, other"              affected 2026.6.7 "= 2026.6.6"
is yes "range: no spaces"                 affected 2026.5.25 ">=2026.5.12,<2026.5.26"
is yes "range: bound with a v, inside"    affected 2026.4.1 "<=v2026.4.2"
is no  "range: bound with a v, outside"   affected 2026.11.10 "<= v2026.04.01"
is no  "range: beta lower bound, below"   affected 2026.4.1 ">= 2026.4.12-beta.1, < 2026.6.6"
is yes "range: beta lower bound, inside"  affected 2026.5.1 ">= 2026.4.12-beta.1, < 2026.6.6"
for r in "^2026.6.0" "~> 2026.6.6" "2026.6.6" "" "*" ">= 2026.1.1 < 2027.1.1"; do
    is no "range: '${r}' is not understood" affected 2026.6.6 "$r"
done
# pick.sh sorts with sort -V and compares with dpkg. They must agree on the versions it accepts.
sorted="$(printf '%s\n' 2026.9.10 2026.12.6-1 2026.12.6 2026.12.10 2026.9.9 2026.12.6-10 2026.12.6-2 2027.1.1 | shuf | sort -V)"
prev='' agree=yes
while IFS= read -r v; do
    [ -z "$prev" ] || newer "$v" "$prev" || agree="no: ${v} after ${prev}"
    prev="$v"
done <<< "$sorted"
if [ "$agree" = yes ]; then report ok "order: sort -V agrees with dpkg"; else report bad "order: sort -V agrees with dpkg" "$agree"; fi

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------
NOW_DATE=2026-12-20T12:00:00Z
digest() { printf 'sha256:%s' "$(sha256sum <<< "$1" | cut -c1-64)"; }
ago() { date -u -d "${NOW_DATE} - $1 hours" +%Y-%m-%dT%H:%M:%SZ; }

begin() { # <description>; starts from "2026.12.1 is shipped, and upstream has nothing but that"
    what="$1"
    rm -rf "$tmp/current"
    mkdir "$tmp/current"
    echo '{}' > "$tmp/current/images.json"
    echo '[]' > "$tmp/current/releases.json"
    env_extra=()
    ship 2026.12.1
    release 2026.12.1 400
    promote 2026.12.1
}
edit() { # <file> <jq arguments...>
    local f="$tmp/current/$1"
    shift
    jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"
}
put_image() { # <ref> <version label> <age in hours> [content, default the version]
    edit images.json --arg r "$1" --arg v "$2" --arg c "$(ago "$3")" --arg d "$(digest "${4:-$2}")" \
        '.[$r] = {digest: $d, version: $v, created: $c}'
}
ship() {
    edit images.json --arg v "$1" --arg d "$(digest "${2:-$1}")" \
        '.["reg/ours:latest"] = {annotations: {"up.digest": $d, "org.opencontainers.image.version": $v}}'
}
page() { # <version> <age in hours> [extra JSON fields]: a release page only
    edit releases.json --arg v "v$1" --arg p "$(ago "$2")" --argjson x "${3:-"{}"}" \
        '. + [{tag_name: $v, published_at: $p, draft: false, prerelease: false} + $x]'
}
release() { page "$1" "$2"; put_image "reg/up:$1" "$1" "$2"; } # a page and its image
promote() { put_image reg/up:latest "$1" "${2:-400}"; }
break_ref() { edit images.json --arg r "$1" --arg e "$2" '.[$r] = {error: $e}'; }
advisory() { # <range> [package] [file]
    [ -e "$tmp/current/${3:-security-advisories.json}" ] || echo '[]' > "$tmp/current/${3:-security-advisories.json}"
    edit "${3:-security-advisories.json}" --arg r "$1" --arg p "${2:-up}" \
        '. + [{vulnerabilities: [{package: {ecosystem: "npm", name: $p}, vulnerable_version_range: $r}]}]'
}
run() {
    rc=0
    : > "$tmp/out"
    log="$(env PATH="$tmp/bin:$PATH" FIXTURE="$tmp/current" GITHUB_API="http://127.0.0.1:$(cat "$tmp/port")" no_proxy=127.0.0.1 \
        NOW="$(date -u -d "$NOW_DATE" +%s)" RETRY_DELAY=0 GITHUB_OUTPUT="$tmp/out" GITHUB_TOKEN='' \
        IMAGE=reg/up RELEASES_REPO=o/r SHIPPED_IMAGE=reg/ours:latest DIGEST_ANNOTATION=up.digest \
        PROMOTED_TAG=latest ADVISORY_PACKAGE=up SOAK_DAYS=3 ADOPT=false \
        "${env_extra[@]}" bash "$here/../pick.sh" 2>&1)" || rc=$?
}
picks() { # <version> [text the log must have] [content of the digest]
    run
    local got
    got="$(sed -n 's/^version=//p' "$tmp/out")"
    if [ "$rc" != 0 ]; then report bad "$what" "failed: ${log}"
    elif [ "$got" != "$1" ]; then report bad "$what" "picked '${got}', not $1: ${log}"
    elif [ "$(sed -n 's/^digest=//p' "$tmp/out")" != "$(digest "${3:-$1}")" ]; then report bad "$what" "wrong digest: $(cat "$tmp/out")"
    elif [[ "$log" != *"${2:-}"* ]]; then report bad "$what" "no '$2' in: ${log}"
    else report ok "$what"; fi
}
fails() { # <text the error must have>
    run
    if [ "$rc" = 0 ]; then report bad "$what" "did not fail: ${log}"
    elif [ -s "$tmp/out" ]; then report bad "$what" "failed, but wrote outputs"
    elif [[ "$log" != *"::error::"*"$1"* ]]; then report bad "$what" "no '$1' in: ${log}"
    else report ok "$what"; fi
}
quiet() { # after picks: no warning
    if [[ "$log" == *"::warning::"* ]]; then report bad "${what}, without a warning" "$log"; else report ok "${what}, without a warning"; fi
}

begin "nothing new: stays";                              picks 2026.12.1 "nothing newer"; quiet
begin "one young release: stays"
release 2026.12.2 71; promote 2026.12.2 71;              picks 2026.12.1 "2026.12.2 is 71h of 72h old"; quiet
begin "exactly old enough: adopted"
release 2026.12.2 72; promote 2026.12.2 72;              picks 2026.12.2; quiet
begin "a release every day: one wait behind"
for d in 2 3 4 5 6 7 8 9 10; do release "2026.12.$d" $(( (10 - d) * 24 + 5 )); done
promote 2026.12.10 5;                                    picks 2026.12.7; quiet
begin "the shared number decides"
for d in 2 3 4 5 6 7 8 9 10; do release "2026.12.$d" $(( (10 - d) * 24 + 5 )); done
promote 2026.12.10 5; env_extra=(SOAK_DAYS=5);           picks 2026.12.5
begin "betas and drafts are not candidates"
page 2026.12.5 100 '{"prerelease": true}'; page 2026.12.6 100 '{"draft": true}'; page 2026.12.7-beta.1 100
for v in 2026.12.5 2026.12.6 2026.12.7-beta.1; do put_image "reg/up:$v" "$v" 100; done
release 2026.12.2 100; release 2026.12.9 5; promote 2026.12.9 5; picks 2026.12.2; quiet
begin "never past what upstream promotes"
release 2026.12.2 200; release 2026.12.3 100; promote 2026.12.2 200; picks 2026.12.2; quiet
begin "an older line's newer update is not an upgrade"
ship 2026.12.5; release 2026.12.5 200; release 2026.11.40 90; promote 2026.12.5; picks 2026.12.5; quiet
begin "a later build of the shipped release"
release 2026.12.1-1 80; promote 2026.12.1-1 80;          picks 2026.12.1-1

begin "no release page for the newest, an older one qualifies"
release 2026.12.2 80; promote 2026.12.3 10;              picks 2026.12.2 "::warning::2026.12.3 has no release page"
begin "no release page yet, nothing else: waits"
promote 2026.12.2 10;                                    picks 2026.12.1 "::warning::2026.12.2 has no release page"
begin "no release page for longer than the wait: red"
promote 2026.12.2 80;                                    fails "still has no release for it"
begin "release without an image: the one before it"
release 2026.12.2 100; page 2026.12.3 90; release 2026.12.4 5; promote 2026.12.4 5
picks 2026.12.2 "::warning::release 2026.12.3 has no image"
begin "release without an image, nothing else: red"
page 2026.12.2 90; promote 2026.12.4 5; page 2026.12.4 5; fails "passed over"
begin "image with another version's label: the one before it"
release 2026.12.2 100; page 2026.12.3 90; put_image reg/up:2026.12.3 2026.12.9 90; promote 2026.12.4 5; page 2026.12.4 5
picks 2026.12.2 "calls itself '2026.12.9'"
begin "old tag built again: waits from then on"
release 2026.12.2 100; put_image reg/up:2026.12.2 2026.12.2 20 rebuilt; promote 2026.12.2 20 rebuilt
picks 2026.12.1 "was built again"
begin "tag labelled with a build number"
page 2026.12.2 100; put_image reg/up:2026.12.2 2026.12.2-1 100; promote 2026.12.2-1 100; picks 2026.12.2-1

begin "advisory: the fix does not wait"
release 2026.12.2 30; promote 2026.12.2 30; advisory "< 2026.12.2"; picks 2026.12.2 "no wait"
begin "advisory: the oldest of the releases that fix it"
for d in 2 3 4 5; do release "2026.12.$d" $(( (6 - d) * 12 )); done
promote 2026.12.5 12; advisory "<= 2026.12.2";           picks 2026.12.3 "no wait"
begin "advisory: an old enough release fixes it, so the rest waits"
release 2026.12.2 80; release 2026.12.3 5; promote 2026.12.3 5; advisory "< 2026.12.2"; picks 2026.12.2 "at least 3 days"
begin "advisory: none of the releases fixes it"
release 2026.12.2 5; promote 2026.12.2 5; advisory "<= 2026.12.2"; picks 2026.12.1 "not fixed yet: affects <= 2026.12.2"
begin "advisory: the pick fixes one, a young release no more than that"
release 2026.12.2 80; release 2026.12.3 5; promote 2026.12.3 5; advisory "< 2026.12.2"; advisory "<= 2026.12.9"
picks 2026.12.2 "2026.12.2 fixes 1, and"
begin "advisory: for a version we do not ship"
release 2026.12.2 5; promote 2026.12.2 5; advisory "<= 2026.11.9"; picks 2026.12.1; quiet
begin "advisory: for a plugin"
release 2026.12.2 5; promote 2026.12.2 5; advisory "< 2026.12.2" "@up/plugin"; picks 2026.12.1; quiet
begin "advisory: found on the second page"
release 2026.12.2 5; promote 2026.12.2 5; advisory "<= 2026.1.1"; advisory "< 2026.12.2" Up security-advisories.2.json
picks 2026.12.2 "no wait"
begin "advisory: the fix has no release page"
promote 2026.12.2 5; advisory "< 2026.12.2";             picks 2026.12.1 "has no release page"
begin "advisory: feed out of reach, normal wait"
release 2026.12.2 5; promote 2026.12.2 5; echo 503 > "$tmp/current/security-advisories.status"
picks 2026.12.1 "::warning::could not read page 1"

begin "downgrade: refused"
ship 2026.12.5; release 2026.12.5 200; promote 2026.12.1; fails "went back to 2026.12.1"
begin "downgrade: a borrowed old version"
ship 2026.12.5; release 2026.12.5 200; put_image reg/up:latest 2026.12.1 5 payload; fails "went back"
begin "same version, other image: red"
put_image reg/up:latest 2026.12.1 5 payload;             fails "different image"
begin "label is missing"
put_image reg/up:latest "" 5;                            fails "no usable version label"
begin "label with a forged workflow command"
put_image reg/up:latest $'2026.12.2\n::warning::forged' 5; fails "no usable version label"
if [[ "$log" == *$'\n::warning::forged'* ]]; then report bad "forged command is printed" "$log"; else report ok "forged command is defused"; fi

begin "releases out of reach: red"
release 2026.12.2 100; promote 2026.12.2 100; echo 403 > "$tmp/current/releases.status"; fails "could not read o/r's releases"
begin "rejected token: asks again without it"
release 2026.12.2 100; promote 2026.12.2 100; env_extra=(GITHUB_TOKEN=stale-token); picks 2026.12.2
begin "registry error on the candidate: red"
release 2026.12.2 100; promote 2026.12.2 100; break_ref reg/up:2026.12.2 "ERROR: unexpected status code 503 Service Unavailable"
fails "not deciding without it"
begin "published image out of reach: red, not a first publish"
release 2026.12.2 5; promote 2026.12.2 5; break_ref reg/ours:latest "ERROR: unexpected status code 503 Service Unavailable"
fails "what is published now is unknown"
begin "published image names no upstream: red"
edit images.json '.["reg/ours:latest"] = {annotations: {}}'; fails "does not say which upstream"
begin "shipped upstream image is gone, a newer one qualifies"
edit images.json 'del(.["reg/up:2026.12.1"])'; release 2026.12.2 100; promote 2026.12.2 100; picks 2026.12.2
begin "shipped upstream image is gone, nothing qualifies: red"
edit images.json 'del(.["reg/up:2026.12.1"])'; release 2026.12.2 5; promote 2026.12.2 5; fails "can no longer be read"

begin "first publish: still waits"
edit images.json 'del(.["reg/ours:latest"])'; release 2026.12.2 100; release 2026.12.3 5; promote 2026.12.3 5; picks 2026.12.2
begin "first publish, nothing old enough: red"
echo '[]' > "$tmp/current/releases.json"; edit images.json 'del(.["reg/ours:latest"])'; release 2026.12.3 5; promote 2026.12.3 5
fails "nothing is published yet"
begin "adopt: takes the promoted release at once"
release 2026.12.2 5; promote 2026.12.2 5; env_extra=(ADOPT=true); picks 2026.12.2 "adopted by hand"
begin "adopt: works before a first publish"
break_ref reg/ours:latest "ERROR: denied: requested access to the resource is denied"; env_extra=(ADOPT=true); picks 2026.12.1 "adopted by hand"
begin "a wait of 0 is refused";                          env_extra=(SOAK_DAYS=0); fails "from 1 to 99"
begin "an empty wait is refused";                        env_extra=(SOAK_DAYS=);  fails "from 1 to 99"

echo
[ "$fail" = 0 ] || { echo "::error::upstream-release tests failed"; exit 1; }
echo "${count} tests passed"
