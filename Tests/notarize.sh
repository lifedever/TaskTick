#!/bin/bash
# Exercise the distribution gate without sending a build to Apple.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/notarize.sh"
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT

xcrun() {
  echo "$*" >> "$sandbox/calls"
  if [[ $1 == notarytool && $2 == submit ]]; then
    case "$scenario" in
      transport) return 1 ;;
      rejected) echo '{"id":"test","status":"Invalid"}' ;;
      *) echo '{"id":"test","status":"Accepted"}' ;;
    esac
  elif [[ $1 == stapler && $2 == "$scenario" ]]; then
    return 1
  fi
}
spctl() {
  echo "$*" >> "$sandbox/calls"
  [[ "$scenario" != denied ]] || return 1
  if [[ "$scenario" == adhoc ]]; then echo "source=Developer ID"; else echo "source=Notarized Developer ID"; fi
}

for scenario in transport rejected staple validate denied adhoc accepted; do
  : > "$sandbox/calls"
  # errexit must work inside notarize even when a caller checks the result.
  if notarize "$sandbox/upload.zip" "$sandbox/TaskTick.app" > "$sandbox/log" 2>&1; then
    [[ "$scenario" == accepted ]]
    grep -q -- '-t exec' "$sandbox/calls"
    notarize "$sandbox/image.dmg" "$sandbox/image.dmg"
    grep -q -- '-t open' "$sandbox/calls"
  else
    [[ "$scenario" != accepted ]]
    if [[ "$scenario" == rejected ]]; then
      grep -q 'notarytool log test' "$sandbox/calls"
      ! grep -q 'stapler' "$sandbox/calls" || exit 1
    fi
  fi
  echo "PASS $scenario"
done
for args in "--yes --build-only" "--yes --notarize-only" "--build-only --notarize-only"; do
  if bash "$root/scripts/release.sh" 1.0 $args > "$sandbox/log" 2>&1; then exit 1; fi
  grep -q 'Choose exactly one' "$sandbox/log"
  echo "PASS $args"
done
