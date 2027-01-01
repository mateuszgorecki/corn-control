import CornCore
import CornSocket
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// `corn-controld` on Linux: the root daemon, single source of truth for configuration, locks, schedule and
/// trusted time; answers `cornctl` over a Unix socket and closes the applications an active block catches.
///
///     corn-controld                     production: root, under systemd (`Linux/corn-controld.service`), store in
///                                       /var/lib/corn-control, socket /run/corn-control/daemon.sock
///     corn-controld --set-owner USER    root: the one user besides root the production daemon serves
///     corn-controld --cooldown SECONDS  Debug builds, production: how long a loosening filter change waits (a test
///                                       switch for the VM test, which runs the daemon under its own unit)
///     corn-controld --dev DIR           dev: runs in the foreground as the current user, store and socket in DIR;
///                                       writes the resolver's files only
///         [--no-backstop]               dev test switch: no process backstop
///         [--watch-binary]              Debug builds: exit when the executable is replaced, as production does
///
/// The macOS daemon is `Daemon/Sources`; this one shares its rules through `CornCore`.

signal(SIGPIPE, SIG_IGN)

/// The production store, root only.
let productionStore = URL(fileURLWithPath: "/var/lib/corn-control", isDirectory: true)

/// Serves `socket` from `store` until killed. `onlyUID` limits the process backstop to one user's processes (the
/// unprivileged dev daemon); `backstop` false (a dev test switch) runs none. `networkTime` asks network time after
/// a reboot (production only). `watchBinary` exits once an update replaced the executable on disk, so systemd
/// starts the new one. `system` runs the resolver, the nftables table and the system DNS for real (production);
/// without it only the resolver's files are written. `presets` gives a store without filters the built-in ones
/// (production). `cooldown` is how long a loosening filter change waits.
func serve(store: Store, socket: String, access: @escaping @Sendable () -> PeerPolicy, onlyUID: UInt32? = nil,
           backstop: Bool = true, networkTime: Bool = false, watchBinary: Bool = false, system: Bool = false,
           presets: Bool = false, cooldown: TimeInterval = ResolverCooldown.standard) -> Never {
    let time = TrustedTime(store: store)
    let service: DaemonService
    do {
        service = try DaemonService(store: store, access: access, time: time, presets: presets)
    } catch {
        say("can't load the store in \(store.directory.path): \(error)")
        exit(1)
    }
    let paths = ResolverPaths.linux(store: store.directory)
    if system {
        for path in UnfinishedFiles(store: store.directory).removeLeft() { say("left \(path) as it is: it can't be told to be mine, or removed") }
    }
    let linux = system ? LinuxResolverSystem(paths: paths) : nil
    let policies = system
        ? PolicyGuard(paths: PolicyPaths(store: store.directory, fileExtension: "json"), files: BrowserPolicies.linux(), system: LinuxPolicySystem())
        : nil
    let resolver = ResolverService(queue: service.queue, paths: paths, system: linux, policies: policies,
                                   cleanUp: linux.map { l in { try l.removeCache() } },
                                   cooldown: cooldown, instant: time.instant, uninstalled: { service.isUninstalled }) {
        service.resolverInputs()
    }
    resolver.onPass = { service.finishUninstallIfReady() }
    service.resolver = resolver
    if cooldown != ResolverCooldown.standard { say("test switch: loosening filter changes wait \(Int(cooldown)) s") }
    let server: SocketServer
    do {
        server = try SocketServer(path: socket, admit: { service.admit($0) },
                                  failure: { (try? DaemonWire.encode(DaemonReply.failed($0))) ?? Data() },
                                  handle: { data, peer, reply in service.handle(data, from: peer, reply: reply) })
    } catch {
        say("can't serve \(socket): \(error)")
        exit(1)
    }
    server.start()
    let ticker = Ticker(queue: service.queue, now: time.now) { reason in service.tick(reason: reason) }
    ticker.start()
    resolver.start()
    let check = NetworkTimeCheck(queue: service.queue, time: time) { back in
        service.timeConfirmed(back: back)
        ticker.fire("network time")
    }
    if networkTime { check.start() }
    let session = SessionGuardCache()
    // The session's user: the owner in production, the dev daemon's own user.
    let user = { @Sendable () -> UInt32? in
        let policy = access()
        return policy.owner ?? (policy.daemonUID == 0 ? nil : policy.daemonUID)
    }
    let watch = ProcessWatch(queue: service.queue, backstop: .linux(onlyUID: onlyUID, session: session), session: session,
                             user: user, now: time.now, stopped: { service.recordStop($0) }) { service.backstopInputs() }
    // The heartbeat tells the next start how long the daemon was not running.
    let heartbeat = DispatchSource.makeTimerSource(queue: service.queue)
    heartbeat.schedule(deadline: .now() + Heartbeat.interval, repeating: Heartbeat.interval, leeway: .seconds(1))
    heartbeat.setEventHandler { service.beat() }
    heartbeat.resume()
    if backstop {
        watch.start()
    } else {
        say("test switch: process backstop off")
    }
    let update = BinaryWatcher(queue: service.queue) { service.exitForUpdate(noticed: $0) }
    if watchBinary {
        if update.watching {
            update.start()
            service.update = update
        } else {
            say("can't read my own executable: updates take effect at the next start")
        }
    }
    say("corn-controld serving \(socket), store \(store.directory.path)")
    withExtendedLifetime((server, ticker, watch, heartbeat, check, update, resolver)) { dispatchMain() }
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("corn-controld: \(message)\n".utf8))
    exit(code)
}

