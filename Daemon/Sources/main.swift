import CornCore
import CornXPC
import Foundation

/// `corn-controld`: the root daemon, single source of truth for configuration, locks and schedule.
///
///     corn-controld              production: LaunchDaemon, store in /Library/Application Support/corn-control
///     corn-controld --dev DIR    dev: runs as the current user, store in DIR, any local client allowed
///         [--no-backstop]        dev test switch: no process backstop, so only the agent closes apps
let usage = "usage: corn-controld [--dev DIR [--no-backstop]]"

setvbuf(stdout, nil, _IOLBF, 0)

/// Serves `endpoint` from `store` until killed.
/// `onlyUID` limits the process backstop to one user's processes (the unprivileged dev daemon); `backstop`
/// false (a dev test switch) runs none.
/// `presets` gives a store without filters the built-in ones (production only: a dev store stays as tests
/// set it up, so no list is fetched from the internet).
func serve(store: Store, endpoint: DaemonEndpoint, clients: ClientCheck, onlyUID: UInt32? = nil,
           backstop: Bool = true, presets: Bool = false) -> Never {
    let service: DaemonService
    do {
        service = try DaemonService(store: store, clients: clients, presets: presets)
    } catch {
        say("can't load the store in \(store.directory.path): \(error)")
        exit(1)
    }
    let resolver = ResolverService(queue: service.queue, store: .init(store: store.directory)) { service.resolverInputs() }
    service.resolver = resolver
    let listener = NSXPCListener(machServiceName: endpoint.serviceName)
    listener.delegate = service
    listener.resume()
    let ticker = Ticker(queue: service.queue) { reason in service.tick(reason: reason) }
    ticker.start()
    resolver.start()
    let watch = ProcessWatch(queue: service.queue, backstop: .current(onlyUID: onlyUID)) { service.policy() }
    if backstop {
        watch.start()
    } else {
        say("test switch: process backstop off")
    }
    say("corn-controld serving \(endpoint.serviceName), store \(store.directory.path)")
    withExtendedLifetime((listener, ticker, watch, resolver)) { dispatchMain() }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case nil:
    let clients = ClientCheck.production(team: CodeSigning.ownTeamID())
    if clients == .nobody {
        say("no usable Team ID in my signature: every XPC client will be refused (use --dev DIR for development)")
    }
    serve(store: Store(directory: Store.productionDirectory), endpoint: .production, clients: clients, presets: true)
case "--dev" where args.count == 2 || (args.count == 3 && args[2] == "--no-backstop"):
    do { try DevLauncher.run(directory: URL(fileURLWithPath: args[1]), backstop: args.count == 2) } catch {
        FileHandle.standardError.write(Data("corn-controld: \(error)\n".utf8))
        exit(1)
    }
case "--dev-serve" where args.count == 2 || (args.count == 3 && args[2] == "--no-backstop"):
    // Started by launchd from the plist DevLauncher wrote.
    let dir = URL(fileURLWithPath: args[1], isDirectory: true)
    serve(store: Store(directory: dir), endpoint: .dev(directory: dir), clients: .anyone, onlyUID: getuid(),
          backstop: args.count == 2)
default:
    FileHandle.standardError.write(Data("\(usage)\n".utf8))
    exit(2)
}
