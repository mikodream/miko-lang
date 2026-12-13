#!/usr/bin/env bash
# A local copy of the release workflows' changelog classification, run against
# this repository's real history so the regexes are checked against commits
# rather than against a fixture.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

range="${1:-HEAD~60..HEAD}"
echo "range: $range"
echo

emit() {
    local title="$1"; shift
    local pattern="$1"; shift
    local lines
    lines=$(git log --no-merges --pretty='%s' "$range" | grep -E "$pattern" || true)
    if [ -z "$lines" ]; then return; fi
    echo "### ${title}"
    echo ""
    echo "$lines" | sed 's/^/- /'
    echo ""
}

emit "Fixes"         '^fix(\([^)]*\))?:'
emit "Features"      '^feat(\([^)]*\))?:'
emit "Performance"   '^perf(\([^)]*\))?:'
emit "Tests"         '^test(\([^)]*\))?:'
emit "Documentation" '^docs(\([^)]*\))?:'
emit "Other"         '^(chore|build|ci|refactor|style)(\([^)]*\))?:'

others=$(git log --no-merges --pretty='%s' "$range" \
    | grep -vE '^(fix|feat|perf|test|docs|chore|build|ci|refactor|style)(\([^)]*\))?:' || true)
if [ -n "$others" ]; then
    echo "### Unclassified"
    echo ""
    echo "$others" | sed 's/^/- /'
fi
