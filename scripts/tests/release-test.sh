#!/usr/bin/env bash
# Tests scripts/release.sh with stubbed security, xcodebuild, xcodegen, codesign, spctl, xcrun and gh on PATH and a
# fake sign_update: nothing is signed, no keychain is read or changed, nothing is sent to Apple or GitHub.
# Synthetic identities only; the EdDSA key is a throwaway made here. Also tests scripts/appcast.sh alone.
#
#   scripts/tests/release-test.sh
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d -t corn-control-release-test)"
trap 'rm -rf "$work"' EXIT
stub="$work/bin"
mkdir -p "$stub"
devid=2222222222222222222222222222222222222222
appledev=1111111111111111111111111111111111111111
keychain="$work/Signing Keys/release keys.keychain-db"
mkdir -p "$(dirname "$keychain")"; : >"$keychain"
# release.sh runs from a throwaway git repo: a copy of the scripts and of project.yml with a synthetic version and
# build number, four empty commits and no tags. So neither the checkout's tags nor its version change the result.
short=9.8.7
build=5
repo="$work/repo"
mkdir -p "$repo/scripts"
cp "$root/scripts/release.sh" "$root/scripts/appcast.sh" "$root/scripts/release-notes.sh" "$repo/scripts/"
sed -E -e "s/^( *MARKETING_VERSION:).*/\1 \"$short\"/" -e "s/^( *CURRENT_PROJECT_VERSION:).*/\1 \"$build\"/" \
  "$root/project.yml" >"$repo/project.yml"
grep -qx " *MARKETING_VERSION: \"$short\"" "$repo/project.yml" && grep -qx " *CURRENT_PROJECT_VERSION: \"$build\"" "$repo/project.yml" \
  || { echo "release-test: can't set the version in the copy of project.yml" >&2; exit 1; }
git_repo() { git -C "$repo" -c user.name=Example -c user.email=example@example.com -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
git_repo init -q
for n in 1 2 3 4; do git_repo commit -q --allow-empty -m "commit $n"; done
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

# security: a keychain search list kept in a file; the Developer ID identity exists only in $keychain.
cat >"$stub/security" <<STUB
#!/usr/bin/env bash
list="$work/search-list"
case "\$1" in
  list-keychains)
    if [[ "\${4:-}" == "-s" ]]; then
      shift 4; printf '%s\n' "\$*" >>"$work/setter.log"; : >"\$list"; for k in "\$@"; do echo "\$k" >>"\$list"; done
    elif [[ -n "\${STUB_LIST_FAIL:-}" ]]; then echo "security: SecKeychainCopySearchList failed" >&2; exit 1
    elif [[ -z "\${STUB_LIST_EMPTY:-}" ]]; then while IFS= read -r k; do echo "    \"\$k\""; done <"\$list"; fi ;;
  find-identity)
    echo "  1) $appledev \"Apple Development: Example Dev (ZZZZZZZZZ9)\""
    if grep -qxF "$keychain" "\$list"; then echo "  2) $devid \"Developer ID Application: Example Corp (ABCDE12345)\""; fi
    echo "     N valid identities found" ;;
  *) echo "security stub: unexpected \$*" >&2; exit 1 ;;
esac
STUB
# xcodebuild: records each call with the search list at that moment; a Developer ID signature fails
# unless its keychain is on the list, as the real codesign would. The app it makes has the agent, the daemon,
# cornctl (none with STUB_NO_CORNCTL), Sparkle's helpers and an Info.plist with version STUB_SHORT (default
# project.yml's), build STUB_BUILD (default project.yml's).
cat >"$stub/xcodebuild" <<STUB
#!/usr/bin/env bash
make_app() {
  local c="\$1/Contents" s="\$1/Contents/Frameworks/Sparkle.framework/Versions/B"
  mkdir -p "\$c/MacOS" "\$c/Library/LoginItems/CornControlAgent.app" "\$s/Updater.app" "\$s/XPCServices/Installer.xpc" \
    "\$s/XPCServices/Downloader.xpc"
  : >"\$c/MacOS/corn-controld"; : >"\$s/Autoupdate"
  [[ -n "\${STUB_NO_CORNCTL:-}" ]] || { mkdir -p "\$c/Helpers"; : >"\$c/Helpers/cornctl"; }
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleVersion</key><string>%s</string><key>CFBundleShortVersionString</key><string>%s</string></dict></plist>\n' \
    "\${STUB_BUILD:-$build}" "\${STUB_SHORT:-$short}" >"\$c/Info.plist"
}
log="$work/xcodebuild.log"
{ printf '%s\n' "--- call"; printf '%s\n' "\$@"; echo "--- search list"; cat "$work/search-list"; } >>"\$log"
args=" \$* "
needs_key=0
[[ "\$args" == *"CODE_SIGN_IDENTITY=$devid"* ]] && needs_key=1
while (( \$# )); do
  case "\$1" in
    -archivePath) archive="\$2"; shift ;;
    -exportPath) export="\$2"; shift ;;
    -exportOptionsPlist) cp "\$2" "$work/export-options.plist"; grep -q "$devid" "\$2" && needs_key=1; shift ;;
  esac
  shift
