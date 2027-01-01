#!/usr/bin/env bash
# Runs the "Auto-merge release PRs" script of release-please.yml against a stubbed gh.
# WORKFLOW=<file> tests another version of the workflow.
set -euo pipefail

workflow=${WORKFLOW:-$(dirname "$0")/../.github/workflows/release-please.yml}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# The step's `run: |` block, without its indentation.
awk '
  /^      - name: / { step = ($0 == "      - name: Auto-merge release PRs") }
  step && /^        run: \|$/ { run = 1; next }
  run && /[^ ]/ && !/^          / { exit }
  run { print substr($0, 11) }
' "$workflow" > "$tmp/script"
[ -s "$tmp/script" ] || { echo "no auto-merge script in $workflow"; exit 1; }

# The state is $STATE/prs.json, an array of PRs with gh's field names, plus:
#   indexed     whether the search index has the PR yet (default true)
#   unreadable  how many reads by number fail first
#   mutation    the error enablePullRequestAutoMerge answers with
#   checks      the output of a failing `gh pr checks`
# Every write is logged to $STATE/writes.
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cmd="$1 $2"; shift 2
number=
case "${1:-}" in [0-9]*) number=$1; shift ;; esac
json='' jq=. label='' base='' id='' method='' limit=30 rest=()
while [ $# -gt 0 ]; do
  case "$1" in
    --json) json=$2; shift 2 ;;
    --jq) jq=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --base) base=$2; shift 2 ;;
    --limit) limit=$2; shift 2 ;;
    --repo) [ "$2" = o/r ]; shift 2 ;;
    --state) [ "$2" = open ]; shift 2 ;;
    -f) case "$2" in id=*) id=${2#id=} ;; method=*) method=${2#method=} ;; esac; shift 2 ;;
    *) rest+=("$1"); shift ;;
  esac
done
pr() { jq -r --arg n "$number" --arg id "$id" ".[] | select((.number | tostring) == \$n or .id == \$id) | $1" "$STATE/prs.json"; }
fields='with_entries(select(.key as $k | $json | split(",") | index($k)))'
[ "$cmd" = "pr checks" ] || [ "$GH_TOKEN" = app ] || { echo "wrong token for $cmd" >&2; exit 1; }
case "$cmd" in
  "pr list")
    # With --label gh uses the search index; without it, the repository's own list.
    jq --arg json "$json" --arg label "$label" --arg base "$base" --argjson limit "$limit" "
      [.[] | select(.state == \"OPEN\" and .baseRefName == \$base)
        | select(\$label == \"\" or (.indexed != false and any(.labels[]; .name == \$label)))]
      | .[:\$limit] | map($fields)" "$STATE/prs.json" | jq -r "$jq" ;;
  "pr view")
    reads=$(cat "$STATE/reads-$number" 2>/dev/null || echo 0)
    echo $((reads + 1)) > "$STATE/reads-$number"
    if [ "$reads" -lt "$(pr '.unreadable // 0')" ] || [ -z "$(pr .id)" ]; then
      echo "GraphQL: Could not resolve to a PullRequest" >&2; exit 1
    fi
    pr . | jq --arg json "$json" "$fields" | jq -r "$jq" ;;
  "api graphql")
    error=$(pr '.mutation // empty')
    [ -z "$error" ] || { echo "gh: $error" >&2; exit 1; }
    echo "auto $(pr .number) $method" >> "$STATE/writes" ;;
  "pr checks")
    [ "$GH_TOKEN" = checks ] || { echo "checks read with the wrong token"; exit 1; }
    [ "${rest[*]}" = --required ] || { echo "not only required checks"; exit 1; }
    out=$(pr '.checks // empty')
    [ -z "$out" ] || { echo "$out"; exit 1; } ;;
  "pr merge") echo "merge $number ${rest[*]}" >> "$STATE/writes" ;;
  *) echo "stub: unexpected gh $cmd" >&2; exit 1 ;;
esac
STUB
printf '#!/bin/sh\n' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/gh" "$tmp/bin/sleep"

