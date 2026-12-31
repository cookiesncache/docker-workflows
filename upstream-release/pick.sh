#!/usr/bin/env bash
# Pick the upstream release to build on: the newest stable release that
#
#   - has been public for SOAK_DAYS, by GitHub's own release record;
#   - is not newer than the release upstream's promoted tag (:latest) carries;
#   - outranks the version we ship.
#
# If none qualifies, the answer is the digest we already ship. Because it looks past the newest release,
# an upstream that releases more often than the wait still gets adopted, one wait behind. Asking only
# "is the newest one old enough?" never says yes to such an upstream.
#
# Where the age comes from. The release's published_at, which GitHub writes. The image's own `created`
# is written by whoever built it, so it may only make an image YOUNGER than its release (a rebuild
# pushed over an old tag), never older.
#
# What that does not cover: somebody who can overwrite an OLD version tag, and lies about `created`,
# is adopted without a wait. GHCR shows no push date without a token for upstream's organisation, so
# only a signed build record from upstream could close this.
#
# Exceptions to the wait: a security advisory that affects the version we ship and not the release that
# fixes it, or ADOPT=true from a manual run. Neither is ever taken from an image or a tag alone.
#
# Failing. A red run is the only signal that reaches anyone, so it means "this could not be decided
# safely" or "this stays stuck until somebody looks". Anything a later run settles is a warning. An
# answer that could not be read is never taken for "nothing there".
#
# Needs curl, jq, dpkg and docker buildx, all on GitHub's Ubuntu runners. Tests: test/run.sh.
set -euo pipefail

GITHUB_API="${GITHUB_API:-https://api.github.com}"
PLATFORM=linux/amd64

# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

# version_ok <version>: digits and dots, then at most a build number (2026.7.1-1). A whitelist, because
# versions come from labels and tags that upstream writes, and end up in references and in the log. It
# also refuses a beta that was published without the prerelease flag.
version_ok() { [[ "${1:-}" =~ ^[0-9]{1,8}(\.[0-9]{1,8}){1,3}(-[0-9]{1,4})?$ ]]; }

# newer <a> <b>: a outranks b. dpkg and not semver: upstream's -1 is a later BUILD of the same release,
# which is how dpkg orders it, while semver would call it a prerelease and put it first.
newer() { dpkg --compare-versions "$1" gt "$2"; }

# in_range <version> <range>: npm-style comparators, comma separated and AND-ed, as in GitHub's
# advisories: "<= 2026.6.6", ">= 2026.5.20, < 2026.6.9", "<=v2026.5.5". Anything else is "not in range",
# which leaves the normal wait in place. The v has to go: dpkg sorts letters after digits, so every
# version would be below it.
in_range() {
    local v="$1" part op ver
    local -a parts
    version_ok "$v" && [ -n "${2:-}" ] || return 1
    IFS=',' read -ra parts <<< "$2"
    for part in "${parts[@]}"; do
        [[ "$part" =~ ^[[:space:]]*(<=|>=|<|>|=)[[:space:]]*v?([0-9][A-Za-z0-9.+~-]*)[[:space:]]*$ ]] || return 1
        ver="${BASH_REMATCH[2]}"
        # Translated, never passed through: dpkg's own `<` and `>` mean "or equal", so the first fixed
        # version would test as still affected.
        case "${BASH_REMATCH[1]}" in
            '<') op=lt ;; '<=') op=le ;; '>') op=gt ;; '>=') op=ge ;; *) op=eq ;;
        esac
        dpkg --compare-versions "$v" "$op" "$ver" 2>/dev/null || return 1
    done
}

# affected <version> <range>: tries the version with and without its build number, because advisories
# usually name the bare release, but not always.
affected() { in_range "$1" "$2" || in_range "${1%%-*}" "$2"; }

