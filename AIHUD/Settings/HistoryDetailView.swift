import AppKit
import ImageIO
import SwiftUI

struct HistoryDetailView: View {
    let entry: HistoryEntry
    let store: HistoryStore
    @Environment(\.dismiss) private var dismiss
    @State private var loadedImages: [String: NSImage] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title.isEmpty ? String(localized: "Conversation") : entry.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(HUDMetrics.inset)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: HUDMetrics.controlSpacing) {
                    ForEach(Array(entry.turns.enumerated()), id: \.offset) { _, turn in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(turn.role == "user" ? String(localized: "You") : String(localized: "Axiom"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if !turn.text.isEmpty {
                                Text(turn.text)
                                    .font(.body)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(turn.screenshotNames, id: \.self) { name in
                                if let image = loadedImages[name] {
                                    Image(nsImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxWidth: 480)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }
                        .padding(.horizontal, HUDMetrics.inset)
                    }
                }
                .padding(.vertical, HUDMetrics.inset)
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .task(id: entry.id) {
            let names = entry.turns.flatMap(\.screenshotNames)
            guard !names.isEmpty else {
                loadedImages = [:]
                return
            }
            var urls: [(name: String, url: URL)] = []
            for name in names {
                if let url = store.screenshotFileURL(named: name, for: entry.id) {
                    urls.append((name: name, url: url))
                }
            }
            let decoded: [(String, CGImage)] = await Task.detached(priority: .userInitiated) {
                var loaded: [(String, CGImage)] = []
                for item in urls {
                    guard !Task.isCancelled else { break }
                    if let data = try? Data(contentsOf: item.url),
                       let source = CGImageSourceCreateWithData(data as CFData, nil),
                       let cg = CGImageSourceCreateImageAtIndex(source, 0, nil)
                    {
                        loaded.append((item.name, cg))
                    }
                }
                return loaded
            }.value
            guard !Task.isCancelled else { return }
            var map: [String: NSImage] = [:]
            for (name, cg) in decoded {
                map[name] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            loadedImages = map
        }
    }
}
