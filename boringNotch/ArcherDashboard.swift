import AppKit
import SwiftUI

@MainActor
final class ArcherDashboard: NSObject, NSWindowDelegate {
    static let shared = ArcherDashboard()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: ArcherView()))
            panel.title = "Archer Notch"
            panel.styleMask = [.titled, .closable, .miniaturizable]
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

private enum FolderError: LocalizedError {
    case wrongDirectory
    var errorDescription: String? { "Choose the sessions folder inside ~/.codex." }
}

private enum Folder: String {
    case inbox, sessions
    var key: String { "archer.folder." + rawValue }

    @MainActor func choose() throws -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = self == .sessions
        panel.message = self == .inbox ? "Choose the Inbox folder in your Obsidian vault." :
            "Press ⇧⌘G and enter ~/.codex/sessions to select the Codex sessions folder."
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        if self == .sessions && url.lastPathComponent != "sessions" {
            throw FolderError.wrongDirectory
        }
        let options: URL.BookmarkCreationOptions = self == .sessions ?
            [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : [.withSecurityScope]
        let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: key)
        return true
    }

    func access<T>(_ work: (URL) throws -> T) throws -> T {
        guard let data = UserDefaults.standard.data(forKey: key) else { throw CocoaError(.fileNoSuchFile) }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { url.stopAccessingSecurityScopedResource() }
        return try work(url)
    }
}

@MainActor
private final class Clips: ObservableObject {
    static let shared = Clips()
    @Published var history = [String]()
    @Published var enabled = false {
        didSet {
            watch?.cancel()
            if !enabled { history.removeAll(); return }
            var last = NSPasteboard.general.changeCount
            watch = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                    let board = NSPasteboard.general
                    guard last != board.changeCount else { continue }
                    last = board.changeCount
                    guard let types = board.types,
                          ArcherCore.ignoredTypes.isDisjoint(with: types.map(\.rawValue)),
                          let value = board.string(forType: .string), last == board.changeCount else { continue }
                    ArcherCore.record(value, in: &history)
                }
            }
        }
    }
    private var watch: Task<Void, Never>?
}

private struct ArcherView: View {
    enum Page: String, CaseIterable {
        case capture = "Capture", codex = "Codex", servers = "Servers", clipboard = "Clipboard"
        var icon: String {
            switch self {
            case .capture: "square.and.pencil"
            case .codex: "terminal"
            case .servers: "server.rack"
            case .clipboard: "clipboard"
            }
        }
    }

    @State private var page = Page.capture
    @State private var message = ""
    @State private var sessions = [ArcherCore.Session]()
    @State private var results = [UInt16: Bool]()
    @State private var revision = 0
    @AppStorage("archer.ports") private var ports = "3000, 5173, 8081, 54321"
    @ObservedObject private var clips = Clips.shared
    @ObservedObject private var draft = Draft.shared

