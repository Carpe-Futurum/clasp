import AppKit
import ClaspCore
import SwiftUI

/// Clasp → Settings… (⌘,): the vaults Clasp knows, and the models: Ollama on this Mac, and the API keys in the open vault's folder.
/// A standard Mac settings window: toolbar tabs, the window titled after the tab, its height following the pane.
@MainActor
final class SettingsWindow: NSWindowController {
    let model: SettingsModel
    let tabs = NSTabViewController()

    init(app: AppDelegate) {
        model = SettingsModel(app: app)
        tabs.tabStyle = .toolbar
        tabs.canPropagateSelectedChildViewControllerTitle = true
        tabs.addTabViewItem(Self.pane("Vaults", "lock.rectangle.stack", VaultsTab(model: model)))
        tabs.addTabViewItem(Self.pane("Models & Keys", "key", KeysTab(model: model)))
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.center()
        w.setFrameAutosaveName("ClaspSettings")
        super.init(window: w)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func pane<V: View>(_ title: String, _ symbol: String, _ view: V) -> NSTabViewItem {
        let host = NSHostingController(rootView: view.frame(width: 560))
        host.sizingOptions = .preferredContentSize
        host.title = title
        let item = NSTabViewItem(viewController: host)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    weak var app: AppDelegate?
    @Published var vaults: [VaultEntry] = []
    @Published var currentID = VaultLibrary.defaultID
    @Published var selection: String?
    @Published var keyStatus: [String: Bool] = [:]
    /// The last four characters of each saved key, so you can tell which one it is.
    @Published var keyHint: [String: String] = [:]
    enum Local: Equatable { case checking, notRunning, running(OllamaStatus) }
    @Published var ollama = Local.checking
    @Published var baseURL = ""
    @Published var message: String?
    /// Plain-text copies beside the open vault (see PlainCopies).
    @Published var plainCopies: [PlainCopies.Copy] = []
    @Published var copyError: String?
    private var observer: NSObjectProtocol?

    init(app: AppDelegate) {
        self.app = app
        refresh()
        observer = NotificationCenter.default.addObserver(forName: PlainCopies.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var library: VaultLibrary? { app?.library }
    var current: VaultEntry? { library?.current }
    var envFile: URL? { current.map { DataDir(root: $0.url).env } }

    func refresh() {
        guard let lib = library else { return }
        vaults = lib.vaults
        currentID = lib.currentID
        if selection == nil || !vaults.contains(where: { $0.id == selection }) { selection = currentID }
        let env = envFile.map { Env(file: $0, process: [:]) }
        keyStatus = Dictionary(uniqueKeysWithValues: Env.editable.map { ($0, !(env?[$0].isEmpty ?? true)) })
        keyHint = Dictionary(uniqueKeysWithValues: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"].compactMap { k in
            env.map { $0[k] }.flatMap { $0.count >= 12 ? (k, "…" + $0.suffix(4)) : nil } })
        baseURL = env?["OPENAI_BASE_URL"] ?? ""
        allowedProviders = Dictionary(uniqueKeysWithValues: ProviderConsent.shared.allowedNames.map { ($0.id, $0.name) })
        plainCopies = current.map { PlainCopies.shared.copies(in: DataDir(root: $0.url)) } ?? []
    }

    func trash(_ copy: PlainCopies.Copy) {
        do { try PlainCopies.shared.trash(copy); copyError = nil } catch { copyError = "Could not move \(copy.url.lastPathComponent) to the Trash: \(error.localizedDescription)" }
        refresh()
    }

    func checkOllama() async {
        ollama = .checking
        ollama = await OllamaStatus.check().map(Local.running) ?? .notRunning
    }

    /// What is in a vault's folder, in a few words.
    func status(_ v: VaultEntry) -> String {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: v.path, isDirectory: &isDir), isDir.boolValue else { return "Folder not found" }
        if let f = Importer.vaultFile(in: v.url) { return f.lastPathComponent }
        return "No vault yet: Clasp offers to create one"
    }

    func open(_ id: String) { app?.openVault(id); refresh() }

    func allowAccess(_ id: String) {
        app?.requestAccess(id) { [weak self] _ in self?.refresh() }
    }

    /// Cloud providers you allowed to receive your sessions (see ProviderConsent).
    @Published var allowedProviders: [String: String] = [:]
    var allowedList: [(id: String, name: String)] { ProviderConsent.shared.allowedNames }

    func withdraw(_ id: String) {
        ProviderConsent.shared.withdraw(id)
        refresh()
    }

    func add() { app?.addVault(nil) }

    func rename(_ id: String, _ name: String) {
        library?.rename(id, to: name)
        app?.vaultsChanged()
        refresh()
    }

    func changeFolder(_ id: String) {
        app?.chooseFolder(message: "Choose the folder this vault lives in. Files in the old folder stay where they are.") { [weak self] url in
            self?.library?.move(id, to: url)
            self?.app?.vaultsChanged()
            self?.refresh()
        }
    }

    func reveal(_ id: String) {
        guard let v = vaults.first(where: { $0.id == id }) else { return }
        if let f = Importer.vaultFile(in: v.url) {
            NSWorkspace.shared.activateFileViewerSelecting([f])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([v.url])
        }
    }

    func remove(_ id: String) {
        library?.remove(id)
        app?.vaultsChanged()
        selection = currentID
        refresh()
    }

    /// Saves only what was typed; an empty secure field keeps the key that is there.
    func saveKeys(anthropic: String, openai: String, base: String) -> Bool {
        guard let file = envFile else { return false }
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !b.isEmpty {
            do { _ = try BaseURL(b) } catch let e as BaseURL.Bad { message = e.message; return false } catch { return false }
        }
        if anthropic.isEmpty && openai.isEmpty && b == baseURL { message = "Nothing to save."; return false }
        var changes: [String: String?] = ["OPENAI_BASE_URL": b]
        if !anthropic.isEmpty { changes["ANTHROPIC_API_KEY"] = anthropic }
        if !openai.isEmpty { changes["OPENAI_API_KEY"] = openai }
        // The saved key was meant for the old address. Sent to a new one it could end up with
        // someone else, so it goes unless a new key comes with the new address.
        let dropKey = openai.isEmpty && b != baseURL && keyStatus["OPENAI_API_KEY"] == true
        if dropKey { changes.updateValue(nil, forKey: "OPENAI_API_KEY") }
        do {
            try Env.update(file: file, changes)
            message = dropKey ? "Saved. The OpenAI-compatible key was removed because the address changed; enter the key for the new address." : "Saved."
        } catch {
            message = "Could not save: \(error.localizedDescription)"
            return false
        }
        refresh()
        return true
    }

    func removeKey(_ name: String) {
        guard let file = envFile else { return }
        do { try Env.update(file: file, [name: nil]); message = "Removed." } catch { message = "Could not save: \(error.localizedDescription)" }
        refresh()
    }
}

struct VaultsTab: View {
    @ObservedObject var model: SettingsModel
    @State private var renaming: String?
    @State private var newName = ""

    var body: some View {
        Form {
            Section {
                ForEach(model.vaults) { v in
                    VaultRow(model: model, vault: v) { newName = v.name; renaming = v.id }
                }
            } footer: {
                HStack(alignment: .top, spacing: 16) {
                    Text("Each vault is a folder with its encrypted vault file and its API key file. Opening a vault locks the one that is open. Removing one from the list never deletes its files.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Add Vault…") { model.add() }
                }
            }
            if !model.plainCopies.isEmpty {
                Section {
                    ForEach(model.plainCopies) { c in
                        LabeledContent {
                            Button("Move to Trash") { model.trash(c) }.disabled(!c.inVault)
                        } label: {
                            Text(c.title)
                            Text("\(c.url.lastPathComponent) · \(c.inVault ? "already inside the encrypted vault" : "unlock this vault first to bring it in")")
                        }
                    }
                } header: {
                    Text("Unencrypted copies in “\(model.current?.name ?? "")”")
                } footer: {
                    Text(model.copyError ?? "Older versions of Clasp read these files into the vault once, when you unlocked it. The copies on disk are plain text that anyone using your Mac account can open. Clasp no longer needs them, and moving them to the Trash changes nothing in your vault.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .alert("Rename Vault", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let id = renaming { model.rename(id, newName) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

/// One vault: name and folder, whether it is the open one, and its actions in a "…" menu, as in System Settings.
struct VaultRow: View {
    @ObservedObject var model: SettingsModel
    let vault: VaultEntry
    let rename: () -> Void

    enum State { case current, ready, empty, missing, needsPermission }

    var state: State {
        if vault.id == model.currentID { return .current }
        if model.library?.access(vault.id) == .needsPermission { return .needsPermission }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.path, isDirectory: &isDir), isDir.boolValue else { return .missing }
        return Importer.vaultFile(in: vault.url) == nil ? .empty : .ready
    }

    var body: some View {
        let state = self.state
        HStack(spacing: 10) {
            Image(systemName: state == .current ? "lock.open.fill" : state == .missing ? "questionmark.folder" : "lock.fill")
                .font(.title2)
                .foregroundStyle(state == .current ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(vault.name)
                if state == .needsPermission {
                    Text("Clasp needs your permission to open this folder")
                        .font(.caption).foregroundStyle(.orange)
                        .help(vault.path)
                } else {
                    Text((vault.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(vault.path)
                }
            }
            Spacer(minLength: 12)
            switch state {
            case .current:
                Text("Open").foregroundStyle(.secondary)
            case .missing:
                Label("Folder not found", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon).symbolRenderingMode(.multicolor)
                    .font(.callout).foregroundStyle(.secondary)
            case .needsPermission:
                Button("Allow Access…") { model.allowAccess(vault.id) }
            case .empty, .ready:
                if state == .empty { Text("New").font(.callout).foregroundStyle(.secondary).help("No vault file yet: Clasp offers to create one.") }
                Button("Open") { model.open(vault.id) }
            }
            Menu {
                Button("Rename…", action: rename)
                Button("Change Folder…") { model.changeFolder(vault.id) }
                Button("Show in Finder") { model.reveal(vault.id) }.disabled(state == .missing || state == .needsPermission)
                if vault.id != VaultLibrary.defaultID {
                    Divider()
                    Button("Remove from List") { model.remove(vault.id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
        .padding(.vertical, 2)
        .contextMenu {
            if state != .current { Button("Open") { model.open(vault.id) }.disabled(state == .missing || state == .needsPermission) }
            Button("Rename…", action: rename)
            Button("Change Folder…") { model.changeFolder(vault.id) }
            Button("Show in Finder") { model.reveal(vault.id) }.disabled(state == .missing || state == .needsPermission)
            if vault.id != VaultLibrary.defaultID { Divider(); Button("Remove from List") { model.remove(vault.id) } }
        }
    }
}

/// One group per kind of model: local first (nothing leaves the Mac), then each provider with
/// its own key, and for the OpenAI-compatible one its address, so it is clear which goes where.
struct KeysTab: View {
    @ObservedObject var model: SettingsModel
    @State private var anthropic = ""
    @State private var openai = ""
    @State private var base = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") { localStatus }
                LabeledContent("Search by meaning") { searchStatus }
            } header: {
                Text("On this Mac (Ollama)")
            } footer: {
                note(Text("No key needed, and nothing leaves this Mac. Ollama's cloud models are not listed, since they run on ollama.com. ") +
                     Text("[Get Ollama](https://ollama.com/download)"))
            }
            Section {
                keyRow("API key", "ANTHROPIC_API_KEY", $anthropic)
            } header: {
                Text("Anthropic (Claude)")
            } footer: {
                note(Text("Sent only to Anthropic. What you say goes to Anthropic, with the names you listed in Clasp replaced."))
            }
            Section {
                TextField("Address", text: $base, prompt: Text("https://api.openai.com/v1"))
                keyRow("API key", "OPENAI_API_KEY", $openai)
            } header: {
                Text("Other provider (OpenAI-compatible)")
            } footer: {
                note(Text("OpenAI, OpenRouter, Mistral, Groq, LM Studio and others. The key is sent only to this address; changing the address removes it."))
            }
            Section {
                if model.allowedList.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(model.allowedList, id: \.id) { p in
                    LabeledContent(p.name) { Button("Withdraw") { model.withdraw(p.id) } }
                }
            } header: {
                Text("Allowed to receive your sessions")
            } footer: {
                note(Text("Clasp asks before the first message to each cloud provider. After you withdraw, it asks again before the next one. Models on this Mac never ask."))
            }
            Section {
                if let f = model.envFile {
                    LabeledContent {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f]) }
                            .disabled(!FileManager.default.fileExists(atPath: f.path))
                    } label: {
                        Text("API key file of vault “\(model.current?.name ?? "")”")
                        Text((f.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle).help(f.path)
                    }
                }
            } header: {
                Text("Where the API keys are kept")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    note(Text(model.message ?? "Keys saved here are plain text in this file, readable only by your Mac account but not encrypted. A key entered inside Clasp (Notes → Models and API keys) is kept in the encrypted vault and is used first."))
                    Button("Save") {
                        if model.saveKeys(anthropic: anthropic, openai: openai, base: base) {
                            anthropic = ""
                            openai = ""
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { base = model.baseURL; model.message = nil }
        .onChange(of: model.baseURL) { _, v in base = v }
        .task { await model.checkOllama() }
    }

    @ViewBuilder
    var localStatus: some View {
        switch model.ollama {
        case .checking:
            ProgressView().controlSize(.small)
        case .notRunning:
            HStack(spacing: 8) {
                Label("Not running", systemImage: "circle.dashed").foregroundStyle(.secondary)
                Button("Check again") { Task { await model.checkOllama() } }
            }
        case .running(let s):
            Label(s.chatModels == 0 ? "Running, no models yet" : "Running, \(s.chatModels) model\(s.chatModels == 1 ? "" : "s")",
                  systemImage: s.chatModels == 0 ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(s.chatModels == 0 ? Color.secondary : Color.green)
        }
    }

    @ViewBuilder
    var searchStatus: some View {
        switch model.ollama {
        case .running(let s) where s.hasEmbedModel:
            Text("\(OllamaStatus.embedModel) installed").foregroundStyle(.secondary)
        case .running:
            Text("Install \(OllamaStatus.embedModel) in Ollama").foregroundStyle(.secondary)
                .help("Without it, search works on exact words.")
        default:
            Text("Needs Ollama; without it, exact words").foregroundStyle(.secondary)
        }
    }

    func note(_ t: Text) -> some View {
        t.font(.footnote).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    func keyRow(_ label: String, _ name: String, _ text: Binding<String>) -> some View {
        let saved = model.keyStatus[name] == true
        HStack {
            SecureField(label, text: text, prompt: Text(saved ? "Saved \(model.keyHint[name] ?? ""); type to replace" : "Not set"))
            if saved {
                Button("Remove") { model.removeKey(name) }
            }
        }
    }
}
