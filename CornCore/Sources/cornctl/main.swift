import CornCore
#if canImport(CornXPC)
import CornXPC
#endif
import Foundation

let usage = """
    usage: cornctl [--dev DIR] <command> [options]

    commands (talk to corn-controld):
      status                       Blocks active now, blocking or counting allowance, and their locks.
      list                         All blocks with sites, schedule and lock.
      policy [--at YYYY-MM-DDTHH:MM] [--url URL]...
                                   Which blocks are active at a moment and whether URLs would be blocked.
      add-site BLOCK RULE          Add a web rule (always allowed: it tightens the block).
      remove-site BLOCK RULE       Remove a web rule (needs an unlock if the block is locked).
      enable BLOCK | disable BLOCK
      unlock BLOCK [--text TEXT]   Start an unlock; answer a random-text challenge with --text. An unlock has
                                   no end: the block stays unlocked until it is locked again.
      lock BLOCK                   Lock a block again: end its unlock or cancel a pending one (always allowed).
      export [--to FILE] [--with-sign-ins]
                                   Write the configuration (blocks, filters, locks' settings, not-browsers) as
                                   JSON for `import`, here or on another computer; to the terminal without --to.
                                   Writes nothing when a filter's list address holds a sign-in (a user name,
                                   password, token or key), unless --with-sign-ins says to export it too.
      import --from FILE [--check] Replace the configuration with FILE (JSON); locked blocks and filters can't
                                   get looser. A file without filters keeps the current ones. Says which apps
                                   need a choice here. --check says what would happen and changes nothing.
      filters                      All filters: on or off, lock, list sources (last refresh, entries, last
                                   error), allowlist and extra domains.
      filters enable FILTER | filters disable FILTER
                                   Switch a filter on (always allowed) or off (needs an unlock if it is locked).
      filters unlock FILTER [--text TEXT]
      filters lock FILTER          Lock a filter again.
      filters refresh              Fetch the lists of the filters that are on now.
      not-browsers                 Apps (bundle IDs) marked as not a browser: never read, metered or closed as one.
      not-browsers add BUNDLE_ID   Mark an app as not a browser (refused while any block is locked).
      not-browsers remove BUNDLE_ID
                                   Take an app off the list (always allowed).
      stats [--days N] [--json]    Stopped attempts (sites, apps) and allowance used per block over the last N
                                   days (default 7; 1 is today), top sites and apps, hours and recent stops.
      migrate                      Take over from corn-control-macos.sh (needs the root daemon, the script
                                   unlocked, Protection and Adult on); waits until it is done.
      uninstall [--cancel]         Ask the daemon to take everything down (refused while a block is active,
                                   or a filter other than Protection is on, under a closed lock; filters that
                                   are on wait out their cooldown first). The configuration is not kept.
                                   The app unregisters the services once it is done. --cancel stops a waiting
                                   uninstall, or sets the daemon up again after one that is done.

    offline:
      policy --config FILE [--at …] [--url …]...   Same as policy, for a configuration file.

    --dev DIR reaches a dev daemon started with `corn-controld --dev DIR`.
    BLOCK is a block name (case-insensitive) or its ID; FILTER likewise for filters.
    """

struct Failure: Error, CustomStringConvertible { var description: String }

func value(after flag: String, in args: inout [String]) throws -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count else { throw Failure(description: "\(flag) needs a value") }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

func positional(_ args: inout [String], _ names: String...) throws -> [String] {
    guard args.count == names.count else {
        throw Failure(description: "expected \(names.joined(separator: " ")), got: \(args.joined(separator: " "))")
    }
    defer { args.removeAll() }
    return args
}

func noMoreArguments(_ args: [String]) throws {
    guard args.isEmpty else { throw Failure(description: "unknown arguments: \(args.joined(separator: " "))") }
}

func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

func minutes(_ t: TimeInterval) -> String { "\(Int((t / 60).rounded(.up))) min" }

