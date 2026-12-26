#!/bin/bash
# Sourced by release.sh with errexit, nounset and pipefail.
TEAM_ID=8KAH2JNPQ2
NOTARY_PROFILE=AppStoreConnect

find_distribution_identity() {
  SIGN_ID=$(security find-identity -v -p codesigning | awk -v team="($TEAM_ID)\"" \
    '!found && index($0, "\"Developer ID Application: ") && index($0, team) {print $2; found=1}')
  if [ -z "$SIGN_ID" ]; then
    echo "No Developer ID Application identity for team $TEAM_ID" >&2
    return 1
  fi
}

sign_application() {
  local app="$1" arch="$2" binary lib source rp paths
  for binary in "$app/Contents/cli/tasktick" "$app/Contents/MacOS/TaskTick"; do
    test "$(lipo -archs "$binary")" = "$arch" || { echo "Wrong architecture: $binary" >&2; return 1; }
    # SwiftPM may link compatibility dylibs not supplied by macOS 14.
    paths="$(otool -l "$binary" | awk '$1=="path" {print $2}')"
    for lib in $(otool -L "$binary" | awk '$1 ~ /^@rpath\// {sub("@rpath/", "", $1); print $1}'); do
      source=""
      while IFS= read -r rp; do
        case "$rp" in /usr/lib/*|/System/*|@*) continue ;; esac
        if [ -f "$rp/$lib" ]; then source="$rp/$lib"; break; fi
      done <<< "$paths"
      [ -n "$source" ] || { echo "Missing $lib for $binary" >&2; return 1; }
      lipo "$source" -thin "$arch" -output "$(dirname "$binary")/$lib"
      codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$(dirname "$binary")/$lib"
    done
    while IFS= read -r rp; do
      case "$rp" in /usr/lib/*|/System/*|@*|"") continue ;; esac
      install_name_tool -delete_rpath "$rp" "$binary"
    done <<< "$paths"
  done
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$app/Contents/cli/tasktick"
  codesign --force --options runtime --timestamp --entitlements "$PROJECT_ROOT/scripts/TaskTick.entitlements" --sign "$SIGN_ID" "$app"
  codesign --verify --strict --verbose "$app/Contents/cli/tasktick"
  codesign --verify --deep --strict --verbose "$app"
}

notarize() {
  local upload="$1" target="$2" result="$1.plist" status id assessment
  echo "Submitting $target for notarization"
  if ! xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" --wait --output-format plist > "$result"; then
    cat "$result" >&2
    return 1
  fi
  id="$(plutil -extract id raw "$result")" || return 1
  status="$(plutil -extract status raw "$result")" || return 1
  echo "$id $status"
  if [ "$status" != Accepted ]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2
    return 1
  fi
  xcrun stapler staple -q "$target" || return 1
  xcrun stapler validate -q "$target" || return 1
  if [[ "$target" == *.app ]]; then
    assessment="$(spctl -a -vv -t exec "$target" 2>&1)" || { echo "$assessment" >&2; return 1; }
  else
    assessment="$(spctl -a -vv -t open --context context:primary-signature "$target" 2>&1)" || { echo "$assessment" >&2; return 1; }
  fi
  echo "$assessment"
  grep -Fq "source=Notarized Developer ID" <<< "$assessment" || return 1
}
