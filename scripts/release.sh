#!/usr/bin/env bash
# Builds CornControl.app for distribution: Release archive, signed with a Developer ID Application
# identity, hardened runtime and a secure timestamp on every binary (app, agent, daemon), then
# `codesign --verify --deep --strict` and `spctl --assess` (rejected until notarized; that's expected).
# Notarizes and staples only when all three notary variables are set; otherwise it stops after the
# signed build and says notarization was skipped.
#
# Output in OUT: CornControl.app and, when notarized, CornControl.zip made from the stapled app (the
# upload to Apple is a separate zip that is deleted). Without notarization the zip is
# CornControl-unnotarized.zip instead. Zips from an earlier run are removed first.
#
#   scripts/release.sh
#
# Environment (all optional):
#   SIGN_IDENTITY       codesign identity, a name (prefix) or its SHA-1 (default "Developer ID Application").
#                       The script looks it up and takes the Developer ID path (export, notarization)
#                       when the certificate is a Developer ID Application one, however it was named.
#                       For a local check only, "-" signs ad-hoc (the production daemon then refuses
#                       every client) and an Apple Development identity works by full name or SHA-1;
#                       neither can be notarized.
#   DEVELOPMENT_TEAM    Team ID (default: DEVELOPMENT_TEAM in project.yml, else the one in a Developer ID
#                       identity's name). The script checks that app, agent and daemon share one team.
#   SIGN_KEYCHAIN       keychain holding the identity when it isn't in the user's search list. It is
#                       added to the front of that list for the run (archive and export both need it)
#                       and the list is put back afterwards. The script never unlocks a keychain.
#                       The search list belongs to the whole user account: while the script runs, other
#                       processes see the extra keychain too, and a SIGKILL skips the restore (check
#                       `security list-keychains -d user` afterwards). If the list can't be read, or
#                       reads as empty, the script stops before changing it.
#   NOTARY_KEY          path to an App Store Connect API key (.p8) for notarytool,
#   NOTARY_KEY_ID       its key ID,
#   NOTARY_ISSUER       and its issuer ID. Never commit any of these.
#   OUT                 output folder (default .build/release).
set -euo pipefail
# SIGN_KEYCHAIN is relative to where the script was started, not to the repository.
sign_keychain="${SIGN_KEYCHAIN:-}"
[[ "$sign_keychain" == "~" || "$sign_keychain" == "~/"* ]] && sign_keychain="$HOME${sign_keychain:1}"
[[ -z "$sign_keychain" || "$sign_keychain" == /* ]] || sign_keychain="$PWD/$sign_keychain"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
out="${OUT:-$root/.build/release}"
identity="${SIGN_IDENTITY:-Developer ID Application}"
archive="$out/CornControl.xcarchive"
app="$out/CornControl.app"
zip="$out/CornControl.zip"
unnotarized_zip="$out/CornControl-unnotarized.zip"
upload_zip="$out/CornControl-upload.zip"
fail() { echo "release: $*" >&2; exit 1; }

command -v xcodegen >/dev/null || fail "xcodegen missing (brew install xcodegen)"

# SIGN_KEYCHAIN goes on the user's keychain search list for the run, so both the archive's codesign and
# the export find the identity; the original list is restored on exit, also after a failure.
saved_keychains=()
restore_keychains=0
restore_search_list() {
  if (( restore_keychains )); then
    security list-keychains -d user -s ${saved_keychains[@]+"${saved_keychains[@]}"} \
      || echo "release: could not restore the keychain search list" >&2
  fi
}
# On exit, also after a failure: the search list is restored first, then the upload zip (the app before
# stapling) is removed from OUT. A failed removal is reported and never stops the restore.
on_exit() {
  restore_search_list
  if [[ -e "$upload_zip" ]] && ! rm -f "$upload_zip"; then
    echo "release: could not remove the upload zip $upload_zip" >&2
  fi
  return 0
}
trap on_exit EXIT
# One keychain path in a form that compares: `~` expanded, symlinks resolved (unchanged if it doesn't exist).
canonical_keychain() {
  local path="$1"
  [[ "$path" == "~" || "$path" == "~/"* ]] && path="$HOME${path:1}"
  realpath "$path" 2>/dev/null || printf '%s\n' "$path"
}
if [[ -n "$sign_keychain" && "$identity" != "-" ]]; then
  [[ -f "$sign_keychain" ]] || fail "SIGN_KEYCHAIN \"$SIGN_KEYCHAIN\" is not a file"
  # Save the list before touching it; restoring an empty or partial save would leave the account without it.
  listing="$(security list-keychains -d user)" \
    || fail "can't read the keychain search list; it was left unchanged"
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line#\"}"; line="${line%\"}"
    [[ -n "$line" ]] && saved_keychains+=("$line")
  done <<<"$listing"
  (( ${#saved_keychains[@]} )) || fail "the keychain search list reads as empty; it was left unchanged"
  wanted="$(canonical_keychain "$sign_keychain")"
  in_list=0
  for k in "${saved_keychains[@]}"; do [[ "$(canonical_keychain "$k")" == "$wanted" ]] && in_list=1; done
  if (( ! in_list )); then
    restore_keychains=1
    security list-keychains -d user -s "$sign_keychain" "${saved_keychains[@]}"
  fi
fi

adhoc=0
developer_id=0
team="${DEVELOPMENT_TEAM:-}"
sign_hash=""
if [[ "$identity" == "-" ]]; then
  adhoc=1
  team=""
else
  # Resolve the identity to one certificate: by SHA-1, or by the start of its name (`Developer ID Application`
  # matches `Developer ID Application: Name (TEAMID)`). Its full name says which kind it is.
  ids="$(security find-identity -v -p codesigning)"
  if [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    match="$(grep -i " $identity \"" <<<"$ids" | head -1 || true)"
  else
    match="$(grep -F "\"$identity" <<<"$ids" | head -1 || true)"
  fi
  [[ -n "$match" ]] || fail "no valid code-signing identity matching \"$identity\" (set SIGN_IDENTITY, or SIGN_IDENTITY=- for ad-hoc)"
  sign_hash="$(sed -nE 's/^ *[0-9]+\) ([0-9A-Fa-f]{40}) ".*/\1/p' <<<"$match")"
  cert_name="$(sed -nE 's/^[^"]*"(.*)"$/\1/p' <<<"$match")"
  [[ -n "$sign_hash" && -n "$cert_name" ]] || fail "can't read the identity line \"$match\""
  [[ "$cert_name" == "Developer ID Application:"* ]] && developer_id=1
  [[ -n "$team" ]] || team="$(sed -nE 's/^ *DEVELOPMENT_TEAM: *"?([A-Z0-9]{10})"? *$/\1/p' project.yml | head -1)"
  if [[ -z "$team" ]] && (( developer_id )); then
    # A Developer ID certificate carries the Team ID in its name: `Developer ID Application: Name (TEAMID)`.
    team="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<<"$cert_name")"
    [[ -n "$team" ]] || fail "no Team ID in \"$cert_name\": set DEVELOPMENT_TEAM"
  fi
  [[ -z "$team" || "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "DEVELOPMENT_TEAM \"$team\" isn't a Team ID"
fi

notarize=0
if [[ -n "${NOTARY_KEY:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]]; then
  notarize=1
  (( developer_id )) || fail "notarization needs a Developer ID Application identity, not \"$identity\""
fi

team_text="${team:-taken from the identity}"
(( adhoc )) && team_text="none (ad-hoc)"
echo "release: identity \"${cert_name:-$identity}\" ${sign_hash:+($sign_hash) }team $team_text, output $out"
rm -rf "$archive" "$app" "$zip" "$unnotarized_zip" "$upload_zip"
mkdir -p "$out"
xcodegen generate --quiet

sign_flags="--timestamp"
sign_with="-"
if (( ! adhoc )); then sign_with="$sign_hash"; else sign_flags=""; fi
xcodebuild -project CornControl.xcodeproj -scheme CornControl -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" -derivedDataPath "$root/.build/xcode-release" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$sign_with" DEVELOPMENT_TEAM="$team" \
  OTHER_CODE_SIGN_FLAGS="$sign_flags" ENABLE_HARDENED_RUNTIME=YES -quiet archive

if (( developer_id )); then
  options="$out/ExportOptions.plist"
  cat >"$options" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>$sign_hash</string>
  <key>teamID</key><string>$team</string>
</dict>
</plist>
PLIST
  xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" -exportPath "$out" -quiet
else
  # Not a Developer ID identity: there is nothing to export for distribution, take the archived app as signed.
  ditto "$archive/Products/Applications/CornControl.app" "$app"
fi
[[ -d "$app" ]] || fail "no app in $out"

codesign --verify --deep --strict --verbose=2 "$app"

# Every binary that runs: hardened runtime, and unless ad-hoc a secure timestamp and one team for all of
# them (the production daemon only accepts clients of its own team).
app_team=""
(( adhoc )) || app_team="$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
if (( ! adhoc )); then
  [[ "$app_team" =~ ^[A-Z0-9]{10}$ ]] || fail "CornControl.app has no Team ID in its signature"
  [[ -z "$team" || "$app_team" == "$team" ]] || fail "CornControl.app is signed by team $app_team, not $team"
fi
for bin in "$app" "$app/Contents/Library/LoginItems/CornControlAgent.app" "$app/Contents/MacOS/corn-controld"; do
  info="$(codesign -dv --verbose=4 "$bin" 2>&1)"
  name="${bin#"$out/"}"
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$info" || fail "$name: no hardened runtime"
  if (( ! adhoc )); then
    grep -q '^Timestamp=' <<<"$info" || fail "$name: no secure timestamp"
    grep -q "^TeamIdentifier=$app_team\$" <<<"$info" || fail "$name: not signed by team $app_team"
  fi
  echo "release: $name: $(grep -E '^(Identifier|CodeDirectory|Authority|Timestamp|TeamIdentifier|Runtime Version)' <<<"$info" | grep -Ev 'Authority=(Apple Root CA|Apple Worldwide|Developer ID Certification)' | tr '\n' ';')"
done

if spctl --assess --type execute -vv "$app" 2>&1; then
  echo "release: spctl accepts the app"
else
  echo "release: spctl rejects the app (expected before notarization)"
fi

if (( ! notarize )); then
  echo "release: notarization skipped (set NOTARY_KEY, NOTARY_KEY_ID and NOTARY_ISSUER to notarize)"
  ditto -c -k --keepParent "$app" "$unnotarized_zip"
  echo "release: signed app in $app, unnotarized zip in $unnotarized_zip (Gatekeeper rejects it on other Macs)"
  exit 0
fi

# Apple gets its own zip; the one we ship is made only once the ticket is stapled into the app, so it
# opens offline. A failure before that leaves no zip in OUT.
ditto -c -k --keepParent "$app" "$upload_zip"
xcrun notarytool submit "$upload_zip" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
rm -f "$upload_zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
ditto -c -k --keepParent "$app" "$zip"
echo "release: notarized and stapled app in $app, zip in $zip"