/// Sends a request and turns refusals and errors into failures.
func send(_ request: DaemonRequest, _ client: DaemonClient) throws -> DaemonReply {
    let reply = try client.send(request)
    switch reply {
    case let .refused(why): throw Failure(description: "refused: \(why)")
    case let .failed(why): throw Failure(description: why)
    default: return reply
    }
}

/// `--dev DIR ` as given on the command line, so printed follow-up commands reach the same daemon.
nonisolated(unsafe) var devPrefix = ""

/// Quotes `s` for a POSIX shell when it needs it.
func shellQuoted(_ s: String) -> String {
    let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/:@%+=,")
    if !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func printMessage(_ reply: DaemonReply) {
    switch reply {
    case let .done(message): print(message)
    case let .challenge(block, text):
        print("type this text to unlock \(block):\n\n  \(text)\n\nthen run: cornctl \(devPrefix)unlock \(shellQuoted(block)) --text '<text>'")
    default: print(reply)
    }
}

func describe(_ lock: BlockStatus.LockStatus) -> String {
    switch lock {
    case .none: "no lock"
    case .locked: "locked"
    case .unlocked(_, true?): "unlocked · lock again any time"
    case let .unlocked(until, _): until.map { "unlocked until \(time($0))" } ?? "unlockable now (lock window)"
    case let .waiting(until): "unlock pending, changes allowed from \(time(until))"
    case .challenge: "unlock challenge pending"
    case .permanent: "always locked"
    }
}

func status(_ client: DaemonClient) throws {
    guard case let .status(report) = try send(.status, client) else { throw Failure(description: "unexpected reply") }
    let active = report.blocks.filter(\.isActive)
    print("at \(report.at.formatted(date: .abbreviated, time: .shortened)): \(active.count) of \(report.blocks.count) blocks active")
    if let c = report.clock {
        print("clock tampering since \(c.since.formatted(date: .abbreviated, time: .shortened)): \(c.summary)")
    }
    for line in report.silenceLines { print(line) }
    for line in report.agentLines { print(line) }
    for b in active {
        let what: String
        switch b.activity {
        case let .metering(remaining): what = "allowance, \(minutes(remaining)) left"
        case .allowanceUsedUp: what = "blocking, allowance used up"
        default: what = "blocking"
        }
        print("  \(b.name): \(what) · \(describe(b.lock))")
    }
    if report.usageReportsMissing && active.contains(where: { $0.activity == .allowanceUsedUp }) {
        print("no usage reports from the agent for over \(Int(Metering.silenceLimit)) s: allowances count as used up")
    }
    let rest = report.blocks.filter { !$0.isActive }
    if !rest.isEmpty {
        print("not active now:")
        for b in rest { print("  \(b.name)\(b.activity == .disabled ? " [disabled]" : "") · \(describe(b.lock))") }
    }
    if let r = report.resolver {
        print("resolver: \(r.summary)")
        if let p = r.policies { print("browser policies: \(p)") }
        for w in r.waiting {
            print("  \(w.filter): loosening change applies at \(w.at.formatted(date: .omitted, time: .standard))")
        }
    }
    if let u = report.uninstall, u != .available { print(u.summary) }
    if let d = report.daemonVersion {
        print("version: corn-controld \(d.summary)" + (report.agentVersion.map { " · agent \($0.summary)" } ?? ""))
    }
    if let why = report.updateWait { print("a new corn-controld is on disk, staying for now: \(why)") }
    // The app's line while the daemon or the agent runs an older build than this cornctl (the one in the bundle).
    if let skew = UpdateSkew(app: ComponentVersion.current, status: report) { print(skew.line(since: Date(), now: Date())) }
}

/// Asks the daemon to uninstall (or, with `--cancel`, to stop or undo it) and says where it stands.
func uninstall(_ args: inout [String], _ client: DaemonClient) throws {
    let cancel = args.first == "--cancel"
    if cancel { args.removeFirst() }
    try noMoreArguments(args)
    printMessage(try send(cancel ? .cancelUninstall : .requestUninstall, client))
    guard !cancel, case let .status(report) = try send(.status, client), let u = report.uninstall else { return }
    print(u.summary)
    if case .done = u { print("corn-control unregisters the daemon and the agent the next time it runs: open it now") }
}

func snapshot(_ client: DaemonClient) throws -> DaemonState {
    guard case let .snapshot(state) = try send(.snapshot, client) else { throw Failure(description: "unexpected reply") }
    return state
}

func list(_ client: DaemonClient) throws {
    let state = try snapshot(client)
    if state.configuration.blocks.isEmpty { print("no blocks") }
    for b in state.configuration.blocks {
        print(Describe.block(b))
        #if os(Linux)
        for rule in b.apps {
            guard let why = LocalApps.here.note(rule) else { continue }
            print("  \(LocalApps.heading(why)): \(Describe.app(rule)) (\(why))")
        }
        #endif
        print("  id: \(b.id.uuidString)")
    }
}

func policy(_ args: inout [String], _ client: DaemonClient) throws {
    var date = Date()
    if let at = try value(after: "--at", in: &args) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let d = f.date(from: at) else { throw Failure(description: "--at expects YYYY-MM-DDTHH:MM (local time)") }
        date = d
    }
    let configPath = try value(after: "--config", in: &args)
    var urls: [String] = []
    while let u = try value(after: "--url", in: &args) { urls.append(u) }
    try noMoreArguments(args)

    let p: EffectivePolicy
    if let configPath {
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        p = EffectivePolicy(configuration: config, at: date)
    } else {
        let state = try snapshot(client)
        p = EffectivePolicy(configuration: state.configuration, at: date, usage: state.usage)
    }
    print("at \(date.formatted(date: .abbreviated, time: .shortened)):")
    if p.active.isEmpty { print("  no active blocks") }
    for a in p.active {
        switch a.state {
        case .blocking: print("  \(a.block.name): blocking")
        case let .metering(_, remaining): print("  \(a.block.name): allowance, \(minutes(remaining)) left")
        }
    }
    for u in urls {
        let by = p.blocks(catching: u)
        let verdict = by.isEmpty ? "allowed" : (p.isBlocked(url: u) ? "BLOCKED" : "counted") + " by " + by.map(\.block.name).joined(separator: ", ")
        print("\(u): \(verdict)")
    }
}