done
if (( needs_key )) && ! grep -qxF "$keychain" "$work/search-list"; then echo "stub: identity not found" >&2; exit 65; fi
[[ -n "\${STUB_FAIL_ARCHIVE:-}" && "\$args" == *" archive "* ]] && exit 65
if [[ "\$args" == *" -exportArchive "* ]]; then
  make_app "\$export/CornControl.app"
else
  make_app "\$archive/Products/Applications/CornControl.app"
fi
STUB
# codesign: every binary is signed well; STUB_HELPER_BAD=runtime|timestamp|devid spoils one Sparkle helper,
# STUB_CORNCTL_BAD=runtime|timestamp|team spoils cornctl.
cat >"$stub/codesign" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" -dv "* ]]; then
  flags="0x10000(runtime)"; stamp="Timestamp=Dec 1, 2026 at 9:00:00 AM"
  authority="Authority=Developer ID Application: Example Corp (ABCDE12345)"
  if [[ "${*: -1}" == *"/Sparkle.framework/Versions/B/Updater.app" ]]; then
    case "${STUB_HELPER_BAD:-}" in
      runtime) flags="0x0(none)" ;;
      timestamp) stamp="Signed Time=Dec 1, 2026 at 9:00:00 AM" ;;
      devid) authority="Authority=Apple Development: Example Dev (ZZZZZZZZZ9)" ;;
    esac
  fi
  team="TeamIdentifier=ABCDE12345"
  if [[ "${*: -1}" == *"/Contents/Helpers/cornctl" ]]; then
    case "${STUB_CORNCTL_BAD:-}" in
      runtime) flags="0x0(none)" ;;
      timestamp) stamp="Signed Time=Dec 1, 2026 at 9:00:00 AM" ;;
      team) team="TeamIdentifier=OTHER12345" ;;
    esac
  fi
  printf '%s\n' "Identifier=example" "CodeDirectory v=20500 size=1 flags=$flags hashes=1+7 location=embedded" \
    "$authority" "$stamp" "$team" >&2
