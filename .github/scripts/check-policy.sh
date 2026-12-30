#!/usr/bin/env bash
# The wait for image updates is one policy, but GitHub makes each workflow and action spell out its own
# default. This fails when they disagree, so a change of the policy cannot reach only half the updates.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

default_of() { # <file> <input>
    local v
    v="$(sed -nE "/^ +$2:\$/,/^ +default:/s/^ +default: *'?([0-9]+)'?\$/\\1/p" "$1")"
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "::error file=$1::no whole number as the default of $2" >&2; return 1; }
    printf '%s' "$v"
}
soak="$(default_of .github/workflows/dependabot-auto-merge.yml docker-soak-days)"
release="$(default_of upstream-release/action.yml soak-days)"
stale="$(default_of .github/workflows/dependabot-stale.yml stale-days)"
echo "base-image updates wait ${soak} days, upstream releases ${release}; PRs are reported after ${stale}"

fail=0
err() { echo "::error::$*"; fail=1; }
(( soak >= 1 )) || err "the default wait must be at least 1 day"
(( soak == release )) || err "docker-soak-days (${soak}) and upstream-release's soak-days (${release}) must be equal"
(( stale > soak + 1 )) || err "stale-days (${stale}) must be above the wait plus a day of schedule lag, or every normal wait is reported"
(( stale < 7 )) || err "stale-days (${stale}) must be below Dependabot's weekly interval"
exit "$fail"