#if DEBUG
    let isDebugBuild = true
#else
    let isDebugBuild = false
#endif

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--set-owner" {
    guard arguments.count == 2 else { fail("usage: corn-controld --set-owner USER") }
    guard getuid() == 0 else { fail("--set-owner needs root") }
    guard let uid = OwnerFile.uid(of: arguments[1]), uid != 0 else { fail("no user \(arguments[1]) other than root") }
    do { try OwnerFile.write(uid, directory: productionStore) } catch { fail("\(error)", code: 1) }
    print("corn-controld now serves root and uid \(uid) (restart not needed)")
    exit(0)
}

// A test switch of the production daemon in Debug builds: the VM test runs it under its unit with a short cooldown.
var productionCooldown = ResolverCooldown.standard
if arguments.first == "--cooldown" {
    guard isDebugBuild else { fail("--cooldown is only available in Debug builds") }
    guard arguments.count == 2, let s = TimeInterval(arguments[1]), s >= 0, s.isFinite else {
        fail("usage: corn-controld --cooldown SECONDS")
    }
    productionCooldown = s
    arguments = []
}

let options: DaemonArguments
do {
    options = try DaemonArguments.parse(arguments, debug: isDebugBuild)
} catch {
    fail("\(error)")
}
if options.system || options.guardDelay != nil {
    fail("--system and --guard-delay are not available on Linux: the production daemon runs the resolver, the dev daemon writes its files only")
}
switch options.mode {
case .production:
    guard getuid() == 0 else { fail("the production daemon runs as root (use --dev DIR for development)") }
    let socket = DaemonSocket.production
    mkdir((socket as NSString).deletingLastPathComponent, 0o755)
    let owner = { @Sendable in OwnerFile.read(directory: productionStore) }
    if owner() == nil { say("no owner set: only root is served (`corn-controld --set-owner USER`)") }
    // The agent is the root-owned `corn-control-agent` installed next to this daemon.
    let daemonPath = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
    let agentPath = (daemonPath as NSString).deletingLastPathComponent + "/corn-control-agent"
    say("usage reports are taken from \(agentPath) only")
    serve(store: Store(directory: productionStore), socket: socket,
          access: { PeerPolicy(daemonUID: 0, owner: owner(), agent: .installed([agentPath])) },
          networkTime: true, watchBinary: true, system: true, presets: true, cooldown: productionCooldown)
case let .devLauncher(directory), let .devServe(directory):
    // No launchd job to start here: the dev daemon runs in the foreground.
    let dir = URL(fileURLWithPath: directory, isDirectory: true)
    let uid = getuid()
    serve(store: Store(directory: dir), socket: DaemonSocket.dev(directory: dir),
          access: { PeerPolicy(daemonUID: uid, owner: nil, agent: .anyClient) }, onlyUID: uid,
          backstop: options.backstop, watchBinary: options.watchBinary,
          cooldown: options.cooldown ?? ResolverCooldown.standard)
}
