import CornCore
import Foundation

let usage = """
    usage: cornctl <command> [options]

    commands:
      policy --config FILE [--at YYYY-MM-DDTHH:MM] [--url URL]...
          Show which blocks are active at a moment and whether URLs would be blocked.
      help
    """

struct Failure: Error, CustomStringConvertible { var description: String }

func value(after flag: String, in args: inout [String]) throws -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count else { throw Failure(description: "\(flag) needs a value") }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

func flag(_ name: String, in args: inout [String]) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func encoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    e.dateEncodingStrategy = .iso8601
    return e
}

func policy(_ args: inout [String]) throws {
    guard let path = try value(after: "--config", in: &args) else { throw Failure(description: "--config FILE is required") }
    var date = Date()
    if let at = try value(after: "--at", in: &args) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard let d = f.date(from: at) else { throw Failure(description: "--at expects YYYY-MM-DDTHH:MM (local time)") }
        date = d
    }
    var urls: [String] = []
    while let u = try value(after: "--url", in: &args) { urls.append(u) }
    guard args.isEmpty else { throw Failure(description: "unknown arguments: \(args.joined(separator: " "))") }

    let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let p = EffectivePolicy(configuration: config, at: date)
    print("at \(date.formatted(date: .abbreviated, time: .shortened)):")
    if p.active.isEmpty { print("  no active blocks") }
    for a in p.active {
        switch a.state {
        case .blocking: print("  \(a.block.name): blocking")
        case let .metering(_, remaining): print("  \(a.block.name): allowance, \(Int(remaining / 60)) min left")
        }
    }
    for u in urls {
        let by = p.blocks(catching: u)
        let verdict = by.isEmpty ? "allowed" : (p.isBlocked(url: u) ? "BLOCKED" : "counted") + " by " + by.map(\.block.name).joined(separator: ", ")
        print("\(u): \(verdict)")
    }
}

var args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "policy":
        args.removeFirst()
        try policy(&args)
    case nil, "help", "-h", "--help":
        print(usage)
    default:
        throw Failure(description: "unknown command \(args[0])\n\n\(usage)")
    }
} catch {
    FileHandle.standardError.write(Data("cornctl: \(error)\n".utf8))
    exit(1)
}
