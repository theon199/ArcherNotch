import AppKit
import SwiftUI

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

struct ArcherView: View {
    static let accent = Color(red: 0.42, green: 0.90, blue: 0.81)
    @EnvironmentObject private var vm: BoringViewModel
    @State private var outsideClick: Any?
    @State private var picking = false
    @State private var editingPorts = false
    @State private var portDraft = ""
    @FocusState private var editor: Field?
    private enum Field { case note, ports }
    @Namespace private var selection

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

    @AppStorage("archer.tool") private var page = Page.capture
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
        HStack(spacing: 14) {
            VStack(spacing: 2) {
                ForEach(Page.allCases, id: \.self) { item in
                    Button {
                        guard page != item else { return }
                        editor = nil
                        editingPorts = false
                        withAnimation(.snappy(duration: 0.22)) { page = item }
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: item.icon).frame(width: 17)
                            Text(item.rawValue)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .padding(.horizontal, 10).frame(height: 28)
                        .foregroundStyle(item == page ? Self.accent : .white.opacity(0.68))
                        .background {
                            if page == item {
                                RoundedRectangle(cornerRadius: 9).fill(Self.accent.opacity(0.14))
                                    .matchedGeometryEffect(id: "tool", in: selection)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(item.rawValue)
                    .accessibilityAddTraits(item == page ? .isSelected : [])
                }
            }.frame(width: 118)
            Rectangle().fill(.white.opacity(0.14)).frame(width: 1, height: 106)
            VStack(alignment: .leading, spacing: 7) {
                switch page {
                case .capture: capture
                case .codex: codex
                case .servers: servers
                case .clipboard: clipboard
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .id(page).transition(.opacity)
        }
        .frame(width: 568, height: 120)
        .padding(.top, max(0, (158 - max(24, vm.effectiveClosedNotchHeight) - 120) / 2))
        .font(.system(size: 12, design: .rounded))
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .tint(Self.accent)
        .environment(\.colorScheme, .dark)
        .onAppear {
            vm.panel?.makeKey()
            outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
                guard !picking, vm.coordinator.currentView == .archer, !vm.isMouseHovering() else { return }
                vm.close()
            }
        }
        .onDisappear {
            if let outsideClick { NSEvent.removeMonitor(outsideClick) }
            outsideClick = nil
            if vm.panel?.isKeyWindow == true { vm.panel?.resignKey() }
        }
        .onExitCommand { vm.close() }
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

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold, design: .rounded)).lineLimit(1)
    }