fi
STUB
# gh: logs every call. `gh api` answers like GitHub: the release exists with STUB_RELEASE_EXISTS, the tag with
# STUB_REMOTE_TAG, the commit unless STUB_COMMIT_MISSING (a 422 as for an unknown SHA); STUB_422=releases or ref
# answers that query with a 422 (a validation or anti-spam refusal); STUB_API_DOWN fails every call without an HTTP status.
# For the release notes: the latest release is STUB_PREV_TAG (none, a 404, when empty), its commit STUB_PREV_SHA,
# and `gh pr list` prints $work/prs.tsv (merge commit, number, title), or fails with STUB_PR_LIST_FAIL.
cat >"$stub/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$work/gh.log"
answer() { [[ -n "\$1" ]] && return 0; echo "gh: Not Found (HTTP \${2:-404})" >&2; exit 1; }
refused() { if [[ "\${STUB_422:-}" == "\$1" ]]; then echo "gh: Validation Failed (HTTP 422)" >&2; exit 1; fi; }
case "\$1 \$2" in
  "api repos/{owner}/{repo}/"*)
    [[ -z "\${STUB_API_DOWN:-}" ]] || { echo "error connecting to api.github.com" >&2; exit 1; }
    case "\$2" in
      */releases/tags/*) refused releases; answer "\${STUB_RELEASE_EXISTS:-}" ;;
      */releases/latest) answer "\${STUB_PREV_TAG:-}"; echo "\$STUB_PREV_TAG" ;;
      */git/ref/tags/*) refused ref; answer "\${STUB_REMOTE_TAG:-}" ;;
      */commits/"\${STUB_PREV_TAG:-none}") echo "\${STUB_PREV_SHA:-}" ;;
      */commits/*) answer "\$([[ -z "\${STUB_COMMIT_MISSING:-}" ]] && echo yes)" 422 ;;
      *) echo "gh stub: unexpected \$*" >&2; exit 1 ;;
    esac ;;
  "pr list") [[ -z "\${STUB_PR_LIST_FAIL:-}" ]] || { echo "gh: HTTP 502" >&2; exit 1; }; cat "$work/prs.tsv" ;;
  "release create") exit 0 ;;
  *) echo "gh stub: unexpected \$*" >&2; exit 1 ;;
esac
STUB
# sign_update: logs its arguments, checks that the key file it was named is readable and prints a fixed
# signature, as \`sign_update -p\` does. Kept outside PATH: release.sh finds it through SPARKLE_BIN or DERIVED_DATA.
sparkle_bin="$work/sparkle-bin"
mkdir -p "$sparkle_bin"
cat >"$sparkle_bin/sign_update" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$work/sign.log"
[[ "\$1" == "--ed-key-file" && -r "\$2" && "\$3" == "-p" && -f "\$4" ]] || { echo "sign_update stub: bad call" >&2; exit 1; }
echo "c2lnbmF0dXJl+/stub=="
STUB
chmod +x "$sparkle_bin/sign_update"
mkdir -p "$work/derived/SourcePackages/artifacts/sparkle/Sparkle/bin"
cp "$sparkle_bin/sign_update" "$work/derived/SourcePackages/artifacts/sparkle/Sparkle/bin/"
# A throwaway EdDSA key (32 random bytes, base64): the tests check that it never shows up in the output.
key="$work/keys/sparkle_ed25519"
mkdir -p "$work/keys"
(umask 077; head -c 32 /dev/urandom | base64 >"$key")
key_text="$(cat "$key")"
printf '#!/usr/bin/env bash\nexit 0\n' >"$stub/xcodegen"
# spctl: rejects until the app was stapled, as Gatekeeper does before notarization.
printf '#!/usr/bin/env bash\ngrep -q "stapler staple" "%s/xcrun.log" 2>/dev/null || exit 3\n' "$work" >"$stub/spctl"
# xcrun: logs every call; notarytool keeps a copy of the zip it was given, stapler staple writes a ticket
# into the app, as the real ones do. STUB_FAIL_SUBMIT and STUB_FAIL_STAPLE make them fail.
cat >"$stub/xcrun" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$work/xcrun.log"
case "\$1 \$2" in
  "notarytool submit") cp "\$3" "$work/submitted.zip"; [[ -z "\${STUB_FAIL_SUBMIT:-}" ]] || exit 69 ;;
  "stapler staple") [[ -z "\${STUB_FAIL_STAPLE:-}" ]] || exit 65; : >"\$3/Contents/CodeResources" ;;
esac
STUB
# rm: the real one, except that STUB_FAIL_CLEANUP makes removing an existing upload zip fail.
cat >"$stub/rm" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${STUB_FAIL_CLEANUP:-}" && "${*: -1}" == *"/CornControl-upload.zip" && -e "${*: -1}" ]]; then
  echo "rm: ${*: -1}: Operation not permitted" >&2; exit 1
fi
exec /bin/rm "$@"
STUB
chmod +x "$stub"/*

# run NAME [VAR=value...]: runs release.sh with the stubs, output in $work/NAME.out. The search list starts
# as the lines of $initial_list; every call that sets it is logged in $work/setter.log.
default_list="$(printf '%s\n' "/Users/example/Library/Keychains/login.keychain-db" "/Library/Keychains/System.keychain")"
initial_list="$default_list"
run() {
  local name="$1"; shift
  printf '%s\n' "$initial_list" >"$work/search-list"
  cp "$work/search-list" "$work/search-list.before"
  rm -f "$work/xcodebuild.log" "$work/xcrun.log" "$work/export-options.plist" "$work/setter.log" "$work/submitted.zip" \
    "$work/gh.log" "$work/sign.log"
  set +e
  # Nothing from the caller's release environment (a real key, PUBLISH) reaches the script under test.
  env -u SPARKLE_ED_KEY_FILE -u SPARKLE_BIN -u PUBLISH -u NOTARY_KEY -u NOTARY_KEY_ID -u NOTARY_ISSUER -u SIGN_IDENTITY \
    -u SIGN_KEYCHAIN PATH="$stub:$PATH" OUT="$work/out-$name" DEVELOPMENT_TEAM= DERIVED_DATA="$work/derived" "$@" \
    "${script:-$repo/scripts/release.sh}" >"$work/$name.out" 2>&1
  status=$?
  set -e
  cmp -s "$work/search-list" "$work/search-list.before" || fail "$name: keychain search list not restored: $(tr '\n' ' ' <"$work/search-list")"
}

# 1. A Developer ID identity given by SHA-1, only in a keychain whose path has spaces: Developer ID
#    export and notarization, keychain on the list for archive and export, list restored.
run sha1 SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I
[[ $status == 0 ]] || { fail "sha1: exit $status"; cat "$work/sha1.out" >&2; }
grep -q "CODE_SIGN_IDENTITY=$devid" "$work/xcodebuild.log" || fail "sha1: archive not signed with the hash"
grep -q -- "-exportArchive" "$work/xcodebuild.log" || fail "sha1: no Developer ID export"
grep -q "<string>$devid</string>" "$work/export-options.plist" 2>/dev/null || fail "sha1: export doesn't name the certificate"
grep -q "<string>ABCDE12345</string>" "$work/export-options.plist" 2>/dev/null || fail "sha1: export has no team"
[[ "$(grep -c -xF "$keychain" "$work/xcodebuild.log")" == 2 ]] || fail "sha1: keychain not on the search list for both archive and export"
grep -q "^OTHER_CODE_SIGN_FLAGS=--timestamp$" "$work/xcodebuild.log" || fail "sha1: signing flags aren't just --timestamp"
grep -q "notarytool submit" "$work/xcrun.log" 2>/dev/null || fail "sha1: notarization path not taken"

# 2. A failing archive still restores the search list.
run broken SIGN_KEYCHAIN="$keychain" STUB_FAIL_ARCHIVE=1
[[ $status != 0 ]] || fail "broken: a failed archive must fail the script"

# 3. An Apple Development identity: no export, and notarization is refused before building.
run appledev SIGN_IDENTITY="$appledev"
[[ $status == 0 ]] || { fail "appledev: exit $status"; cat "$work/appledev.out" >&2; }
grep -q -- "-exportArchive" "$work/xcodebuild.log" && fail "appledev: must not export as Developer ID"
grep -q "notarization skipped" "$work/appledev.out" || fail "appledev: should say notarization was skipped"
run appledev-notary SIGN_IDENTITY="$appledev" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I
[[ $status != 0 ]] && grep -q "notarization needs a Developer ID" "$work/appledev-notary.out" || fail "appledev-notary: must refuse"
[[ -f "$work/xcodebuild.log" ]] && fail "appledev-notary: built before refusing"

# 4. The default name without the keychain: the Developer ID identity isn't found.
run missing
[[ $status != 0 ]] && grep -q "no valid code-signing identity" "$work/missing.out" || fail "missing: must fail to find the identity"

# 5. The search list can't be read, or reads as empty: stop before changing it, build nothing.
for mode in STUB_LIST_FAIL STUB_LIST_EMPTY; do
  run "$mode" SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" "$mode=1"
  [[ $status != 0 ]] && grep -q "keychain search list" "$work/$mode.out" || fail "$mode: must refuse to go on"
  [[ -f "$work/setter.log" ]] && fail "$mode: the search list was set: $(tr '\n' ' ' <"$work/setter.log")"
  [[ -f "$work/xcodebuild.log" ]] && fail "$mode: built without a saved search list"
done

# 6. SIGN_KEYCHAIN already on the list under another spelling (a symlinked folder, `~`, a relative path):
#    the list is left alone.
ln -s "Signing Keys" "$work/keys-link"
mkdir -p "$work/home"; ln -s "../Signing Keys" "$work/home/Keys"
left_alone() {  # left_alone NAME: the run ended cleanly and never set the search list
  grep -q "signed app in" "$work/$1.out" || { fail "$1: exit $status"; cat "$work/$1.out" >&2; }
  [[ -f "$work/setter.log" ]] && fail "$1: keychain added although already on the list"
  return 0
}
initial_list="$(printf '%s\n' "$keychain" "$default_list")"
run symlink SIGN_IDENTITY="$appledev" SIGN_KEYCHAIN="$work/keys-link/release keys.keychain-db"
left_alone symlink
cd "$work"
run relative SIGN_IDENTITY="$appledev" SIGN_KEYCHAIN="Signing Keys/release keys.keychain-db"
left_alone relative
cd "$root"
initial_list="$(printf '%s\n' "~/Keys/release keys.keychain-db" "$default_list")"
run tilde SIGN_IDENTITY="$appledev" SIGN_KEYCHAIN="$keychain" HOME="$work/home"
left_alone tilde
initial_list="$default_list"

# 7. The zip in the release folder holds the stapled app; the one sent to Apple was a separate, unstapled
#    upload that doesn't stay behind. A failed upload or staple leaves no zip at all, and a run without notarization
#    names its zip as unnotarized. A zip from an earlier run never survives.
zips() { (cd "$work/out-$1" && find . -maxdepth 1 -name '*.zip' | sed 's|^\./||' | sort | tr '\n' ' '); }
stapled() { zipinfo -1 "$1" 2>/dev/null | grep -x "CornControl.app/Contents/CodeResources" >/dev/null; }
run notary SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I
[[ $status == 0 ]] || { fail "notary: exit $status"; cat "$work/notary.out" >&2; }
[[ "$(zips notary)" == "CornControl.zip " ]] || fail "notary: release folder zips are \"$(zips notary)\", want only CornControl.zip"
stapled "$work/out-notary/CornControl.zip" || fail "notary: CornControl.zip doesn't hold the stapled app"
[[ -f "$work/submitted.zip" ]] || fail "notary: nothing was submitted"
stapled "$work/submitted.zip" && fail "notary: the submitted zip was already stapled"
grep -q "notarytool submit $work/out-notary/CornControl.zip " "$work/xcrun.log" && fail "notary: submitted the release zip itself"
for mode in STUB_FAIL_SUBMIT STUB_FAIL_STAPLE; do
  mkdir -p "$work/out-$mode"; : >"$work/out-$mode/CornControl.zip"
  run "$mode" SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I "$mode=1"
  [[ $status != 0 ]] || fail "$mode: the failure must fail the script"
  [[ -z "$(zips "$mode")" ]] || fail "$mode: zips left after the failure: $(zips "$mode")"
done
mkdir -p "$work/out-plain"; : >"$work/out-plain/CornControl.zip"
run plain SIGN_IDENTITY="$appledev"
[[ $status == 0 ]] || { fail "plain: exit $status"; cat "$work/plain.out" >&2; }
[[ "$(zips plain)" == "CornControl-unnotarized.zip " ]] || fail "plain: release folder zips are \"$(zips plain)\", want only CornControl-unnotarized.zip"
grep -q "unnotarized zip in $work/out-plain/CornControl-unnotarized.zip" "$work/plain.out" || fail "plain: doesn't say the zip is unnotarized"

# 8. Removing the upload zip fails: the run fails, but the keychain search list is still restored (run checks
#    that) and the failed cleanup is reported.
run cleanup SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I STUB_FAIL_CLEANUP=1
[[ $status != 0 ]] || fail "cleanup: a failed cleanup must fail the script"
grep -q "could not remove the upload zip" "$work/cleanup.out" || fail "cleanup: the failed cleanup isn't reported"
[[ -f "$work/setter.log" && "$(wc -l <"$work/setter.log")" -eq 2 ]] || fail "cleanup: search list not set and restored"

# 9. Sparkle's appcast. Without SPARKLE_ED_KEY_FILE: a notarized zip, no appcast, and the run says why.
notary=(SIGN_IDENTITY="$devid" SIGN_KEYCHAIN="$keychain" NOTARY_KEY=/dev/null NOTARY_KEY_ID=K NOTARY_ISSUER=I)
run nokey "${notary[@]}"
[[ $status == 0 ]] || { fail "nokey: exit $status"; cat "$work/nokey.out" >&2; }
[[ -f "$work/out-nokey/CornControl.zip" ]] || fail "nokey: no zip"
[[ -e "$work/out-nokey/appcast.xml" ]] && fail "nokey: an appcast without a key"
grep -q "no appcast: SPARKLE_ED_KEY_FILE isn't set" "$work/nokey.out" || fail "nokey: doesn't say why there is no appcast"
[[ -f "$work/sign.log" ]] && fail "nokey: sign_update ran"
[[ -f "$work/gh.log" ]] && fail "nokey: gh ran"

# With the key: the zip is signed with the key's path (never its text) and the appcast names this release.
# PUBLISH isn't set, so gh never runs. An appcast from an earlier run never survives a run without the key.
run key "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin"
[[ $status == 0 ]] || { fail "key: exit $status"; cat "$work/key.out" >&2; }
cast="$work/out-key/appcast.xml"
[[ "$(tr '\n' ' ' <"$work/sign.log" 2>/dev/null)" == "--ed-key-file $key -p $work/out-key/CornControl.zip " ]] \
  || fail "key: sign_update called as \"$(tr '\n' ' ' <"$work/sign.log" 2>/dev/null)\""
xmllint --noout "$cast" 2>/dev/null || fail "key: the appcast isn't well-formed XML"
size="$(stat -f %z "$work/out-key/CornControl.zip")"
for want in "<sparkle:version>$build</sparkle:version>" "<sparkle:shortVersionString>$short</sparkle:shortVersionString>" \
  "<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>" \
  "url=\"https://github.com/mateuszgorecki/corn-control/releases/download/v$short/CornControl.zip\"" \
  "length=\"$size\"" "sparkle:edSignature=\"c2lnbmF0dXJl+/stub==\""; do
  grep -qF "$want" "$cast" 2>/dev/null || fail "key: the appcast lacks $want"
done
[[ "$(grep -c "<item>" "$cast" 2>/dev/null)" == 1 ]] || fail "key: the appcast should have one item"
grep -q "not published (PUBLISH=1" "$work/key.out" || fail "key: doesn't say it wasn't published"
[[ -f "$work/gh.log" ]] && fail "key: gh ran without PUBLISH: $(cat "$work/gh.log")"
grep -rqF "$key_text" "$work/key.out" "$work/out-key" && fail "key: the private key shows up in the output"
run key "${notary[@]}"
[[ -e "$cast" ]] && fail "key: the appcast of the earlier run survived"

# sign_update from the Sparkle package's artifact in the archive's derived data, when SPARKLE_BIN isn't set.
run artifact "${notary[@]}" SPARKLE_ED_KEY_FILE="$key"
[[ $status == 0 && -f "$work/out-artifact/appcast.xml" ]] || { fail "artifact: exit $status, no appcast"; cat "$work/artifact.out" >&2; }
run nosign "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$work/nowhere"
[[ $status != 0 ]] && grep -q "sign_update isn't at" "$work/nosign.out" || fail "nosign: a missing sign_update must fail"
[[ -e "$work/out-nosign/appcast.xml" ]] && fail "nosign: an appcast without a signature"

# A key without notarization: no appcast (only a notarized zip is offered). A key file that isn't there: refused
# before building.
run unnotarized SIGN_IDENTITY="$appledev" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin"
[[ $status == 0 ]] || { fail "unnotarized: exit $status"; cat "$work/unnotarized.out" >&2; }
[[ -e "$work/out-unnotarized/appcast.xml" ]] && fail "unnotarized: an appcast for an unnotarized zip"
grep -q "no appcast: only a notarized zip" "$work/unnotarized.out" || fail "unnotarized: doesn't say why there is no appcast"
run badkey "${notary[@]}" SPARKLE_ED_KEY_FILE="$work/keys/missing"
[[ $status != 0 ]] && grep -q "SPARKLE_ED_KEY_FILE .* is not a readable file" "$work/badkey.out" || fail "badkey: must refuse"
[[ -f "$work/xcodebuild.log" ]] && fail "badkey: built before refusing"

# 10. Publishing: PUBLISH=1 creates the release v<version> with the zip and the appcast. Refused before anything is
#     built when the release or the tag exists (also only on GitHub), when GitHub doesn't have the current commit,
#     without the key or notarization, or for any other PUBLISH value.
# The notes: the pull requests merged after the latest release (v0.1.0 at HEAD~2) up to HEAD, synthetic titles.
prev=(STUB_PREV_TAG=v0.1.0 STUB_PREV_SHA="$(git -C "$repo" rev-parse HEAD~2)")
printf '%s\t%s\t%s\n' "$(git -C "$repo" rev-parse HEAD)" 41 "Ship the tool, thanks @example-user" \
  "$(git -C "$repo" rev-parse HEAD~1)" 40 "Fix the @mention-looking title" \
  "$(git -C "$repo" rev-parse HEAD~3)" 39 "Merged before the latest release" \
  0000000000000000000000000000000000000000 38 "Merged elsewhere" >"$work/prs.tsv"
run publish "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin" PUBLISH=1 "${prev[@]}"
[[ $status == 0 ]] || { fail "publish: exit $status"; cat "$work/publish.out" >&2; }
grep -qx "release create v$short $work/out-publish/CornControl.zip $work/out-publish/appcast.xml .*" "$work/gh.log" 2>/dev/null \
  || fail "publish: gh release create not called with the zip and the appcast: $(cat "$work/gh.log" 2>/dev/null)"
grep -q "published the GitHub Release v$short" "$work/publish.out" || fail "publish: doesn't say it published"
grep -q "release create .* --notes-file $work/out-publish/release-notes.md " "$work/gh.log" 2>/dev/null \
  || fail "publish: the release doesn't get the written notes"
grep -q -- "--generate-notes" "$work/gh.log" 2>/dev/null && fail "publish: GitHub's generated notes (they name authors) are used"
want_notes="$(printf '%s\n' "## Changes" "" "- Fix the ＠mention-looking title (#40)" "- Ship the tool, thanks ＠example-user (#41)")"
[[ "$(cat "$work/out-publish/release-notes.md" 2>/dev/null)" == "$want_notes" ]] \
  || fail "publish: the notes are \"$(cat "$work/out-publish/release-notes.md" 2>/dev/null)\", want \"$want_notes\""
grep -q "@" "$work/out-publish/release-notes.md" 2>/dev/null && fail "publish: an @ in the notes"
grep -q "release create .* --target $(git -C "$repo" rev-parse HEAD)" "$work/gh.log" 2>/dev/null \
  || fail "publish: the release isn't made at the current commit"
# No release yet: every pull request merged into HEAD's history. The notes can't be written (GitHub can't list the
# pull requests, or the latest release isn't in HEAD's history): refused before anything is built.
run first "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin" PUBLISH=1
[[ $status == 0 ]] || { fail "first: exit $status"; cat "$work/first.out" >&2; }
[[ "$(grep -c '^- ' "$work/out-first/release-notes.md" 2>/dev/null)" == 3 ]] \
  || fail "first: the notes should list the 3 pull requests in HEAD's history: $(cat "$work/out-first/release-notes.md" 2>/dev/null)"
for case in "pr-list:STUB_PR_LIST_FAIL=1:can't list the merged pull requests" \
  "foreign-prev:STUB_PREV_SHA=0000000000000000000000000000000000000000:the latest release v0.1.0 (0000000000000000000000000000000000000000) isn't in the history"; do
  IFS=: read -r name var want <<<"$case"
  run "$name" "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin" PUBLISH=1 "${prev[@]}" "$var"
  [[ $status != 0 ]] && grep -qF "can't write the release notes: $want" "$work/$name.out" \
    || fail "$name: must refuse with \"$want\": $(tail -1 "$work/$name.out")"
  [[ -f "$work/xcodebuild.log" ]] && fail "$name: built before refusing"
done
# Refused before anything is built: the release exists, the tag exists only on GitHub (no release, not here),
# the current commit isn't on GitHub, or GitHub can't be asked. A 422 means "no such commit" only for the commit;
# for the release or the tag it settles nothing, so the run stops.
for case in "exists:STUB_RELEASE_EXISTS=1:the GitHub Release v$short exists already" \
  "remote-tag:STUB_REMOTE_TAG=1:the tag v$short exists already on GitHub" \
  "unpushed:STUB_COMMIT_MISSING=1:isn't on GitHub: push it first" \
  "api-down:STUB_API_DOWN=1:can't ask GitHub about releases/tags/v$short" \
  "release-422:STUB_422=releases:can't ask GitHub about releases/tags/v$short: gh: Validation Failed (HTTP 422)" \
  "tag-422:STUB_422=ref:can't ask GitHub about git/ref/tags/v$short: gh: Validation Failed (HTTP 422)"; do
  IFS=: read -r name var want <<<"$case"
  run "$name" "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin" PUBLISH=1 "$var"
  [[ $status != 0 ]] && grep -qF "$want" "$work/$name.out" || fail "$name: must refuse with \"$want\": $(tail -1 "$work/$name.out")"
  [[ -f "$work/xcodebuild.log" ]] && fail "$name: built before refusing"
  grep -q "release create" "$work/gh.log" 2>/dev/null && fail "$name: created a release"
done
# The tag exists here (only locally): refused before anything is built.
git_repo tag "v$short"
run local-tag "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" SPARKLE_BIN="$sparkle_bin" PUBLISH=1 "${prev[@]}"
[[ $status != 0 ]] && grep -qF "the tag v$short exists already: raise the version" "$work/local-tag.out" \
  || fail "local-tag: must refuse: $(tail -1 "$work/local-tag.out")"
[[ -f "$work/xcodebuild.log" ]] && fail "local-tag: built before refusing"
grep -q "release create" "$work/gh.log" 2>/dev/null && fail "local-tag: created a release"
git_repo tag -d "v$short" >/dev/null
run publish-nokey "${notary[@]}" PUBLISH=1
[[ $status != 0 ]] && grep -q "PUBLISH=1 needs SPARKLE_ED_KEY_FILE" "$work/publish-nokey.out" || fail "publish-nokey: must refuse"
run publish-plain SIGN_IDENTITY="$appledev" SPARKLE_ED_KEY_FILE="$key" PUBLISH=1
[[ $status != 0 ]] && grep -q "PUBLISH=1 needs notarization" "$work/publish-plain.out" || fail "publish-plain: must refuse"
run publish-yes "${notary[@]}" SPARKLE_ED_KEY_FILE="$key" PUBLISH=yes
[[ $status != 0 ]] && grep -q "set it to 1 to publish" "$work/publish-yes.out" || fail "publish-yes: must refuse"
for name in publish-nokey publish-plain publish-yes; do
  [[ -f "$work/gh.log" ]] && grep -q "release create" "$work/gh.log" && fail "$name: created a release"
done

# 11. Sparkle's helpers: each needs hardened runtime, a secure timestamp and, in a Developer ID build, a Developer
#     ID signature.
for bad in runtime timestamp devid; do
  run "helper-$bad" "${notary[@]}" STUB_HELPER_BAD="$bad"
  [[ $status != 0 ]] && grep -q "Updater.app: " "$work/helper-$bad.out" || fail "helper-$bad: a badly signed helper must fail"
done
grep -q "Sparkle.framework/Versions/B/XPCServices/Installer.xpc: " "$work/nokey.out" || fail "nokey: the Installer XPC wasn't checked"

# 11a. cornctl in Contents/Helpers is checked like the daemon: there at all, hardened runtime, a secure timestamp
#      and the app's team (the production daemon refuses clients of another team).
grep -q "CornControl.app/Contents/Helpers/cornctl: " "$work/nokey.out" || fail "nokey: cornctl wasn't checked"
run no-cornctl "${notary[@]}" STUB_NO_CORNCTL=1
[[ $status != 0 ]] && grep -q "Contents/Helpers/cornctl is missing" "$work/no-cornctl.out" || fail "no-cornctl: a missing cornctl must fail"
for bad in runtime timestamp team; do
  run "cornctl-$bad" "${notary[@]}" STUB_CORNCTL_BAD="$bad"
  [[ $status != 0 ]] && grep -q "Contents/Helpers/cornctl: " "$work/cornctl-$bad.out" || fail "cornctl-$bad: a badly signed cornctl must fail"
done

# 12. Versions: the built app must carry project.yml's version and build number, and a build number that isn't an
#     integer is refused before building (a copy of the scripts with its own project.yml).
run version "${notary[@]}" STUB_BUILD=$((build + 1))
[[ $status != 0 ]] && grep -q "built app is version \"$short\" build \"$((build + 1))\"" "$work/version.out" || fail "version: must refuse"
mkdir -p "$work/bad-build/scripts"
cp "$repo/scripts/"*.sh "$work/bad-build/scripts/"
for bad in '"2.1"' '"0"' '"b5"' '""'; do
  sed -E "s/^( *CURRENT_PROJECT_VERSION:).*/\1 $bad/" "$repo/project.yml" >"$work/bad-build/project.yml"
  script="$work/bad-build/scripts/release.sh" run build-number "${notary[@]}"
  [[ $status != 0 ]] && grep -q "CURRENT_PROJECT_VERSION .* isn't an integer" "$work/build-number.out" \
    || fail "build-number $bad: must refuse: $(cat "$work/build-number.out")"
  [[ -f "$work/xcodebuild.log" ]] && fail "build-number $bad: built before refusing"