    @MainActor private final class Draft: ObservableObject {
        static let shared = Draft()
        @Published var text = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Tools", selection: $page) {
                ForEach(Page.allCases, id: \.self) { item in
                    Label(item.rawValue, systemImage: item.icon).tag(item)
                }
            }.pickerStyle(.segmented).labelsHidden()
            switch page {
            case .capture: capture
            case .codex: codex
            case .servers: servers
            case .clipboard: clipboard
            }
            Spacer(minLength: 0)
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
        }
        .padding(20).frame(width: 520, height: 444, alignment: .topLeading)
        .onChange(of: page) { message = "" }
        .task(id: "\(page.rawValue)-\(ports)-\(revision)") {
            let current = page
            while !Task.isCancelled {
                if current == .servers, let list = ArcherCore.ports(ports) {
                    let snapshot = await Task.detached(priority: .utility) {
                        Dictionary(uniqueKeysWithValues: list.map { ($0, ArcherCore.listening($0)) })
                    }.value
                    guard !Task.isCancelled else { return }
                    results = snapshot
                } else if current == .codex, UserDefaults.standard.data(forKey: Folder.sessions.key) != nil {
                    let snapshot = await Task.detached(priority: .utility) {
                        try? Folder.sessions.access(ArcherCore.sessions)
                    }.value
                    guard !Task.isCancelled else { return }
                    sessions = snapshot ?? []
                    message = snapshot == nil ? "Couldn’t read sessions. Choose the folder again." : ""
                } else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func folderButton(_ folder: Folder) -> some View {
        HStack {
            let connected = UserDefaults.standard.data(forKey: folder.key) != nil
            Button(connected ? "Change folder…" : "Choose folder…") {
                do {
                    if try folder.choose() { message = ""; sessions = []; revision += 1 }
                } catch { message = error.localizedDescription }
            }
            if connected {
                Text((try? folder.access { $0.lastPathComponent }) ?? "Reconnect folder").foregroundStyle(.secondary)
                Button("Disconnect") {
                    UserDefaults.standard.removeObject(forKey: folder.key)
                    sessions = []; message = ""; revision += 1
                }.buttonStyle(.link)
            }
        }
    }

    private var capture: some View {
        Group {
            Text("Obsidian quick capture").font(.title2.bold())
            Text("Choose your vault’s Inbox. Each save creates a new Markdown note.").foregroundStyle(.secondary)
            folderButton(.inbox)
            TextEditor(text: $draft.text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 135)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.tertiary))
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Write a Markdown note…").foregroundStyle(.secondary)
                            .padding(.leading, 13).padding(.top, 8).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Markdown note")
            Button("Save note") {
                do {
                    let file = try Folder.inbox.access { try ArcherCore.capture(draft.text, folder: $0) }
                    draft.text = ""
                    message = "Saved \(file.lastPathComponent)"
                } catch { message = "Save failed. Check the folder and try again. \(error.localizedDescription)" }
            }.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || UserDefaults.standard.data(forKey: Folder.inbox.key) == nil)
        }
    }

    private var codex: some View {
        Group {
            Text("Recent Codex events").font(.title2.bold())
            Text("Select ~/.codex/sessions with ⇧⌘G. Shows the last observed event for up to five sessions created today or the previous two UTC days.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            folderButton(.sessions)
            if UserDefaults.standard.data(forKey: Folder.sessions.key) == nil {
                Label("Connect a sessions folder to see activity.", systemImage: "folder")
                    .foregroundStyle(.secondary)
            } else if sessions.isEmpty && message.isEmpty {
                Text("No sessions found in the last three UTC date folders.").foregroundStyle(.secondary)
            }
            ForEach(sessions) { session in
                HStack {
                    Text(session.id).monospaced()
                    Text(session.state).fontWeight(.medium)
                    Spacer()
                    Text(session.date, style: .relative).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var servers: some View {
        Group {
            Text("Local TCP listeners").font(.title2.bold())
            Text("Checks 127.0.0.1 every five seconds while this tab is open.").foregroundStyle(.secondary)
            TextField("Comma-separated ports", text: $ports)
            if let list = ArcherCore.ports(ports) {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(list, id: \.self) { port in
                            HStack {
                                Circle().fill(results[port] == true ? Color.green : Color.secondary).frame(width: 8, height: 8)
                                Text("127.0.0.1:\(String(port))").monospaced()
                                Spacer()
                                Text(results[port].map { $0 ? "Listening" : "Unavailable" } ?? "Checking…")
                            }
                        }
                    }
                }
            } else { Text("Enter 1–8 ports from 1 to 65535, separated by commas.") }
        }
    }

    private var clipboard: some View {
        Group {
            HStack {
                Toggle("Remember copied text", isOn: $clips.enabled).toggleStyle(.switch)
                Spacer()
                Button("Clear") { clips.history.removeAll() }.disabled(clips.history.isEmpty)
            }
            Text("Keeps 20 items in memory until switched off or quit. Marked sensitive items are skipped. Unmarked secrets may be captured.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(clips.history, id: \.self) { item in
                HStack {
                    Text(item).lineLimit(1)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item, forType: .string)
                    }
                }
            }.listStyle(.inset)
                .overlay {
                    if clips.history.isEmpty {
                        Text(clips.enabled ? "Copy text to add it here." : "Clipboard history is off.")
                            .foregroundStyle(.secondary)
                    }
                }
        }
    }
}