    private func action(_ text: String, icon: String, ready: Bool) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 10).frame(height: 24)
            .background(ready ? Self.accent : Color.white.opacity(0.13), in: Capsule())
            .foregroundStyle(ready ? Color.black : Color.white.opacity(0.8))
    }

    private func folderButton(_ folder: Folder) -> some View {
        let linked = UserDefaults.standard.data(forKey: folder.key) != nil
        return HStack(spacing: 7) {
            Button {
                picking = true
                defer { picking = false; vm.panel?.makeKey() }
                NSApp.activate(ignoringOtherApps: true)
                do {
                    if try folder.choose() { message = ""; sessions = []; revision += 1 }
                } catch { message = error.localizedDescription }
            } label: {
                Label(linked ? ((try? folder.access { $0.lastPathComponent }) ?? "Reconnect") :
                      (folder == .sessions ? "Connect sessions" : "Choose Inbox"), systemImage: "folder")
                    .font(.system(size: 11, weight: .medium)).lineLimit(1)
                    .foregroundStyle(Self.accent)
            }.help(linked ? "Change folder" : "Choose folder")
            if linked {
                Button {
                    UserDefaults.standard.removeObject(forKey: folder.key)
                    sessions = []; message = ""; revision += 1
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .help("Disconnect folder").accessibilityLabel("Disconnect folder")
            }
        }
    }

    private var capture: some View {
        let ready = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            UserDefaults.standard.data(forKey: Folder.inbox.key) != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                title("Quick capture")
                Spacer()
                folderButton(.inbox)
            }.frame(height: 20)
            TextEditor(text: $draft.text)
                .font(.system(size: 13)).scrollContentBackground(.hidden)
                .padding(6).frame(height: 62)
                .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(editor == .note ? Self.accent.opacity(0.55) : .white.opacity(0.1)))
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Write a Markdown note…").foregroundStyle(.white.opacity(0.48))
                            .padding(.leading, 11).padding(.top, 7).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Markdown note")
                .focused($editor, equals: .note)
                .onChange(of: draft.text) { if !draft.text.isEmpty { message = "" } }
            HStack {
                Text(message.isEmpty ? (UserDefaults.standard.data(forKey: Folder.inbox.key) == nil ?
                    "Choose your Obsidian Inbox to save notes." : "⌘ Return to save") : message)
                    .lineLimit(1).foregroundStyle(.white.opacity(0.65)).font(.system(size: 11))
                Spacer(minLength: 4)
                Button {
                    do {
                        _ = try Folder.inbox.access { try ArcherCore.capture(draft.text, folder: $0) }
                        draft.text = ""
                        message = "Saved to your Inbox"
                    } catch { message = "Couldn’t save. Reconnect your Inbox." }
                } label: { action("Save", icon: "arrow.up", ready: ready) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready)
            }
        }
    }

    private var codex: some View {
        Group {
            HStack {
                title("Codex activity")
                Spacer()
                folderButton(.sessions)
            }.frame(height: 22)
            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary)
            } else if UserDefaults.standard.data(forKey: Folder.sessions.key) == nil {
                HStack(spacing: 13) {
                    Image(systemName: "terminal").font(.system(size: 26)).foregroundStyle(Self.accent)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("See recent task events").fontWeight(.semibold)
                        Text("Choose Connect sessions, then press ⇧⌘G and enter").foregroundStyle(.secondary)
                        Text("~/.codex/sessions").monospaced().foregroundStyle(Self.accent).textSelection(.enabled)
                    }
                }.frame(maxHeight: .infinity)
            } else if sessions.isEmpty {
                Text("No sessions in the last three UTC date folders.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(sessions) { session in
                            HStack {
                                Image(systemName: session.state == "Completed" ? "checkmark.circle.fill" : "clock")
                                    .foregroundStyle(Self.accent)
                                Text(session.state).fontWeight(.medium)
                                Text(session.id).monospaced().foregroundStyle(.secondary)
                                Spacer()
                                Text(session.date, style: .relative).foregroundStyle(.secondary)
                            }.frame(height: 18)
                        }
                    }
                }
            }
        }
    }

    private var servers: some View {
        Group {
            HStack {
                title("Local servers")
                Spacer()
                if editingPorts {
                    Button("Cancel") { editingPorts = false }
                    Button("Done") { commitPorts() }.foregroundStyle(Self.accent)
                        .disabled(ArcherCore.ports(portDraft) == nil)
                } else {
                    Button { portDraft = ports; editingPorts = true } label: {
                        Label("Edit ports", systemImage: "slider.horizontal.3").foregroundStyle(Self.accent)
                    }
                }
            }.frame(height: 22)
            if editingPorts {
                TextField("3000, 5173, 8081", text: $portDraft)
                    .textFieldStyle(.plain).font(.system(.body, design: .monospaced))
                    .padding(9).background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                    .focused($editor, equals: .ports).onAppear { editor = .ports }
                    .onSubmit { commitPorts() }
                Text("Use 1–8 comma-separated ports from 1 to 65535.").foregroundStyle(.secondary)
            } else if let list = ArcherCore.ports(ports) {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(list, id: \.self) { port in
                            HStack(spacing: 7) {
                                Circle().fill(results[port] == true ? Self.accent : .gray).frame(width: 7, height: 7)
                                Text(":\(String(port))").monospaced().fontWeight(.medium)
                                Spacer()
                                Text(results[port].map { $0 ? "Listening" : "Offline" } ?? "Checking")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10).frame(height: 38)
                            .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 9))
                            .help("127.0.0.1 • TCP check every five seconds")
                        }
                    }
                }
            } else { Text("Edit ports to add valid local listeners.") }
        }
    }

    private func commitPorts() {
        guard ArcherCore.ports(portDraft) != nil else { return }
        ports = portDraft
        editingPorts = false
    }

    private var clipboard: some View {
        Group {
            HStack {
                title("Clipboard")
                if !clips.history.isEmpty {
                    Button("Clear") { clips.history.removeAll() }.foregroundStyle(Self.accent)
                }
                Spacer()
                Toggle("Remember text", isOn: $clips.enabled).toggleStyle(.switch).controlSize(.small)
            }.frame(height: 23)
            if clips.history.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(clips.enabled ? "Copy text to add it here." : "Clipboard history is off.").fontWeight(.medium)
                    Text("Keeps 20 items in memory until disabled or quit. Unmarked passwords may be captured.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(clips.history, id: \.self) { item in
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(item, forType: .string)
                            } label: {
                                HStack {
                                    Text(item).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "doc.on.doc").foregroundStyle(Self.accent)
                                }.padding(.horizontal, 9).frame(height: 25)
                                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                            }.help("Copy text")
                        }
                    }
                }
            }
        }
    }
}