done

# 13. scripts/appcast.sh alone: the build-number check, the download URL and escaping in the appcast.
# shellcheck source=scripts/appcast.sh
source "$root/scripts/appcast.sh"
for good in 1 2 10 1234; do is_build_number "$good" || fail "is_build_number: $good should pass"; done
for bad in 0 01 1.0 -1 " 2" "2 " abc ""; do is_build_number "$bad" && fail "is_build_number: \"$bad\" should fail"; done
[[ "$(appcast_download_url 1.2.3)" == "https://github.com/mateuszgorecki/corn-control/releases/download/v1.2.3/CornControl.zip" ]] \
  || fail "appcast_download_url: $(appcast_download_url 1.2.3)"
write_appcast "$work/escaped.xml" 7 "1.0 <beta> & \"q\" 'a'" "https://example.com/a?b=1&c=<2>" 42 "s+/=" "Tue, 01 Dec 2026 09:00:00 +0000" \
  || fail "write_appcast failed"
xmllint --noout "$work/escaped.xml" 2>/dev/null || fail "write_appcast: escaped values break the XML"
grep -qF "<sparkle:shortVersionString>1.0 &lt;beta&gt; &amp; &quot;q&quot; &apos;a&apos;</sparkle:shortVersionString>" "$work/escaped.xml" \
  || fail "write_appcast: the version isn't escaped"
