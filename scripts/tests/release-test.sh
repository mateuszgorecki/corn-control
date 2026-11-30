#!/usr/bin/env bash
# Tests scripts/release.sh with stubbed security, xcodebuild, xcodegen, codesign, spctl and xcrun on PATH:
# nothing is signed, no keychain is read or changed, nothing is sent to Apple. Synthetic identities only.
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
# unless its keychain is on the list, as the real codesign would.
cat >"$stub/xcodebuild" <<STUB
#!/usr/bin/env bash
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
  mkdir -p "\$export/CornControl.app/Contents"
else
  a="\$archive/Products/Applications/CornControl.app/Contents"
  mkdir -p "\$a/MacOS" "\$a/Library/LoginItems/CornControlAgent.app"; : >"\$a/MacOS/corn-controld"
fi
STUB
cat >"$stub/codesign" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" -dv "* ]]; then
  printf '%s\n' "Identifier=example" "CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1+7 location=embedded" \
    "Timestamp=Dec 1, 2026 at 9:00:00 AM" "TeamIdentifier=ABCDE12345" >&2
fi
STUB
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
  rm -f "$work/xcodebuild.log" "$work/xcrun.log" "$work/export-options.plist" "$work/setter.log" "$work/submitted.zip"
  set +e
  env PATH="$stub:$PATH" OUT="$work/out-$name" DEVELOPMENT_TEAM= "$@" "$root/scripts/release.sh" >"$work/$name.out" 2>&1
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
stapled() { zipinfo -1 "$1" 2>/dev/null | grep -qx "CornControl.app/Contents/CodeResources"; }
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

(( fails == 0 )) || { echo "release-test: $fails failure(s)" >&2; exit 1; }
echo "release-test: ok"