# epoch <rfc3339>: seconds, or empty for a missing or zeroed date.
epoch() {
    local s
    [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || return 0
    s="$(date -u -d "$1" +%s 2>/dev/null)" || return 0
    [ "$s" -le 0 ] || printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# Reading the registry and GitHub
# ---------------------------------------------------------------------------
die() { echo "::error::$*"; exit 1; }
warn() { echo "::warning::$*"; }
# Upstream's text, made safe to print: a newline in it could forge a workflow command.
clean() { local s="${1//[^A-Za-z0-9._:+ -]/?}"; printf '%s' "${s:0:80}"; }

# inspect <ref> <buildx arguments...>: sets OUT.
#   0  read      2  the registry says there is no such image      3  could not tell
inspect() {
    local ref="$1" attempt err last
    shift
    err="$(mktemp)"
    for attempt in 1 2 3; do
        if OUT="$(docker buildx imagetools inspect "$ref" "$@" 2>"$err")"; then rm -f "$err"; return 0; fi
        last="$(grep -v '^[[:space:]]*$' "$err" | tail -n1 || true)"
        # Only an answer of 404. "denied", a timeout or a 5xx must not pass for "nothing there".
        if [[ "${last,,}" =~ :[[:space:]]not[[:space:]]found[[:space:]]*$|(manifest|name)[[:space:]_]unknown ]]; then
            rm -f "$err"; return 2
        fi
        [ "$attempt" = 3 ] || sleep $(( attempt * ${RETRY_DELAY:-10} ))
    done
    rm -f "$err"
    echo "could not read ${ref}: $(clean "$last")" >&2
    return 3
}

# image <tag>: sets DIGEST, LABEL and CREATED (epoch, or empty). Returns as inspect does.
image() {
    local cfg rc=0
    inspect "${IMAGE}:$1" --format '{{.Manifest.Digest}}' || rc=$?
    [ "$rc" = 0 ] || return "$rc"
    DIGEST="$OUT"
    [[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || return 3
    # By digest from here on, so that a tag that moves meanwhile cannot mix two images. For an index,
    # .Image is a map keyed by platform; for a single image it is the config itself. buildx has spelled
    # the keys both ways.
    inspect "${IMAGE}@${DIGEST}" --format '{{json .Image}}' || rc=$?
    [ "$rc" = 0 ] || return 3
    cfg="$(jq -c --arg p "$PLATFORM" \
        'if has("config") or has("Config") then . else (.[$p] // {}) end' <<< "$OUT" 2>/dev/null)" || return 3
    LABEL="$(jq -r '((.config.Labels // .Config.Labels) // {})["org.opencontainers.image.version"] // ""' <<< "$cfg")"
    CREATED="$(epoch "$(jq -r '.created // .Created // ""' <<< "$cfg")")"
}

# api <path and query>: sets BODY and NEXT (the cursor of the next page, or empty). The token is only
# for the rate limit, so a rejected one falls back to an anonymous request. Call it without $(...),
# which would lose both variables.
api() {
    local resp headers attempt
    local url="${GITHUB_API}/$1"
    local -a get=(curl -fsS -D - --suppress-connect-headers --max-time 20 -H 'Accept: application/vnd.github+json')
    for attempt in 1 2 3; do
        if { [ -n "${GITHUB_TOKEN:-}" ] && resp="$("${get[@]}" -H "Authorization: Bearer ${GITHUB_TOKEN}" "$url" 2>/dev/null)"; } \
           || resp="$("${get[@]}" "$url" 2>/dev/null)"; then
            resp="${resp//$'\r'/}"
            headers="${resp%%$'\n\n'*}"
            BODY="${resp#*$'\n\n'}"
            # Only the cursor is taken from the Link header, not its URL: a response must not choose the
            # host that is asked next.
            NEXT="$(tr -d ' ' <<< "$headers" | tr ',' '\n' | sed -n 's/.*[?&]after=\([^&>]*\)[^>]*>;rel="next".*/\1/p')"
            NEXT="${NEXT%%$'\n'*}"
            jq -e 'type == "array"' <<< "$BODY" >/dev/null 2>&1 && return 0
        fi
        [ "$attempt" = 3 ] || sleep $(( attempt * ${RETRY_DELAY:-10} ))
    done
    return 1
}

# advisory_ranges: sets RANGES, the version ranges of the newest advisories for ADVISORY_PACKAGE.
# An advisory that affects a version still being shipped is recent, so a few pages are enough. The feed
# mixes packages: a plugin's advisory must not rush a release of the application itself.
advisory_ranges() {
    local cursor='' page
    RANGES=''
    for page in 1 2 3; do
        if ! api "repos/${RELEASES_REPO}/security-advisories?state=published&per_page=100${cursor:+&after=${cursor}}"; then
            warn "could not read page ${page} of ${RELEASES_REPO}'s security advisories - nothing on it can shorten the wait today"
            break
        fi
        RANGES+="$(jq -r --arg p "$ADVISORY_PACKAGE" '.[].vulnerabilities[]?
            | select(.package.ecosystem == "npm" and ((.package.name // "") | ascii_downcase) == ($p | ascii_downcase))
            | .vulnerable_version_range // empty' <<< "$BODY")"$'\n'
        cursor="$NEXT"
        [ -n "$cursor" ] || break
    done
    RANGES="$(grep -v '^[[:space:]]*$' <<< "$RANGES" | sort -u || true)"
}

# ---------------------------------------------------------------------------
# The decision
# ---------------------------------------------------------------------------

# fixes <version>: how many of the advisories that affect the shipped version it is outside of.
fixes() {
    local range n=0
    while IFS= read -r range; do
        [ -n "$range" ] || continue
        affected "$1" "$range" || n=$((n + 1))
    done <<< "$HITS"
    printf '%s' "$n"
}

# try <version> <soaked|early>: can this release be built on? Sets PICK_DIGEST and PICK_VERSION.
# SKIPPED counts the soaked releases that were passed over for a reason that needs a person.
try() {
    local v="$1" rc=0
    image "$v" || rc=$?
    [ "$rc" != 3 ] || die "could not read ${IMAGE}:${v} - not deciding without it"
    if [ "$rc" = 2 ]; then
        warn "release ${v} has no image ${IMAGE}:${v} - passed over"
    elif [ "$LABEL" != "$v" ] && ! { version_ok "$LABEL" && [ "${LABEL%%-*}" = "$v" ]; }; then
        warn "${IMAGE}:${v} calls itself '$(clean "$LABEL")' - passed over"
    elif [ "$2" = soaked ] && [ -n "$CREATED" ] && [ "$CREATED" -gt "$CUTOFF" ]; then
        warn "${IMAGE}:${v} was built again after its release - it waits from then on"
        return 1
    else
        PICK_DIGEST="$DIGEST" PICK_VERSION="$LABEL"
        return 0
    fi
    [ "$2" != soaked ] || SKIPPED=$((SKIPPED + 1))
    return 1
}

finish() { # <digest> <version> <why>
    {
        echo "digest=$1"
        echo "version=$2"
        echo "shipped-digest=${SHIPPED_DIGEST}"
    } >> "${GITHUB_OUTPUT:-/dev/stdout}"
    echo "::notice::upstream: shipping ${SHIPPED_VERSION:-nothing}, ${PROMOTED_TAG} is ${PROMOTED} -> $2 ($3)"
    exit 0
}

main() {
    local rc now rows v at soaked='' early='' listed='' best n total

    : "${IMAGE:?}" "${RELEASES_REPO:?}" "${SHIPPED_IMAGE:?}" "${DIGEST_ANNOTATION:?}" "${PROMOTED_TAG:?}"
    # 0 would adopt every release within a day of its publication. That is what ADOPT is for.
    [[ "${SOAK_DAYS:-}" =~ ^[1-9][0-9]?$ ]] || die "soak-days must be a whole number from 1 to 99, not '$(clean "${SOAK_DAYS:-}")'"
    now="${NOW:-$(date -u +%s)}"
    CUTOFF=$(( now - SOAK_DAYS * 86400 ))
    PICK_DIGEST='' PICK_VERSION='' SKIPPED=0 HITS=''

    # What we ship.
    rc=0
    inspect "$SHIPPED_IMAGE" --raw || rc=$?
    SHIPPED_DIGEST='' SHIPPED_VERSION=''
    if [ "$rc" = 0 ]; then
        SHIPPED_DIGEST="$(jq -r --arg a "$DIGEST_ANNOTATION" '.annotations[$a] // ""' <<< "$OUT")"
        SHIPPED_VERSION="$(jq -r '.annotations["org.opencontainers.image.version"] // ""' <<< "$OUT")"
        if [[ ! "$SHIPPED_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || ! version_ok "$SHIPPED_VERSION"; then
            [ "${ADOPT:-}" = true ] \
                || die "${SHIPPED_IMAGE} does not say which upstream it was built from (digest '$(clean "$SHIPPED_DIGEST")', version '$(clean "$SHIPPED_VERSION")'). A manual run with adopt gets past this"
            SHIPPED_DIGEST='' SHIPPED_VERSION=''
        fi
    elif [ "$rc" = 3 ] && [ "${ADOPT:-}" != true ]; then
        die "could not read ${SHIPPED_IMAGE}, so what is published now is unknown. Before a first publish GHCR answers 'denied': a manual run with adopt gets past that"
    fi

    # What upstream promotes.
    image "$PROMOTED_TAG" || die "could not read ${IMAGE}:${PROMOTED_TAG}"
    PROMOTED="$LABEL"
    local promoted_digest="$DIGEST" promoted_created="$CREATED"
    version_ok "$PROMOTED" || die "${IMAGE}:${PROMOTED_TAG} has no usable version label (got '$(clean "$PROMOTED")')"

    if [ "${ADOPT:-}" = true ]; then
        finish "$promoted_digest" "$PROMOTED" "adopted by hand, without a wait"
    fi

    # Upstream's stable releases, newest version first. By version and not by date, because older
    # release lines still get updates. One page reaches back much further than any wait.
    api "repos/${RELEASES_REPO}/releases?per_page=100" || die "could not read ${RELEASES_REPO}'s releases"
    rows="$(jq -r '.[] | select((.draft or .prerelease) | not) | [.tag_name // "", .published_at // ""] | @tsv' <<< "$BODY" | sed 's/^v//' | sort -rV)"
    while IFS=$'\t' read -r v at; do
        version_ok "$v" || continue
        listed+="${v}"$'\n'
        at="$(epoch "$at")"
        [ -n "$at" ] || continue
        if newer "$v" "$PROMOTED"; then continue; fi
        if [ -n "$SHIPPED_VERSION" ] && ! newer "$v" "$SHIPPED_VERSION"; then continue; fi
        if [ "$at" -le "$CUTOFF" ]; then
            soaked+="${v}"$'\n'
        else
            early="${v}"$'\n'"${early}"     # oldest first
            echo "${v} is $(( (now - at) / 3600 ))h of $(( SOAK_DAYS * 24 ))h old"
        fi
    done <<< "$rows"
    [ -n "$listed" ] || die "${RELEASES_REPO} lists no stable release"

    while IFS= read -r v; do
        [ -n "$v" ] || continue
        if try "$v" soaked; then break; fi
    done <<< "$soaked"
    best="$PICK_VERSION"

    # An advisory shortens the wait only if the release picked above does not fix it already. Of the
    # releases that fix the most, the oldest is taken.
    if [ -n "${ADVISORY_PACKAGE:-}" ] && [ -n "$SHIPPED_VERSION" ] && [ -n "$early" ]; then
        advisory_ranges
        while IFS= read -r v; do
            if [ -n "$v" ] && affected "$SHIPPED_VERSION" "$v"; then HITS+="${v}"$'\n'; fi
        done <<< "$RANGES"
        if [ -n "$HITS" ]; then
            total="$(grep -c . <<< "$HITS")"
            n=0
            [ -z "$best" ] || n="$(fixes "$best")"
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                if [ -n "$best" ] && ! newer "$v" "$best"; then continue; fi
                if [ "$(fixes "$v")" -gt "$n" ] && try "$v" early; then n="$(fixes "$v")"; fi
            done <<< "$early"
            if [ "$PICK_VERSION" != "$best" ]; then
                finish "$PICK_DIGEST" "$PICK_VERSION" "no wait: fixes ${n} of ${total} advisories that affect ${SHIPPED_VERSION}"
            fi
            if [ "$n" != "$total" ]; then
                warn "${SHIPPED_VERSION} is affected by ${total} advisories. ${best:-Staying on it} fixes ${n}, and no newer release that can be built on fixes more"
                while IFS= read -r v; do
                    if [ -n "$v" ] && affected "${best:-$SHIPPED_VERSION}" "$v"; then echo "  not fixed yet: affects ${v}"; fi
                done <<< "$HITS"
            fi
        fi
    fi

    # The promoted image without a release page. Normal for some hours after a release, and nothing
    # without a page is ever chosen. If it lasts, later releases may lack one too, and this would wait
    # for them for ever: so it turns red, unless there is something to adopt anyway.
    if ! grep -qxF -e "$PROMOTED" -e "${PROMOTED%%-*}" <<< "$listed" && [ "$PROMOTED" != "$SHIPPED_VERSION" ]; then
        if [ -z "$PICK_VERSION" ] && [ -n "$promoted_created" ] && [ "$promoted_created" -le "$CUTOFF" ]; then
            die "${IMAGE}:${PROMOTED_TAG} is ${PROMOTED}, and ${RELEASES_REPO} still has no release for it. Look at why before adopting it by hand"
        fi
        warn "${PROMOTED} has no release page in ${RELEASES_REPO} yet, so it cannot be chosen"
    fi

    [ -z "$PICK_VERSION" ] || finish "$PICK_DIGEST" "$PICK_VERSION" "newest release that is at least ${SOAK_DAYS} days old"

    # Nothing to adopt. Is staying where we are fine?
    [ -n "$SHIPPED_DIGEST" ] || die "nothing is published yet, and no release is old enough. Wait, or run by hand with adopt"
    [ "$SKIPPED" = 0 ] || die "every release that is old enough was passed over (see the warnings), so ${SHIPPED_VERSION} stays"
    if newer "$SHIPPED_VERSION" "$PROMOTED"; then
        die "${IMAGE}:${PROMOTED_TAG} went back to ${PROMOTED}, below the ${SHIPPED_VERSION} we ship. Upstream may have withdrawn it. A run with adopt follows upstream down"
    fi
    if [ "$PROMOTED" = "$SHIPPED_VERSION" ] && [ "$promoted_digest" != "$SHIPPED_DIGEST" ]; then
        die "${IMAGE}:${PROMOTED_TAG} is a different image that calls itself ${PROMOTED}, the version we ship. Look at why before adopting it by hand"
    fi
    rc=0
    inspect "${IMAGE}@${SHIPPED_DIGEST}" --raw || rc=$?
    [ "$rc" = 0 ] || die "the upstream image we ship (${SHIPPED_VERSION}, ${SHIPPED_DIGEST}) can no longer be read, and nothing newer is old enough"
    finish "$SHIPPED_DIGEST" "$SHIPPED_VERSION" "nothing newer is old enough"
}

# Sourced by test/run.sh for the helpers above.
[ "${BASH_SOURCE[0]}" != "$0" ] || main