grep -qF 'url="https://example.com/a?b=1&amp;c=&lt;2&gt;" length="42"' "$work/escaped.xml" || fail "write_appcast: the URL isn't escaped"
grep -qF "<pubDate>Tue, 01 Dec 2026 09:00:00 +0000</pubDate>" "$work/escaped.xml" || fail "write_appcast: pubDate"
[[ "$(xmllint --xpath 'string(//enclosure/@url)' "$work/escaped.xml" 2>/dev/null)" == "https://example.com/a?b=1&c=<2>" ]] \
  || fail "write_appcast: the URL doesn't read back"
write_appcast "$work/bad.xml" 2.0 0.2.0 u 1 s 2>/dev/null && fail "write_appcast: a non-integer build number should fail"
write_appcast "$work/bad.xml" 2 0.2.0 u 1k s 2>/dev/null && fail "write_appcast: a length that isn't bytes should fail"
write_appcast "$work/bad.xml" 2 0.2.0 u 1 "" 2>/dev/null && fail "write_appcast: an empty signature should fail"

# 14. scripts/release-notes.sh alone: only pull requests merged in the range, by number, `@` defused, and a line
#     that says so when there are none.
# shellcheck source=scripts/release-notes.sh
source "$root/scripts/release-notes.sh"
notes="$(printf '%s\t%s\t%s\n' bbb 12 "Second @a" aaa 3 "First" ccc 7 "Outside" aaa x "No number" |
  format_release_notes "$(printf '%s\n' aaa bbb)")"
[[ "$notes" == "$(printf '%s\n' "## Changes" "" "- First (#3)" "- Second ＠a (#12)")" ]] || fail "format_release_notes: $notes"
notes="$(format_release_notes "aaa" </dev/null)"
[[ "$notes" == *"- No pull requests merged since the previous release." ]] || fail "format_release_notes, none: $notes"

(( fails == 0 )) || { echo "release-test: $fails failure(s)" >&2; exit 1; }
echo "release-test: ok"
