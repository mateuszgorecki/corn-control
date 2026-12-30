import Foundation

/// Where an uninstall stands; kept in the daemon's state, so it survives a restart.
///
/// An uninstall is refused while a block is active, or a filter other than Protection is on, under a
/// closed lock. Otherwise the daemon aims the resolver at no filter at all: whatever was on (Protection above all) goes the way a filter switched
/// off goes, through the resolver's cooldown (`ResolverCooldown`), which a restart keeps. With nothing
/// left to wait for it takes everything down at once and the state becomes a tombstone: an empty
/// configuration the daemon sets nothing up from, until the user sets it up again.
public enum UninstallPhase: Codable, Hashable, Sendable {
    /// Asked for at this time; the filters that were on are waiting out their cooldown.
    case requested(at: Date)
    /// Everything was taken down at this time; the app may unregister the services.
    case done(at: Date)
}

/// The uninstall as clients see it in `StatusReport`.
public enum UninstallStatus: Codable, Hashable, Sendable {
    /// Nothing stands in the way: an uninstall would start now.
    case available
    /// A block is active, or a filter is on, under a closed lock (why, naming them).
    case refused(String)
    /// Asked for; `until` is when the last filter's cooldown ends, `nil` once nothing waits.
    case waiting(until: Date?)
    /// Everything is down: the services can be unregistered.
    case done(at: Date)

    /// One line for `cornctl status` and the app.
    public var summary: String {
        switch self {
        case .available: "uninstalling is possible now"
        case let .refused(why): "uninstalling is not possible now: \(why)"
        case let .waiting(until):
            until.map { "uninstalling: Protection goes away at \($0.formatted(date: .omitted, time: .shortened))" }
                ?? "uninstalling: taking everything down"
        case let .done(at): "uninstalled at \(at.formatted(date: .abbreviated, time: .shortened))"
        }
    }
}

/// The pure decisions of an uninstall.
public enum Uninstall {
    /// The filters the resolver aims at: none while an uninstall is asked for or done.
    public static func resolverFilters(_ configured: [Filter], phase: UninstallPhase?) -> [Filter] {
        phase == nil ? configured : []
    }

    /// Whether the takedown can finish: the resolver enforces no filter that is on and none is waiting,
    /// and the system side (service, pf, DNS, browser policies) is down.
    public static func resolverGone(_ cooldown: ResolverCooldown, systemDown: Bool) -> Bool {
        systemDown && cooldown.pending.isEmpty && !(cooldown.enforced ?? []).contains(where: \.enabled)
    }

    /// What an uninstall removes from the store once everything is down: the resolver's files and binary,
    /// the list copies, the browser policies' copies and the cooldown. `state.json` (the tombstone) and
    /// `clock.json` stay.
    /// The binary's folder only when it is in the store: on Linux the binary is the distribution's.
    public static func storeItems(_ store: URL, resolver: ResolverPaths) -> [URL] {
        let bin = resolver.binary.deletingLastPathComponent()
        let ownBinary = bin.standardizedFileURL.path.hasPrefix(store.standardizedFileURL.path + "/")
        return [resolver.directory] + (ownBinary ? [bin] : []) + [store.appendingPathComponent("lists", isDirectory: true),
                                                                  PolicyPaths(store: store).directory, resolver.cooldownState]
    }

    /// Removes `items` (files or folders), clearing the immutable flag of every file in them first; a
    /// missing item is skipped. Throws with the first item that can't be removed.
    public static func remove(_ items: [URL], flags: (any FileFlags)?) throws {
        let fm = FileManager.default
        for item in items {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDirectory) else { continue }
            if let flags {
                let files = isDirectory.boolValue
                    ? (fm.subpaths(atPath: item.path) ?? []).map { item.appendingPathComponent($0) } : [item]
                for f in files { try flags.setImmutable(f, false) }
            }
            try fm.removeItem(at: item)
        }
    }
}