# pr <number> [<jq object to merge in>]: a labelled, open release PR.
pr() {
  jq -nc --argjson n "$1" "{number: \$n, id: \"id\(\$n)\", state: \"OPEN\", baseRefName: \"main\",
    headRefName: \"release-please--branches--main--components--c\(\$n)\", headRefOid: \"sha\(\$n)\",
    isCrossRepository: false, autoMergeRequest: null, labels: [{name: \"autorelease: pending\"}]} + (${2:-{\}})"
}

failures=0
# check <name> <PRs release-please reported> <exit code> <writes, joined by ;> <text in the output> [<pr>...]
check() {
  local name=$1 reported=$2 want_code=$3 want_writes=$4 want_text=$5 code=0 writes
  shift 5
  export STATE="$tmp/state"
  rm -rf "$STATE"; mkdir "$STATE"; : > "$STATE/writes"
  printf '%s\n' "$@" | jq -s . > "$STATE/prs.json"
  PATH="$tmp/bin:$PATH" GH_TOKEN=app CHECKS_TOKEN=checks REPO=o/r BASE=main METHOD="${METHOD:-SQUASH}" \
    PRS_CREATED="${PRS_CREATED:-$([ -n "$reported" ] && echo true || echo false)}" RP_PRS="$reported" \
    bash -e "$tmp/script" > "$STATE/out" 2>&1 || code=$?
  writes=$(paste -sd ';' "$STATE/writes")
  if [ "$code" = "$want_code" ] && [ "$writes" = "$want_writes" ] && [[ "$(< "$STATE/out")" == *"$want_text"* ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    echo "     exit $code, want $want_code; writes '$writes', want '$want_writes'; output (want '$want_text'):"
    sed 's/^/     | /' "$STATE/out"
    failures=$((failures + 1))
  fi
}

clean='mutation: "Pull request Pull request is in clean status"'
on='autoMergeRequest: {mergeMethod: "SQUASH"}'

# PRs this run touched
check "new PR, search index lags" "436" 0 "auto 436 SQUASH" "#436: auto-merge on" "$(pr 436 '{indexed: false}')"
check "new PR, label not visible yet" "1" 0 "auto 1 SQUASH" "" "$(pr 1 '{labels: []}')"
check "new PR, first reads fail" "1" 0 "auto 1 SQUASH" "" "$(pr 1 '{unreadable: 2, labels: []}')"
check "new PR, never readable" "1" 1 "" "::error::#1" "$(pr 1 '{unreadable: 99, labels: []}')"
check "auto-merge already on" "1" 0 "" "#1: auto-merge already on" "$(pr 1 "{$on}")"
check "already merged" "1" 0 "" "#1: already merged" "$(pr 1 '{state: "MERGED"}')"
check "closed" "1" 1 "" "::error::#1" "$(pr 1 '{state: "CLOSED"}')"
check "several" "1 2" 0 "auto 1 SQUASH;auto 2 SQUASH" "" "$(pr 1 '{indexed: false}')" "$(pr 2 '{indexed: false}')"
check "several, one fails, the rest still handled" "1 2" 1 "auto 2 SQUASH;auto 3 SQUASH" "::error::#1" \
  "$(pr 1 '{mutation: "Auto merge is not allowed for this repository"}')" "$(pr 2)" "$(pr 3)"
PRS_CREATED=true check "reported without a number" "" 1 "" "::error::release-please created or updated"
METHOD=REBASE check "merge method" "1" 0 "auto 1 REBASE" "" "$(pr 1)"
METHOD=bogus check "bad merge method" "1" 1 "" "::error::merge-method" "$(pr 1)"

# Already clean: merged directly
check "clean, required checks passed" "1" 0 "merge 1 --squash --match-head-commit sha1" "#1: merged" "$(pr 1 "{$clean}")"
check "clean, no required checks" "1" 0 "merge 1 --squash --match-head-commit sha1" "" \
  "$(pr 1 "{$clean, checks: \"no required checks reported on the 'x' branch\"}")"
check "clean, required check not passed" "1" 1 "" "build  pending" "$(pr 1 "{$clean, checks: \"build  pending\"}")"
check "unstable, required checks passed" "1" 0 "merge 1 --squash --match-head-commit sha1" "" \
  "$(pr 1 '{mutation: "Pull request is in unstable status"}')"

# Safeguards on a reported PR
check "reported, from a fork" "1" 1 "" "::error::#1" "$(pr 1 '{isCrossRepository: true}')"
check "reported, other branch" "1" 1 "" "::error::#1" "$(pr 1 '{headRefName: "feature"}')"
check "reported, other base" "1" 1 "" "::error::#1" "$(pr 1 '{baseRefName: "next"}')"

# Older open release PRs
check "none" "" 0 "" ""
check "older PR, nothing reported" "" 0 "auto 7 SQUASH" "" "$(pr 7)"
check "older PR beside a new one" "8" 0 "auto 8 SQUASH;auto 7 SQUASH" "" "$(pr 8 '{indexed: false}')" "$(pr 7)"
check "older clean PR" "" 0 "merge 7 --squash --match-head-commit sha7" "" "$(pr 7 "{$clean}")"
check "older PR fails" "" 1 "" "::error::#7" "$(pr 7 '{mutation: "Resource not accessible by integration"}')"
mapfile -t others < <(for n in $(seq 100 139); do pr "$n" '{headRefName: "feature", labels: []}'; done)
check "older PR behind 40 other PRs" "" 0 "auto 7 SQUASH" "" "${others[@]}" "$(pr 7)"
check "not ours: fork, other branch, no label, other base, already on, closed" "" 0 "" "" \
  "$(pr 1 '{isCrossRepository: true}')" "$(pr 2 '{headRefName: "feature"}')" "$(pr 3 '{labels: []}')" \
  "$(pr 4 '{baseRefName: "next"}')" "$(pr 5 "{$on}")" "$(pr 6 '{state: "CLOSED"}')"

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
