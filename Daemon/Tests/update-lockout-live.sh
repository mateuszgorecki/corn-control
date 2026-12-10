#!/usr/bin/env bash
# Live proof of why an agent goes silent after an update in a team-signed install: the production daemon checks
# every XPC connection against our team's code requirement, and once an update replaced the agent's executable
# on disk, the still-running agent no longer matches its file, so every new connection of it is refused.
# A probe server (built here, unsigned) serves the dev Mach service of a folder with that requirement and logs
# every request it accepts; a copy of a team-signed agent runs against it (`--dev`). It checks that:
#   1. the agent's requests are accepted;
#   2. once another team-signed executable is moved over the agent's file, none is accepted any more while the
#      same agent process keeps running;
#   3. with its own file back, the same process is accepted again.
# Needs a GUI session and a team-signed CornControl.app (default /Applications/CornControl.app). Takes 40 s.
#
#   Daemon/Tests/update-lockout-live.sh [TEAM_SIGNED_APP]
set -euo pipefail
app="${1:-/Applications/CornControl.app}"
agent_app="$app/Contents/Library/LoginItems/CornControlAgent.app"
team="$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "FAIL: $app is not team-signed" >&2; exit 1; }
work="$(cd "$(mktemp -d -t corn-control-lockout)" && pwd -P)"
uid="$(id -u)"
server_label="corn-control-lockout-server.${work##*/}"
agent_label="corn-control-lockout-agent.${work##*/}"
cleanup() {
  launchctl bootout "gui/$uid/$agent_label" 2>/dev/null || true
  launchctl bootout "gui/$uid/$server_label" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; cat "$work/server.out" >&2 || true; exit 1; }
accepted() { grep -c "request accepted" "$work/server.out" || true; }

cat >"$work/server.swift" <<EOF
import Foundation
@objc(CornDaemonXPC) protocol CornDaemonXPC { func handle(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) }
func fnv1a(_ s: String) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
    return String(h, radix: 16)
}
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
let name = "pl.mateusz.corncontrol.daemon.dev." + fnv1a(dir)
if CommandLine.arguments.count > 2 { print(name); exit(0) }
setvbuf(stdout, nil, _IOLBF, 0)
final class Server: NSObject, NSXPCListenerDelegate, CornDaemonXPC {
    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.setCodeSigningRequirement("anchor apple generic and certificate leaf[subject.OU] = \"$team\"")
        c.exportedInterface = NSXPCInterface(with: CornDaemonXPC.self)
        c.exportedObject = self
        c.resume()
        return true
    }
    func handle(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        print("request accepted")
        reply(Data())
    }
}
let server = Server()
let listener = NSXPCListener(machServiceName: name)
listener.delegate = server
listener.resume()
dispatchMain()
EOF
swiftc -O "$work/server.swift" -o "$work/server" 2>/dev/null || fail "can't build the probe server"
mkdir -p "$work/dir"
service="$("$work/server" "$work/dir" name)"
plist() {
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>%s</string>%s</dict></plist>\n' "$1" "$2"
}
plist "$server_label" "<key>ProgramArguments</key><array><string>$work/server</string><string>$work/dir</string></array>
  <key>MachServices</key><dict><key>$service</key><true/></dict>
  <key>StandardOutPath</key><string>$work/server.out</string>" >"$work/server.plist"
ditto "$agent_app" "$work/CornControlAgent.app"
exe="$work/CornControlAgent.app/Contents/MacOS/CornControlAgent"
plist "$agent_label" "<key>ProgramArguments</key><array><string>$exe</string><string>--dev</string><string>$work/dir</string></array>
  <key>RunAtLoad</key><true/>" >"$work/agent.plist"
: >"$work/server.out"
launchctl bootstrap "gui/$uid" "$work/server.plist" || fail "can't start the probe server"
launchctl bootstrap "gui/$uid" "$work/agent.plist" || fail "can't start the agent copy"
pid_of() { launchctl print "gui/$uid/$agent_label" | sed -n 's/^[[:space:]]*pid = //p'; }

echo "1. the team-signed agent ($team) is accepted"
sleep 8
before="$(accepted)"
(( before > 0 )) || fail "no request of the agent was accepted"
agent_pid="$(pid_of)"
echo "   $before requests accepted from pid $agent_pid"

echo "2. another team-signed file moved over the agent's: its requests are refused"
cp "$app/Contents/MacOS/CornControl" "$exe.new"
mv -f "$exe.new" "$exe"
sleep 2
mark="$(accepted)"
sleep 10
[[ "$(pid_of)" == "$agent_pid" ]] || fail "the agent process changed"
(( $(accepted) == mark )) || fail "the agent running from a replaced file was still accepted"
echo "   none accepted in 10 s; pid $agent_pid still runs"

echo "3. its own file back: accepted again"
cp "$agent_app/Contents/MacOS/CornControlAgent" "$exe.new"
mv -f "$exe.new" "$exe"
sleep 8
(( $(accepted) > mark )) || fail "the agent was not accepted with its own file back"
echo "update-lockout-live: ok (a running agent whose file an update replaced is refused by our code requirement)"