extension DaemonController {
    /// Why an uninstall can't start now, or `nil`: the active blocks under a closed lock, and the filters that
    /// are on under a closed lock (the uninstall would take them away past it). Protection is always locked
    /// and leaves through its cooldown instead, so it doesn't count.
    public func uninstallRefusal(at now: Date) -> String? {
        let active = Set(policy(at: now).active.map(\.block.id))
        let blocks = state.configuration.blocks.filter {
            active.contains($0.id) && engine.isLocked($0, state: state.lockState($0.id), at: now)
        }
        let filters = state.configuration.filters.filter {
            $0.enabled && !$0.alwaysLocked && engine.isLocked($0, state: state.lockState($0.id), at: now)
        }
        var reasons: [String] = []
        if !blocks.isEmpty {
            let names = blocks.map(\.name).joined(separator: ", ")
            reasons.append("\(names) \(blocks.count == 1 ? "is" : "are") active and locked; uninstall once \(blocks.count == 1 ? "it ends" : "they end") or after unlocking")
        }
        if !filters.isEmpty {
            let names = filters.map(\.name).joined(separator: ", ")
            reasons.append("the \(names) filter\(filters.count == 1 ? " is" : "s are") on and locked; uninstall after unlocking \(filters.count == 1 ? "it" : "them")")
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: "; ")
    }

    /// The uninstall for `StatusReport`; the daemon fills in when the cooldown ends.
    public func uninstallStatus(at now: Date) -> UninstallStatus {
        switch state.uninstall {
        case let .done(at): return .done(at: at)
        case .requested: return .waiting(until: nil)
        case nil: return uninstallRefusal(at: now).map(UninstallStatus.refused) ?? .available
        }
    }

    /// The built-in filters a start adds: none to a tombstone, so an uninstalled daemon sets nothing up.
    public var presetsToAdd: [Filter] { presetsToAdd(freshOn: true) }

    /// The built-in filters a start adds; `freshOn` false adds those of a store without filters switched off.
    public func presetsToAdd(freshOn: Bool) -> [Filter] {
        state.uninstall == nil ? Filter.missingPresets(in: state.configuration, freshOn: freshOn) : []
    }

    mutating func requestUninstall(at now: Date) -> DaemonReply {
        switch state.uninstall {
        case .done: return .done("already uninstalled")
        case .requested: return .done("already uninstalling; `cornctl uninstall --cancel` stops it")
        case nil: break
        }
        if let why = uninstallRefusal(at: now) { return .refused(why) }
        state.uninstall = .requested(at: now)
        return .done("uninstalling: filters that are on go away after their cooldown, then everything else")
    }

    /// Stops an uninstall that waits; after one that is done, sets the daemon up again from scratch.
    mutating func cancelUninstall() -> DaemonReply {
        switch state.uninstall {
        case nil: return .done("no uninstall to cancel")
        case .requested:
            state.uninstall = nil
            return .done("uninstalling cancelled; everything stays as it was")
        case .done:
            state = DaemonState()
            return .done("set up again")
        }
    }

    /// Ends an uninstall whose filters are gone: refused if a locked block became active meanwhile (the
    /// uninstall is then dropped and the reason returned), else the statistics are removed through
    /// `removeStats` and the state becomes the tombstone. A removal that throws keeps the uninstall waiting
    /// (the daemon tries again at its next pass), so it is never reported done with statistics left behind.
    /// Saved through `persist`, rolled back if that throws. Returns the reason it didn't finish, `nil` when
    /// it did.
    public mutating func finishUninstall(at now: Date, removeStats: () throws -> Void = {},
                                         persist: (DaemonState) throws -> Void) -> String? {
        guard case .requested = state.uninstall else { return "no uninstall is waiting" }
        tick(at: now)
        let before = state
        let refusal = uninstallRefusal(at: now)
        if refusal != nil {
            state.uninstall = nil
        } else {
            do { try removeStats() } catch {
                return "uninstalling waits: the statistics can't be removed (\(error)); trying again"
            }
            state = DaemonState(uninstall: .done(at: now))
        }
        do {
            try persist(state)
        } catch {
            state = before
            // The statistics may be gone from disk already; written again at the next save.
            if refusal == nil { statsUnsaved = true }
            return "the daemon could not save the change: \(error)"
        }
        if state.isTombstone { dropStats() }
        return refusal.map { "uninstalling stopped: \($0)" }
    }
}
