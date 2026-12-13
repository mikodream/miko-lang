#!/usr/bin/env bash
# Local proof of release.yml's tag decision, run against the same inputs the
# workflow sees. Three cases, each with the outcome the workflow should produce.
#
# This exists because the branch is four-way and only one arm is exercised on a
# normal release. A shell condition that is never entered is a condition nobody
# has read.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# The version the workflow reads, using the same sed expression.
version=$(sed -n 's/^set(MIKO_VERSION "\(.*\)")$/\1/p' CMakeLists.txt | head -n1)
if [ -z "$version" ]; then echo "FAIL: could not read MIKO_VERSION"; exit 1; fi
echo "CMakeLists version: $version"
echo

fail=0

decide() {
    # decide <label> <ref_type> <ref_name> <allow_untagged> <expected tag or '!' for refuse>
    local label="$1" ref_type="$2" ref_name="$3" allow="$4" expected="$5"
    local tag source
    if [ "${ref_type}" = "tag" ]; then
        tag="${ref_name}"
        source="the pushed tag"
    elif [ "$allow" = "true" ]; then
        tag="v${version}-999"
        source="emergency rebuild"
    else
        printf '%-46s REFUSED\n' "$label"
        if [ "$expected" = "!" ]; then return 0; else return 1; fi
    fi

    # The prefix check from the workflow.
    local ok=1
    case "$tag" in
        "v${version}"|"v${version}-"*) ok=0 ;;
        *) ok=1 ;;
    esac

    if [ "$ok" -eq 0 ]; then
        printf '%-46s tag=%-16s source=%s\n' "$label" "$tag" "$source"
        [ "$expected" = "$tag" ] || { echo "  expected $expected"; return 1; }
    else
        printf '%-46s REFUSED (tag does not name version %s)\n' "$label" "$version"
        [ "$expected" = "!" ] || { echo "  expected $expected"; return 1; }
    fi
    return 0
}

decide "push tag v${version}"                    tag  "v${version}"        false "v${version}"      || fail=1
decide "push tag v${version}-7 (build suffix)"   tag  "v${version}-7"      false "v${version}-7"    || fail=1
decide "push tag v${version}.9 (wrong version)"  tag  "v${version}.9"      false "!"                || fail=1
decide "push tag unrelated-v1"                   tag  "unrelated-v1"       false "!"                || fail=1
decide "dispatch, no tag, no allow_untagged"     ""   ""                   false "!"                || fail=1
decide "dispatch, no tag, allow_untagged=true"   ""   ""                   true  "v${version}-999"  || fail=1

echo
if [ "$fail" -eq 0 ]; then echo "all six tag decisions behave as declared"; else echo "FAILURES above"; fi
exit "$fail"
