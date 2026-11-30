import CornCore
import SwiftUI

/// Stage 0 placeholder: shows the blocks from `~/Library/Application Support/corn-control/blocks.json`, read-only.
/// The real UI talks to `corn-controld` over XPC (stage 4).
@main
struct CornControlApp: App {
    @State private var model = PreviewModel()

    var body: some Scene {
        WindowGroup("CornControl") {
            BlockListView(model: model)
                .frame(minWidth: 520, minHeight: 360)
        }
        MenuBarExtra("CornControl", systemImage: "leaf") {
            Text("\(model.policy?.active.count ?? 0) blocks active")
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}

@MainActor @Observable
final class PreviewModel {
    var blocks: [Block] = []
    var policy: EffectivePolicy?
    var error: String?

    init() { load() }

    func load() {
        do {
            let url = URL.applicationSupportDirectory.appending(path: "corn-control/blocks.json")
            let configuration = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
            blocks = configuration.blocks
            policy = EffectivePolicy(configuration: configuration, at: .now)
        } catch {
            self.error = "\(error)"
        }
    }
}

struct BlockListView: View {
    let model: PreviewModel

    var body: some View {
        if let error = model.error {
            ContentUnavailableView("No configuration", systemImage: "tray", description: Text(error))
        } else {
            List(model.blocks) { block in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(block.name).font(.headline)
                        Spacer()
                        Text(state(of: block)).foregroundStyle(.secondary)
                    }
                    Text(Describe.block(block, maxSites: 3)
                        .split(separator: "\n").dropFirst().joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func state(of block: Block) -> String {
        guard block.enabled else { return "disabled" }
        guard let a = model.policy?.active.first(where: { $0.block.id == block.id }) else { return "inactive" }
        switch a.state {
        case .blocking: return "blocking"
        case let .metering(_, remaining): return "\(Int(remaining / 60)) min left"
        }
    }
}
