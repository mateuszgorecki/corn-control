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
func serve(store: Store, endpoint: DaemonEndpoint, clients: ClientCheck) -> Never {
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
    say("corn-controld serving \(endpoint.serviceName), store \(store.directory.path)")
    withExtendedLifetime((listener, ticker)) { dispatchMain() }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case nil:
    let clients: ClientCheck
    if let team = CodeSigning.ownTeamID() {
        clients = .requirement(CodeSigning.clientRequirement(team: team))
    } else {
        say("no Team ID in my signature: every XPC client will be refused (use --dev DIR for development)")
        clients = .nobody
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
    serve(store: Store(directory: dir), endpoint: .dev(directory: dir), clients: .anyone)
default:
    FileHandle.standardError.write(Data("\(usage)\n".utf8))
    exit(2)
}