func filters(_ args: inout [String], _ client: DaemonClient) throws {
    let sub = args.first ?? "list"
    if !args.isEmpty { args.removeFirst() }
    switch sub {
    case "list":
        try noMoreArguments(args)
        guard case let .status(report) = try send(.status, client) else { throw Failure(description: "unexpected reply") }
        let config = try snapshot(client).configuration
        if config.filters.isEmpty { print("no filters") }
        for f in config.filters {
            let lock = report.filters.first { $0.id == f.id }.map { describe($0.lock) } ?? "no lock"
            print("\(f.name): \(f.enabled ? "on" : "off") · \(lock)")
            for s in f.sources {
                print("  list (\(s.format.rawValue)): \(s.url)")
                if let l = report.resolver?.list(s) { print("    \(l.summary)") }
            }
            if !f.extraDomains.isEmpty { print("  extra domains: \(f.extraDomains.joined(separator: ", "))") }
            if !f.allowlist.isEmpty { print("  allowlist: \(f.allowlist.joined(separator: ", "))") }
            if let r = f.resolver {
                print("  resolver: upstream \(r.upstream), SafeSearch \(r.safeSearch ? "on" : "off")")
            }
            print("  id: \(f.id.uuidString)")
        }
    case "enable", "disable":
        let a = try positional(&args, "FILTER")
        printMessage(try send(.setFilterEnabled(filter: a[0], enabled: sub == "enable"), client))
    case "unlock":
        let text = try value(after: "--text", in: &args)
        let a = try positional(&args, "FILTER")
        let reply = try send(.unlockFilter(filter: a[0], text: text), client)
        if case let .challenge(name, challenge) = reply {
            print("type this text to unlock \(name):\n\n  \(challenge)\n\nthen run: cornctl \(devPrefix)filters unlock \(shellQuoted(name)) --text '<text>'")
        } else {
            printMessage(reply)
        }
    case "lock":
        let a = try positional(&args, "FILTER")
        printMessage(try send(.lockFilter(filter: a[0]), client))
    case "refresh":
        try noMoreArguments(args)
        printMessage(try send(.refreshFilters, client))
    default:
        throw Failure(description: "unknown filters command \(sub)\n\n\(usage)")
    }
}

