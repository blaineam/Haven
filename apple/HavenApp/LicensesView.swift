import SwiftUI

/// Settings, About: the open-source notices for everything Haven is built with. The text is
/// THIRD_PARTY_NOTICES.md, generated from the project's lockfiles by Scripts/gen-third-party-notices.mjs
/// and bundled into the app, so it is the same file that sits at the repository root.
struct LicensesView: View {
    @State private var chunks: [String] = []

    var body: some View {
        ZStack {
            HavenBackground()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text("Haven is built with open-source software. Each project's copyright notice and license text is below. Haven's own source code is available from its public repository.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.bottom, 12)
                    ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                        Text(verbatim: chunk)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Open source licenses")
        .havenInlineNavTitle()
        .task { if chunks.isEmpty { chunks = Self.load() } }
    }

    /// The bundled file, cut into ~40-line pieces so the lazy stack only lays out what is on screen.
    static func load() -> [String] {
        guard let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return LicenseNotices.chunk(text, lines: 40)
    }
}
