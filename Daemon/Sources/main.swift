import CornCore
import CornXPC
import Foundation

/// `corn-controld`: the root daemon, single source of truth for configuration, locks and schedule.
///
///     corn-controld              production: LaunchDaemon, store in /Library/Application Support/corn-control
///     corn-controld --dev DIR    dev: runs as the current user, store in DIR, any local client allowed
///         [--no-backstop]        dev test switch: no process backstop, so only the agent closes apps
///         [--cooldown SECONDS]   Debug builds: how long a loosening filter change waits (default 30 min)
///         [--system]             Debug builds, root: run the real resolver, pf and DNS settings (test names)
///         [--watch-binary]       Debug builds: exit when the executable is replaced, as production does
///         [--guard-delay SECONDS] Debug builds: every resolver guard pass holds the guard this long (logged)
///
/// See `DaemonArguments`.

setvbuf(stdout, nil, _IOLBF, 0)

/// Serves `endpoint` from `store` until killed.
/// `onlyUID` limits the process backstop to one user's processes (the unprivileged dev daemon); `backstop`
/// false (a dev test switch) runs none.
/// `presets` gives a store without filters the built-in ones (production only: a dev store stays as tests
/// set it up, so no list is fetched from the internet).
/// `system` runs the resolver and writes the browser policies for real (production and the root test mode,
/// which uses test names and test preference domains); without it only the resolver's files are written. `cooldown` is how long a loosening filter change waits.
/// `networkTime` asks network time after a reboot (production only: the dev daemon keeps its reboot holds,
/// the offline fallback, and fetches nothing).
/// `watchBinary` exits once an update replaced the executable on disk, so launchd's KeepAlive starts the new one
/// (production, and the dev test switch). `guardDelay` holds every resolver guard pass that long (a test switch).
/// `commandLink` keeps `cornctl` on PATH (production only).
func serve(store: Store, endpoint: DaemonEndpoint, clients: ClientCheck, onlyUID: UInt32? = nil,
           backstop: Bool = true, presets: Bool = false, networkTime: Bool = false, system: SystemResolver? = nil,
           names: ResolverNames = .production, cooldown: TimeInterval = ResolverCooldown.standard,
           watchBinary: Bool = false, guardDelay: TimeInterval? = nil, commandLink: Bool = false) -> Never {
    let service: DaemonService
    let time = TrustedTime(store: store)
    do {
        service = try DaemonService(store: store, clients: clients, time: time, presets: presets)
    } catch {
        say("can't load the store in \(store.directory.path): \(error)")
        exit(1)
    }
    // The root test mode writes test preference domains no browser reads.
    let resolver = ResolverService(queue: service.queue, store: store.directory, names: names, system: system,
                                   policies: names == .test ? BrowserPolicies.test : BrowserPolicies.production,
                                   cooldown: cooldown, guardDelay: guardDelay, instant: time.instant,
                                   uninstalled: { service.isUninstalled }) { service.resolverInputs() }
    resolver.onPass = { service.finishUninstallIfReady() }
    service.resolver = resolver
    if commandLink {
        service.commandLink = CommandLinkKeeper()
        if service.commandLink == nil { say("not inside an app bundle: cornctl isn't linked into /usr/local/bin") }
    }
    let listener = NSXPCListener(machServiceName: endpoint.serviceName)
    listener.delegate = service
    listener.resume()
    let ticker = Ticker(queue: service.queue, now: time.now) { reason in service.tick(reason: reason) }
    ticker.start()
    resolver.start()
    let check = NetworkTimeCheck(queue: service.queue, time: time) { back in service.timeConfirmed(back: back) }
    if networkTime { check.start() }
    // Only where the daemon checks its clients' code signature can an agent be locked out by an update.
    var staleAgents: StaleAgents?
    if case .requirement = clients, let daemon = Bundle.main.executablePath {
        let agent = StaleAgents.agentPath(daemon: daemon)
        staleAgents = StaleAgents(paths: [agent, URL(fileURLWithPath: agent).resolvingSymlinksInPath().path])
    }
    let watch = ProcessWatch(queue: service.queue, backstop: .current(onlyUID: onlyUID), now: time.now,
                             stopped: { service.recordStop($0) }, staleAgents: staleAgents,
                             agentQuietFor: { service.agentQuietFor() }) {
        service.backstopInputs()
    }
    // The heartbeat tells the next start how long the daemon was not running.
    let heartbeat = DispatchSource.makeTimerSource(queue: service.queue)
    heartbeat.schedule(deadline: .now() + Heartbeat.interval, repeating: Heartbeat.interval, leeway: .seconds(1))
    heartbeat.setEventHandler { service.beat() }
    heartbeat.resume()
    service.queue.async { service.syncCommandLink() }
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
            if !update.hasEvents { say("no file-system events for my executable: checking it every \(Int(BinaryWatch.interval)) s") }
        } else {
            say("can't read my own executable: updates take effect at the next start")
        }
    }
    if cooldown != ResolverCooldown.standard { say("test switch: loosening filter changes wait \(Int(cooldown)) s") }
    say("corn-controld serving \(endpoint.serviceName), store \(store.directory.path)")
    withExtendedLifetime((listener, ticker, watch, resolver, heartbeat, check, update)) { dispatchMain() }
}

#if DEBUG
    let isDebugBuild = true
#else
    let isDebugBuild = false
#endif

let options: DaemonArguments
do {
    options = try DaemonArguments.parse(Array(CommandLine.arguments.dropFirst()), debug: isDebugBuild)
} catch {
    FileHandle.standardError.write(Data("corn-controld: \(error)\n".utf8))
    exit(2)
}
if options.system && getuid() != 0 {
    FileHandle.standardError.write(Data("corn-controld: --system needs root\n".utf8))
    exit(2)
}
switch options.mode {
case .production:
    let clients = ClientCheck.production(team: CodeSigning.ownTeamID())
    if clients == .nobody {
        say("no usable Team ID in my signature: every XPC client will be refused (use --dev DIR for development)")
    }
    serve(store: Store(directory: Store.productionDirectory), endpoint: .production, clients: clients, presets: true,
          networkTime: true, system: SystemResolver(), watchBinary: true, commandLink: true)
case let .devLauncher(directory):
    do { try DevLauncher.run(directory: URL(fileURLWithPath: directory), switches: options.switches) } catch {
        FileHandle.standardError.write(Data("corn-controld: \(error)\n".utf8))
        exit(1)
    }
case let .devServe(directory):
    // Started by launchd from the plist DevLauncher wrote.
    let dir = URL(fileURLWithPath: directory, isDirectory: true)
    serve(store: Store(directory: dir), endpoint: .dev(directory: dir), clients: .anyone, onlyUID: getuid(),
          backstop: options.backstop, system: options.system ? SystemResolver() : nil,
          names: options.system ? .test : .production, cooldown: options.cooldown ?? ResolverCooldown.standard,
          watchBinary: options.watchBinary, guardDelay: options.guardDelay)
}
