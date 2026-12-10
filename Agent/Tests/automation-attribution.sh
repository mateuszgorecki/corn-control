#!/usr/bin/env bash
# Live check (GUI session, not in checks.sh): to whom macOS attributes the Apple Events of a launch agent
# that an app registers with SMAppService, as CornControl registers its agent.
#
# Builds a host app with a probe agent inside (ad-hoc signed, hardened runtime, the probe with the
# apple-events entitlement and a usage string, like CornControlAgent), then runs the probe twice:
#   1. host without the entitlement and usage string (CornControl.app up to 0.2.3): the probe's event to
#      TARGET fails with -1743 at once, no prompt shows, and the consent stays "not asked" (-1744).
#   2. host with both: the prompt names the host ("… wants access to control …"); answer it within 60 s.
# Prints the probe's log after each run, then unregisters and removes everything and resets the probe's
# and the host's Automation rows.
#
#   Agent/Tests/automation-attribution.sh [TARGET bundle ID, default com.apple.Safari (must be running)]
set -euo pipefail
target="${1:-com.apple.Safari}"
[[ -n "$(lsappinfo find "bundleid=$target")" ]] || { echo "start $target first" >&2; exit 1; }
# Under ~/Applications: LaunchServices and tccutil ignore bundles in temporary directories.
dir="$HOME/Applications/corn-control-automation-probe"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
host="$dir/Host.app"
probe="$host/Contents/Library/LoginItems/Probe.app"
out="$dir/probe.log"
rm -rf "$dir"
mkdir -p "$host/Contents/MacOS" "$host/Contents/Library/LaunchAgents" "$probe/Contents/MacOS"

cleanup() {
  [[ -x "$host/Contents/MacOS/Host" ]] && "$host/Contents/MacOS/Host" unregister >/dev/null 2>&1 || true
  tccutil reset AppleEvents pl.mateusz.corncontrol.automationprobe.host >/dev/null 2>&1 || true
  tccutil reset AppleEvents pl.mateusz.corncontrol.automationprobe >/dev/null 2>&1 || true
  rm -rf "$dir"
}
trap cleanup EXIT

cat >"$dir/probe.swift" <<'EOF'
import AppKit
let out = FileHandle(forWritingAtPath: CommandLine.arguments[1])!
func say(_ s: String) { out.seekToEndOfFile(); out.write(Data("\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(s)\n".utf8)) }
let target = CommandLine.arguments[2]
NSApplication.shared.setActivationPolicy(.accessory)  // like the agent
func consent() -> OSStatus {
  AEDeterminePermissionToAutomateTarget(NSAppleEventDescriptor(bundleIdentifier: target).aeDesc, typeWildCard, typeWildCard, false)
}
say("consent before: \(consent())")
let pid = NSRunningApplication.runningApplications(withBundleIdentifier: target).first?.processIdentifier ?? 0
let event = NSAppleEventDescriptor(eventClass: 0x636f7265, eventID: 0x67657464,  // core/getd: name of application
  targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid), returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
let spec = NSAppleEventDescriptor.record()
spec.setDescriptor(NSAppleEventDescriptor(typeCode: 0x70726f70), forKeyword: 0x77616e74)
spec.setDescriptor(NSAppleEventDescriptor(enumCode: 0x70726f70), forKeyword: 0x666f726d)
spec.setDescriptor(NSAppleEventDescriptor(typeCode: 0x706e616d), forKeyword: 0x73656c64)
spec.setDescriptor(.null(), forKeyword: 0x66726f6d)
event.setParam(spec.coerce(toDescriptorType: 0x6f626a20)!, forKeyword: 0x2d2d2d2d)
do {
  let reply = try event.sendEvent(options: [.waitForReply, .canInteract], timeout: 60)
  say("event: errn \(reply.paramDescriptor(forKeyword: 0x6572726e)?.int32Value ?? 0), answer \(reply.paramDescriptor(forKeyword: 0x2d2d2d2d)?.stringValue ?? "-")")
} catch { say("event: error \((error as NSError).code)") }
say("consent after: \(consent())")
EOF
cat >"$dir/host.swift" <<'EOF'
import ServiceManagement
let service = SMAppService.agent(plistName: "probe.plist")
do { if CommandLine.arguments.dropFirst().first == "unregister" { try service.unregister() } else { try service.register() } }
catch { print("\(error)"); exit(1) }
EOF
swiftc -O "$dir/probe.swift" -o "$probe/Contents/MacOS/Probe" 2>/dev/null
swiftc -O "$dir/host.swift" -o "$host/Contents/MacOS/Host" 2>/dev/null

plist() {  # bundle ID, executable, extra keys
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
  printf '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string><key>CFBundleExecutable</key><string>%s</string>' "$1" "$2"
  printf '<key>CFBundlePackageType</key><string>APPL</string>%s</dict></plist>\n' "$3"
}
usage='<key>NSAppleEventsUsageDescription</key><string>Automation probe.</string>'
plist pl.mateusz.corncontrol.automationprobe Probe "<key>LSUIElement</key><true/>$usage" >"$probe/Contents/Info.plist"
cat >"$host/Contents/Library/LaunchAgents/probe.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>corn-control-automation-probe</string>
<key>BundleProgram</key><string>Contents/Library/LoginItems/Probe.app/Contents/MacOS/Probe</string>
<key>ProgramArguments</key><array><string>Probe</string><string>$out</string><string>$target</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>AssociatedBundleIdentifiers</key><array><string>pl.mateusz.corncontrol.automationprobe.host</string></array>
</dict></plist>
EOF
entitlements="$dir/apple-events.entitlements"
cat >"$entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.automation.apple-events</key><true/></dict></plist>
EOF
codesign -s - -f --options runtime --entitlements "$entitlements" "$probe" 2>/dev/null

run() {  # label, host Info.plist extras, host codesign extras…
  local label="$1" extra="$2"; shift 2
  plist pl.mateusz.corncontrol.automationprobe.host Host "$extra" >"$host/Contents/Info.plist"
  codesign -s - -f --options runtime "$@" "$host" 2>/dev/null
  "$lsregister" -f "$host"
  : >"$out"
  "$host/Contents/MacOS/Host" register
  for _ in $(seq 70); do grep -q "consent after" "$out" && break; sleep 1; done
  "$host/Contents/MacOS/Host" unregister
  echo "== $label"
  cat "$out"
}
run "host without the entitlement and usage string" ""
run "host with the entitlement and usage string (answer the prompt)" "$usage" --entitlements "$entitlements"
