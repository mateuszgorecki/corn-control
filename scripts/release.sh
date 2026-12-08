#!/usr/bin/env bash
# Builds CornControl.app for distribution: Release archive, signed with a Developer ID Application
# identity, hardened runtime and a secure timestamp on every binary (app, agent, daemon, `cornctl` in
# Contents/Helpers and Sparkle's helpers), then `codesign --verify --deep --strict` and `spctl --assess`
# (rejected until notarized; that's expected). Notarizes and staples only when all three notary variables
# are set; otherwise it stops after the signed build and says notarization was skipped.
#
# Output in OUT: CornControl.app and, when notarized, CornControl.zip made from the stapled app (the
# upload to Apple is a separate zip that is deleted). Without notarization the zip is
# CornControl-unnotarized.zip instead. Zips and an appcast from an earlier run are removed first.
#
# Updates: with a notarized zip and SPARKLE_ED_KEY_FILE set, the zip is signed with Sparkle's `sign_update`
# and appcast.xml written next to it (one item: build number, version, minimum macOS 14.0, the zip's download
# URL on the GitHub Release v<version>, its length and EdDSA signature). PUBLISH=1 then creates that GitHub
# Release with `gh` (CornControl.zip and appcast.xml as assets, and notes listing the pull requests merged since
# the previous release, without authors or mentions: scripts/release-notes.sh; kept in OUT as release-notes.md);
# without PUBLISH nothing is published. The
# version and build number come from MARKETING_VERSION and CURRENT_PROJECT_VERSION in project.yml; the build
# number must be an integer, one higher than any release before (Sparkle compares it).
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
#                       identity's name). The script checks that app, agent, daemon and cornctl share one team.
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
#   DERIVED_DATA        Xcode's derived data for the archive (default .build/xcode-release).
#   SPARKLE_ED_KEY_FILE file with Sparkle's private EdDSA key; only its path is used, the key is never printed.
#   SPARKLE_BIN         folder with Sparkle's tools (default: the Sparkle package's artifact in DERIVED_DATA).
#   PUBLISH             1 publishes the GitHub Release v<version> with `gh` (needs notarization and the key);
#                       refused when that tag or release exists.
set -euo pipefail
# SIGN_KEYCHAIN is relative to where the script was started, not to the repository.
sign_keychain="${SIGN_KEYCHAIN:-}"
[[ "$sign_keychain" == "~" || "$sign_keychain" == "~/"* ]] && sign_keychain="$HOME${sign_keychain:1}"
[[ -z "$sign_keychain" || "$sign_keychain" == /* ]] || sign_keychain="$PWD/$sign_keychain"
ed_key="${SPARKLE_ED_KEY_FILE:-}"
[[ -z "$ed_key" || "$ed_key" == /* ]] || ed_key="$PWD/$ed_key"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
# shellcheck source=scripts/appcast.sh
source "$root/scripts/appcast.sh"
# shellcheck source=scripts/release-notes.sh
source "$root/scripts/release-notes.sh"
out="${OUT:-$root/.build/release}"
derived="${DERIVED_DATA:-$root/.build/xcode-release}"
identity="${SIGN_IDENTITY:-Developer ID Application}"
archive="$out/CornControl.xcarchive"
app="$out/CornControl.app"
zip="$out/CornControl.zip"
unnotarized_zip="$out/CornControl-unnotarized.zip"
upload_zip="$out/CornControl-upload.zip"
appcast="$out/appcast.xml"
notes_file="$out/release-notes.md"
fail() { echo "release: $*" >&2; exit 1; }

command -v xcodegen >/dev/null || fail "xcodegen missing (brew install xcodegen)"

# The version this release gets, from project.yml; checked again in the built app.
build="$(sed -nE 's/^ *CURRENT_PROJECT_VERSION: *"?([^"]*)"? *$/\1/p' project.yml | head -1)"
short="$(sed -nE 's/^ *MARKETING_VERSION: *"?([^"]*)"? *$/\1/p' project.yml | head -1)"
is_build_number "$build" || fail "CURRENT_PROJECT_VERSION \"$build\" in project.yml isn't an integer (Sparkle compares it)"
[[ "$short" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "MARKETING_VERSION \"$short\" in project.yml isn't a version like 0.2.0"
tag="v$short"
if [[ -n "$ed_key" ]]; then
  [[ -f "$ed_key" && -r "$ed_key" ]] || fail "SPARKLE_ED_KEY_FILE \"$ed_key\" is not a readable file"
fi
publish=0
case "${PUBLISH:-}" in
  "" | 0) ;;
  1) publish=1 ;;
  *) fail "PUBLISH is \"$PUBLISH\": set it to 1 to publish, or leave it unset" ;;
esac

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

# Publishing is refused before anything is built when it couldn't finish: no notarization, no key, no gh, or
# the release exists already (a published version is never replaced).
if (( publish )); then
  (( notarize )) || fail "PUBLISH=1 needs notarization (NOTARY_KEY, NOTARY_KEY_ID and NOTARY_ISSUER)"
  [[ -n "$ed_key" ]] || fail "PUBLISH=1 needs SPARKLE_ED_KEY_FILE: without the appcast Sparkle can't offer the release"
  command -v gh >/dev/null || fail "PUBLISH=1 needs the GitHub CLI (gh)"
  # on_github PATH [commit]: whether the GitHub API has PATH in this repository (0 yes, 1 a 404, or for a
  # `commit` lookup a 422, GitHub's answer for an unknown SHA); anything else stops the run, since an answer it
  # can't read could hide a release or a tag that exists. A 422 about a release or a tag is such an answer.
  on_github() {
    local err
    if err="$(gh api "repos/{owner}/{repo}/$1" --silent 2>&1)"; then return 0; fi
    [[ "$err" == *"HTTP 404"* ]] && return 1
    [[ "${2:-}" == commit && "$err" == *"HTTP 422"* ]] && return 1
    fail "can't ask GitHub about $1: $err"
  }
  head="$(git rev-parse HEAD)" || fail "can't read the current commit"
  if on_github "releases/tags/$tag"; then fail "the GitHub Release $tag exists already: raise the version"; fi
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then fail "the tag $tag exists already: raise the version"; fi
  if on_github "git/ref/tags/$tag"; then fail "the tag $tag exists already on GitHub: raise the version"; fi
  # The release is made at this commit: GitHub must have it, or the tag would point somewhere else.
  on_github "commits/$head" commit || fail "the current commit $head isn't on GitHub: push it first"
  notes="$(release_notes "$head" 2>&1)" || fail "can't write the release notes: $notes"
fi

team_text="${team:-taken from the identity}"
(( adhoc )) && team_text="none (ad-hoc)"
echo "release: CornControl $short (build $build), identity \"${cert_name:-$identity}\" ${sign_hash:+($sign_hash) }team $team_text, output $out"
rm -rf "$archive" "$app" "$zip" "$unnotarized_zip" "$upload_zip" "$appcast" "$notes_file"
mkdir -p "$out"
xcodegen generate --quiet

sign_flags="--timestamp"
sign_with="-"
if (( ! adhoc )); then sign_with="$sign_hash"; else sign_flags=""; fi
xcodebuild -project CornControl.xcodeproj -scheme CornControl -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" -derivedDataPath "$derived" \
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
built_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app/Contents/Info.plist" 2>/dev/null || true)"
built_short="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$built_build" == "$build" && "$built_short" == "$short" ]] \
  || fail "the built app is version \"$built_short\" build \"$built_build\", not $short build $build as in project.yml"

codesign --verify --deep --strict --verbose=2 "$app"

# Every binary that runs: hardened runtime, and unless ad-hoc a secure timestamp and one team for all of
# them (the production daemon only accepts clients of its own team, cornctl included).
app_team=""
(( adhoc )) || app_team="$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
if (( ! adhoc )); then
  [[ "$app_team" =~ ^[A-Z0-9]{10}$ ]] || fail "CornControl.app has no Team ID in its signature"
  [[ -z "$team" || "$app_team" == "$team" ]] || fail "CornControl.app is signed by team $app_team, not $team"
fi
for bin in "$app" "$app/Contents/Library/LoginItems/CornControlAgent.app" "$app/Contents/MacOS/corn-controld" \
  "$app/Contents/Helpers/cornctl"; do
  name="${bin#"$out/"}"
  [[ -e "$bin" ]] || fail "$name is missing"
  info="$(codesign -dv --verbose=4 "$bin" 2>&1)"
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$info" || fail "$name: no hardened runtime"
  if (( ! adhoc )); then
    grep -q '^Timestamp=' <<<"$info" || fail "$name: no secure timestamp"
    grep -q "^TeamIdentifier=$app_team\$" <<<"$info" || fail "$name: not signed by team $app_team"
  fi
  echo "release: $name: $(grep -E '^(Identifier|CodeDirectory|Authority|Timestamp|TeamIdentifier|Runtime Version)' <<<"$info" | grep -Ev 'Authority=(Apple Root CA|Apple Worldwide|Developer ID Certification)' | tr '\n' ';')"
done

# Sparkle's helpers run as their own processes (the installer replaces the app): each needs hardened runtime
# and, unless ad-hoc, a secure timestamp; a Developer ID build needs a Developer ID signature on each.
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
helpers=("$sparkle/Autoupdate" "$sparkle/Updater.app")
for xpc in "$sparkle/XPCServices/Downloader.xpc" "$sparkle/XPCServices/Installer.xpc"; do
  [[ -e "$xpc" ]] && helpers+=("$xpc")
done
for bin in "${helpers[@]}"; do
  name="${bin#"$out/"}"
  [[ -e "$bin" ]] || fail "$name is missing"
  info="$(codesign -dv --verbose=4 "$bin" 2>&1)"
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$info" || fail "$name: no hardened runtime"
  if (( ! adhoc )); then
    grep -q '^Timestamp=' <<<"$info" || fail "$name: no secure timestamp"
  fi
  if (( developer_id )); then
    grep -q '^Authority=Developer ID Application:' <<<"$info" || fail "$name: not signed with a Developer ID Application certificate"
  fi
  echo "release: $name: $(grep -E '^(Identifier|CodeDirectory|Authority|Timestamp|TeamIdentifier)' <<<"$info" | grep -Ev 'Authority=(Apple Root CA|Apple Worldwide|Developer ID Certification)' | tr '\n' ';')"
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
  [[ -z "$ed_key" ]] || echo "release: no appcast: only a notarized zip is offered as an update"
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

if [[ -z "$ed_key" ]]; then
  echo "release: no appcast: SPARKLE_ED_KEY_FILE isn't set, so Sparkle can't offer this zip (set it to sign the zip)"
  exit 0
fi
sign_update="${SPARKLE_BIN:-$derived/SourcePackages/artifacts/sparkle/Sparkle/bin}/sign_update"
[[ -x "$sign_update" ]] || fail "Sparkle's sign_update isn't at $sign_update (set SPARKLE_BIN)"
# Only the key's path goes to sign_update; -p prints just the signature.
signature="$("$sign_update" --ed-key-file "$ed_key" -p "$zip")" || fail "sign_update couldn't sign $zip"
[[ "$signature" =~ ^[A-Za-z0-9+/=]+$ ]] || fail "sign_update gave no signature"
length="$(stat -f %z "$zip")"
write_appcast "$appcast" "$build" "$short" "$(appcast_download_url "$short")" "$length" "$signature" \
  || fail "can't write $appcast"
echo "release: appcast for $short (build $build) in $appcast"

if (( ! publish )); then
  echo "release: not published (PUBLISH=1 creates the GitHub Release $tag with the zip and the appcast)"
  exit 0
fi
printf '%s\n' "$notes" >"$notes_file" || fail "can't write $notes_file"
gh release create "$tag" "$zip" "$appcast" --title "CornControl $short" --notes-file "$notes_file" --latest \
  --target "$head" || fail "gh couldn't create the GitHub Release $tag"
echo "release: published the GitHub Release $tag"