func notBrowsers(_ args: inout [String], _ client: DaemonClient) throws {
    let sub = args.first ?? "list"
    if !args.isEmpty { args.removeFirst() }
    switch sub {
    case "list":
        try noMoreArguments(args)
        let ids = try snapshot(client).configuration.notBrowsers
        if ids.isEmpty { print("no apps are marked as not a browser") }
        for id in ids { print(id) }
    case "add":
        let a = try positional(&args, "BUNDLE_ID")
        printMessage(try send(.addNotBrowser(a[0]), client))
    case "remove":
        let a = try positional(&args, "BUNDLE_ID")
        printMessage(try send(.removeNotBrowser(a[0]), client))
    default:
        throw Failure(description: "unknown not-browsers command \(sub)\n\n\(usage)")
    }
}

/// Writes the configuration as JSON, to a file only its owner may read (it lists what the user blocks) or the terminal.
func exportConfiguration(_ args: inout [String], _ client: DaemonClient) throws {
    let withSignIns = args.contains("--with-sign-ins")
    args.removeAll { $0 == "--with-sign-ins" }
    let path = try value(after: "--to", in: &args)
    try noMoreArguments(args)
    let config = try ConfigurationFile.exported(snapshot(client), withSignIns: withSignIns)
    let data = try ConfigurationFile.encode(config)
    if let path {
        // Nothing else goes into a pipe or terminal named by --to.
        if try NewFile.writePrivate(data, to: path) {
            print("exported \(config.blocks.count) block\(config.blocks.count == 1 ? "" : "s") and \(config.filters.count) filter\(config.filters.count == 1 ? "" : "s") to \(path)")
        }
    } else {
        try FileHandle.standardOutput.write(contentsOf: data)
    }
    let names = ConfigurationFile.filtersWithSignIn(config)
    if !names.isEmpty {
        FileHandle.standardError.write(Data("cornctl: a list address of \(names.joined(separator: ", ")) holds a sign-in, which is exported too: keep it to yourself\n".utf8))
    }
}

/// Imports a configuration, or with `--check` only says what that would do, and what needs a choice here.
func importConfiguration(_ args: inout [String], _ client: DaemonClient) throws {
    let check = args.contains("--check")
    args.removeAll { $0 == "--check" }
    guard let path = try value(after: "--from", in: &args) else { throw Failure(description: "--from FILE is required") }
    try noMoreArguments(args)
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let config: Configuration
    do { config = try ConfigurationFile.decode(data) } catch {
        throw Failure(description: "\(path) is not a valid configuration: \(error)")
    }
    let report = ImportReport(config, over: try snapshot(client).configuration)
    if check {
        report.lines(done: false).forEach { print($0) }
        let reply = try client.send(.checkImport(config))
        // A daemon from before the check can't decode the request.
        if case let .failed(why) = reply, why.hasPrefix("bad request") {
            throw Failure(description: "this corn-controld can't check an import; update corn-control")
        }
        switch reply {
        case let .refused(why): throw Failure(description: "the import would be refused: \(why)")
        case let .failed(why): throw Failure(description: why)
        default: printMessage(reply)
        }
        return
    }
    printMessage(try send(.importConfiguration(config), client))
    report.lines(done: true).forEach { print($0) }
}

