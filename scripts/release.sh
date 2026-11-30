#!/usr/bin/env bash
# Builds CornControl.app for distribution: Release archive, signed with a Developer ID Application
# identity, hardened runtime and a secure timestamp on every binary (app, agent, daemon), then
# `codesign --verify --deep --strict` and `spctl --assess` (rejected until notarized; that's expected).
# Notarizes and staples only when all three notary variables are set; otherwise it stops after the
# signed build and says notarization was skipped.
#
#   scripts/release.sh
#
# Environment (all optional):
#   SIGN_IDENTITY       codesign identity, a name or its SHA-1 (default "Developer ID Application").
#                       For a local check only, "-" signs ad-hoc (the production daemon then refuses
#                       every client) and an Apple Development identity works by full name or SHA-1;
#                       neither can be notarized.
#   DEVELOPMENT_TEAM    Team ID (default: DEVELOPMENT_TEAM in project.yml, else the one in a Developer ID
#                       identity's name). The script checks that app, agent and daemon share one team.
#   SIGN_KEYCHAIN       keychain to sign from when the identity isn't in the default search list.
#   NOTARY_KEY          path to an App Store Connect API key (.p8) for notarytool,
#   NOTARY_KEY_ID       its key ID,
#   NOTARY_ISSUER       and its issuer ID. Never commit any of these.
#   OUT                 output folder (default .build/release).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
out="${OUT:-$root/.build/release}"
identity="${SIGN_IDENTITY:-Developer ID Application}"
archive="$out/CornControl.xcarchive"
app="$out/CornControl.app"
fail() { echo "release: $*" >&2; exit 1; }

command -v xcodegen >/dev/null || fail "xcodegen missing (brew install xcodegen)"

adhoc=0
team="${DEVELOPMENT_TEAM:-}"
developer_id=0
[[ "$identity" == "Developer ID Application"* ]] && developer_id=1
if [[ "$identity" == "-" ]]; then
  adhoc=1
  team=""
else
  [[ -n "$team" ]] || team="$(sed -nE 's/^ *DEVELOPMENT_TEAM: *"?([A-Z0-9]{10})"? *$/\1/p' project.yml | head -1)"
  if [[ -z "$team" ]] && (( developer_id )); then
    # A Developer ID certificate carries the Team ID in its name: `Developer ID Application: Name (TEAMID)`.
    match="$(security find-identity -v -p codesigning ${SIGN_KEYCHAIN:+"$SIGN_KEYCHAIN"} | grep -F "\"$identity" | head -1 || true)"
    [[ -n "$match" ]] || fail "no valid code-signing identity matching \"$identity\" (set SIGN_IDENTITY, or SIGN_IDENTITY=- for ad-hoc)"
    team="$(sed -nE 's/.*\(([A-Z0-9]{10})\)"$/\1/p' <<<"$match")"
    [[ -n "$team" ]] || fail "no Team ID in \"$match\": set DEVELOPMENT_TEAM"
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
echo "release: identity \"$identity\", team $team_text, output $out"
rm -rf "$archive" "$app"
mkdir -p "$out"
xcodegen generate --quiet

sign_flags="--timestamp"
(( adhoc )) && sign_flags=""
[[ -n "${SIGN_KEYCHAIN:-}" ]] && sign_flags="$sign_flags --keychain $SIGN_KEYCHAIN"
xcodebuild -project CornControl.xcodeproj -scheme CornControl -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" -derivedDataPath "$root/.build/xcode-release" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$team" \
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
  <key>signingCertificate</key><string>Developer ID Application</string>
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
  echo "release: signed app in $app"
  exit 0
fi

zip="$out/CornControl.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
xcrun notarytool submit "$zip" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
echo "release: notarized and stapled app in $app, zip in $zip"
