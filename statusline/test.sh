#!/usr/bin/env bash
# Tests for claude-usage-statusline.sh. Run: bash statusline/test.sh
# Uses throwaway homes; never touches the real ~/.claude.
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/claude-usage-statusline.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
now="$(date +%s)"
good="{\"rate_limits\":{\"five_hour\":{\"used_percentage\":42,\"resets_at\":$((now + 3600))},\"seven_day\":{\"used_percentage\":10,\"resets_at\":$((now + 90000))}}}"
failed=0

new_home() { home="$(mktemp -d "$root/XXXXXX")"; state="$home/.claude/quota-status/current.json"; }
run() { # payload [account]
  mkdir -p "$home/$2"
  printf '{"oauthAccount":{"emailAddress":"%s"}}' "$2" > "$home/$2/.claude.json"
  printf '%s' "$1" | HOME="$home" CLAUDE_CONFIG_DIR="$home/$2" bash "$script"
}
check() { # name jq-filter
  if jq -e "$2" "$state" >/dev/null; then echo "ok   $1"; else echo "FAIL $1"; jq -c . "$state"; failed=1; fi
}

kept='.accounts.a | .available and .five_hour.pct == 42 and .seven_day.pct == 10'

for case in 'no rate_limits|{"model":{"id":"m"}}' 'invalid JSON|{broken'; do
  name="${case%%|*}"; payload="${case#*|}"

  new_home
  run "$good" a >/dev/null
  run "$good" b >/dev/null
  other="$(jq -c .accounts.b "$state")"
  run "$payload" a >/dev/null
  check "$name keeps the last good reading" "$kept"
  check "$name leaves other accounts alone" ".accounts.b == $other"

  new_home
  run "$payload" a >/dev/null
  check "$name with nothing stored records the message" \
    '.accounts.a | .available == false and (.message | length > 0)'
done

# jq prints the first document before failing on the rest.
new_home
run "$good" a >/dev/null
run "${good/42/77}"$'\n{broken' a >/dev/null
check "valid JSON followed by garbage keeps the last good reading" "$kept"

new_home
run $'{}\n{broken' a >/dev/null
check "valid JSON followed by garbage is reported as invalid JSON" \
  '.accounts.a | .available == false and (.message | test("JSON"))'

new_home
run "$good" a >/dev/null
out="$(run '{broken' a)"
case "$out" in
  *JSON*) echo "ok   invalid JSON is still reported in the terminal" ;;
  *) echo "FAIL invalid JSON is still reported in the terminal: $out"; failed=1 ;;
esac

exit "$failed"