/// Prints the statistics of the last `--days` days, as text or as JSON.
func stats(_ args: inout [String], _ client: DaemonClient) throws {
    let json = args.contains("--json")
    args.removeAll { $0 == "--json" }
    var days = 7
    if let given = try value(after: "--days", in: &args) {
        guard let n = Int(given), (1...BlockStats.retentionDays).contains(n) else {
            throw Failure(description: "--days takes a number from 1 to \(BlockStats.retentionDays)")
        }
        days = n
    }
    try noMoreArguments(args)
    let report: StatsReport
    switch try client.send(.stats(days: days)) {
    case let .stats(r): report = r
    // A daemon from before statistics can't decode the request.
    case let .failed(why) where why.hasPrefix("bad request"):
        throw Failure(description: "this corn-controld keeps no statistics; update corn-control")
    case let .failed(why), let .refused(why): throw Failure(description: why)
    default: throw Failure(description: "unexpected reply")
    }
    if json {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        print(String(decoding: try e.encode(report), as: UTF8.self))
        return
    }
    print(StatsText.lines(report).joined(separator: "\n"))
}

/// Starts the migration from the script and follows it in `status` until it ends (or 15 minutes pass).
func migrate(_ client: DaemonClient) throws {
    let reply = try send(.migrateFromScript, client)
    guard case let .done(message) = reply else {
        printMessage(reply)
        exit(1)
    }
    print(message)
    var last = ""
    let deadline = Date().addingTimeInterval(15 * 60)
    while Date() < deadline {
        Thread.sleep(forTimeInterval: 1)
        guard case let .status(report) = try send(.status, client), let state = report.resolver?.state else { continue }
        switch state {
        case let .migrating(step):
            if step != last { print("  \(step)…") }
            last = step
        case .running:
            print("done: the daemon's resolver runs, corn-control-macos.sh is gone")
            return
        case let .migrationFailed(why), let .failed(why):
            throw Failure(description: "the migration failed: \(why)")
        default:
            // Before the migration's first step shows, a pass may still report the script.
            continue
        }
    }
    throw Failure(description: "the migration didn't finish within 15 minutes; see `cornctl status`")
}

var args = Array(CommandLine.arguments.dropFirst())
do {
    let dev = try value(after: "--dev", in: &args)
    devPrefix = dev.map { "--dev \(shellQuoted($0)) " } ?? ""
    let endpoint = dev.map { DaemonEndpoint.dev(directory: URL(fileURLWithPath: $0)) } ?? .production
    let client = DaemonClient(endpoint: endpoint)
    let command = args.first
    if command != nil { args.removeFirst() }
    switch command {
    case "status":
        try noMoreArguments(args)
        try status(client)
    case "list":
        try noMoreArguments(args)
        try list(client)
    case "policy":
        try policy(&args, client)
    case "add-site":
        let a = try positional(&args, "BLOCK", "RULE")
        printMessage(try send(.addSite(block: a[0], rule: a[1]), client))
    case "remove-site":
        let a = try positional(&args, "BLOCK", "RULE")
        printMessage(try send(.removeSite(block: a[0], rule: a[1]), client))
    case "enable", "disable":
        let a = try positional(&args, "BLOCK")
        printMessage(try send(.setEnabled(block: a[0], enabled: command == "enable"), client))
    case "unlock":
        let text = try value(after: "--text", in: &args)
        let a = try positional(&args, "BLOCK")
        printMessage(try send(.unlock(block: a[0], text: text), client))
    case "lock":
        let a = try positional(&args, "BLOCK")
        printMessage(try send(.lock(block: a[0]), client))
    case "export":
        try exportConfiguration(&args, client)
    case "import":
        try importConfiguration(&args, client)
    case "filters":
        try filters(&args, client)
    case "not-browsers":
        try notBrowsers(&args, client)
    case "stats":
        try stats(&args, client)
    case "migrate":
        try noMoreArguments(args)
        try migrate(client)
    case "uninstall":
        try uninstall(&args, client)
    case nil, "help", "-h", "--help":
        print(usage)
    default:
        throw Failure(description: "unknown command \(command!)\n\n\(usage)")
    }
} catch {
    FileHandle.standardError.write(Data("cornctl: \(error)\n".utf8))
    exit(1)
}
