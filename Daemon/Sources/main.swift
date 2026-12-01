import CornCore
import CornXPC
import Foundation

/// `corn-controld`: the root daemon, single source of truth for configuration, locks and schedule.
///
///     corn-controld              production: LaunchDaemon, store in /Library/Application Support/corn-control
///     corn-controld --dev DIR    dev: runs as the current user, store in DIR, any local client allowed
let usage = "usage: corn-controld [--dev DIR]"

setvbuf(stdout, nil, _IOLBF, 0)

/// Serves `endpoint` from `store` until killed.
/// `onlyUID` limits the process backstop to one user's processes (the unprivileged dev daemon).
func serve(store: Store, endpoint: DaemonEndpoint, clients: ClientCheck, onlyUID: UInt32? = nil) -> Never {
    let service: DaemonService
    do {
        service = try DaemonService(store: store, clients: clients)
    } catch {
        say("can't load the store in \(store.directory.path): \(error)")
        exit(1)
    }
    let listener = NSXPCListener(machServiceName: endpoint.serviceName)
    listener.delegate = service
    listener.resume()
    let ticker = Ticker(queue: service.queue) { reason in service.tick(reason: reason) }
    ticker.start()
    let watch = ProcessWatch(queue: service.queue, protected: .current(onlyUID: onlyUID)) { service.policy() }
    watch.start()
    say("corn-controld serving \(endpoint.serviceName), store \(store.directory.path)")
    withExtendedLifetime((listener, ticker, watch)) { dispatchMain() }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case nil:
    let clients = ClientCheck.production(team: CodeSigning.ownTeamID())
    if clients == .nobody {
        say("no usable Team ID in my signature: every XPC client will be refused (use --dev DIR for development)")
    }
    serve(store: Store(directory: Store.productionDirectory), endpoint: .production, clients: clients)
case "--dev" where args.count == 2:
    do { try DevLauncher.run(directory: URL(fileURLWithPath: args[1])) } catch {
        FileHandle.standardError.write(Data("corn-controld: \(error)\n".utf8))
        exit(1)
    }
case "--dev-serve" where args.count == 2:
    // Started by launchd from the plist DevLauncher wrote.
    let dir = URL(fileURLWithPath: args[1], isDirectory: true)
    serve(store: Store(directory: dir), endpoint: .dev(directory: dir), clients: .anyone, onlyUID: getuid())
default:
    FileHandle.standardError.write(Data("\(usage)\n".utf8))
    exit(2)
}
