import AppKit
import CorralCore

/// What a sandbox may use: few questions for a new one, the rest in Edit.
final class SandboxForm: BotForm {
    let name = BoxField()
    private(set) var agents: [(kind: AgentKind, box: NSButton)] = []
    let keep = Dropdown(), internet = Dropdown()
    let folder = Dropdown(), access = Dropdown()
    let add = NSButton(title: "Add…", target: nil, action: nil), remove = NSButton(title: "Remove", target: nil, action: nil)
    let memory = ChoiceField(), processors = ChoiceField(), processes = BoxField()
    private let folderNote = NSTextField(wrappingLabelWithString: "")
    private(set) var folders: [SandboxSettings.Folder]
    private let draft: RemoteHost
    private let home: String, own: [String]
    /// The folders of the other sandboxes.
    private let others: [SandboxFolders.Given]
    /// Where a problem with a chosen folder is told.
    var tell: (String) -> Void = { _ in }

    static let keepTitles: [(SandboxSettings.Keep, String)] = [(.lasting, "Until I remove it"), (.session, "For one session")]
    static let accessTitles: [(SandboxSettings.Folder.Access, String)] = [(.read, "Read only"), (.write, "Read and change"), (.copy, "Copy it in once")]
    static let internetTitles: [(SandboxSettings.Internet, String)] = [(.everything, "Everything"), (.none, "None")]
    static let noLimit = "No limit", noFolders = "None"

    /// `machine`: what Docker has for all sandboxes together.
    init(_ host: RemoteHost, new: Bool, machine: Docker.Machine?, home: String = NSHomeDirectory(), own: [String], others: [SandboxFolders.Given] = []) {
        draft = host
        (self.home, self.own, self.others) = (home, own, others)
        let box = host.box ?? SandboxSettings()
        folders = box.folders
        super.init()
        name.stringValue = host.name
        name.placeholderString = "Web research"
        row("Name", name)
        agents = AgentKind.allCases.filter { $0 != .shell }.map { kind in
            let b = NSButton(checkboxWithTitle: kind.displayName, target: nil, action: nil)
            b.state = box.agents.contains(kind) ? .on : .off
            return (kind, b)
        }
        let boxes = NSStackView(views: agents.map(\.box))
        boxes.spacing = 12
        row("Agents", boxes)
        keep.addItems(withTitles: Self.keepTitles.map(\.1))
        keep.selectItem(at: Self.keepTitles.firstIndex { $0.0 == box.keep } ?? 0)
        row("Keep it", keep)
        note("With “For one session”, Corral removes it with its files 7 days after its last session closed.")

        let list = NSStackView(views: [folder, add, remove])
        list.spacing = 6
        folder.setContentHuggingPriority(.defaultLow, for: .horizontal)
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folder.setAccessibilityLabel("Folder of this Mac")
        for (c, action) in [(folder, #selector(folderChosen)), (access, #selector(accessChosen)), (add, #selector(addFolder)), (remove, #selector(removeFolder))] as [(NSControl, Selector)] {
            c.target = self
            c.action = action
        }
        row("Folders", list)
        access.addItems(withTitles: Self.accessTitles.map(\.1))
        row("", access)
        access.setAccessibilityLabel("What the sandbox may do with the folder")
        // Sized for the longest of its texts: an alert can't grow while it shows.
        folderNote.stringValue = Self.note(.write)
        caption(folderNote)
        internet.addItems(withTitles: Self.internetTitles.map(\.1))
        internet.selectItem(at: Self.internetTitles.firstIndex { $0.0 == box.internet } ?? 0)
        row("Internet", internet)
        note("It never reaches this Mac, your home network or Tailscale. Agents need the internet to answer.")
        if !new { limits(box, machine) }
        note("A sandbox runs Linux, so it can't build Mac or iPhone apps.")
        fit()
        folderNote.heightAnchor.constraint(equalToConstant: folderNote.frame.height).isActive = true
        showFolders(select: 0)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func note(_ text: String) { caption(NSTextField(wrappingLabelWithString: text)) }

    private func limits(_ box: SandboxSettings, _ machine: Docker.Machine?) {
        memory.offer([Self.noLimit, "512 MB", "1 GB", "2 GB", "4 GB", "8 GB", "16 GB"])
        memory.stringValue = Self.text(memory: box.memory)
        row("Memory", memory)
        processors.offer([Self.noLimit, "1", "2", "4", "8"])
        processors.stringValue = box.processors == 0 ? Self.noLimit : String(box.processors)
        row("Processors", processors)
        processes.stringValue = String(box.processes)
        row("Processes", processes)
        note(Self.shared(machine))
    }

    /// Both limits are also Docker's own.
    static func shared(_ machine: Docker.Machine?) -> String {
        let has = machine.map { "Docker has \(size($0.memory)) of memory and \($0.processors) processors on this Mac" } ?? "Docker has its own limits for memory and processors"
        return has + ", shared by all sandboxes. You can change that in Docker's settings."
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory) }

    static func text(memory mb: Int) -> String {
        mb == 0 ? noLimit : mb % 1024 == 0 ? "\(mb / 1024) GB" : mb > 1024 && mb % 512 == 0 ? "\(Double(mb) / 1024) GB" : "\(mb) MB"
    }

    /// Megabytes of "2 GB", "1,5 GB", "512 MB" or "2" (gigabytes); 0 for no limit, nil for anything else.
    static func memory(_ text: String) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: ",", with: ".")
        if t == noLimit.lowercased() { return 0 }
        guard let m = t.wholeMatch(of: #/([0-9]{1,6}(?:\.[0-9]+)?) ?(mb|gb)?/#), let n = Double(m.1) else { return nil }
        let mb = Int((m.2 == "mb" ? n : n * 1024).rounded())
        return (SandboxSettings.leastMemory...1 << 22).contains(mb) ? mb : nil
    }

    // MARK: Folders

    private static func note(_ access: SandboxSettings.Folder.Access?) -> String {
        switch access {
        case nil: "It sees no folder of this Mac. It has its own files."
        case .read?: "It finds the folder in ~/Mac and can't change it."
        case .write?: "It finds the folder in ~/Mac. What runs in the sandbox can change and delete everything in it, and you may run those files later."
        case .copy?: "It gets its own copy in its home folder. The folder on this Mac stays as it is."
        }
    }

    private var chosen: Int? { folders.indices.contains(folder.indexOfSelectedItem) ? folder.indexOfSelectedItem : nil }

    private func showFolders(select i: Int) {
        folder.removeAllItems()
        // By index: two can have the same name.
        for f in folders { folder.menu?.addItem(withTitle: (f.path as NSString).abbreviatingWithTildeInPath, action: nil, keyEquivalent: "") }
        if folders.isEmpty { folder.addItem(withTitle: Self.noFolders) }
        folder.selectItem(at: min(i, max(0, folders.count - 1)))
        folderChosen()
    }

    @objc func folderChosen() {
        let f = chosen.map { folders[$0] }
        folder.isEnabled = f != nil
        remove.isEnabled = f != nil
        access.isEnabled = f != nil
        access.selectItem(at: Self.accessTitles.firstIndex { $0.0 == f?.access } ?? 0)
        folderNote.stringValue = Self.note(f?.access)
    }

    /// What the other sandboxes have, and this one apart from its folder `i`.
    private func beside(_ i: Int?) -> [SandboxFolders.Given] {
        others + folders.enumerated().filter { $0.offset != i }.map { .init($0.element, who: "this sandbox") }
    }

    @objc func accessChosen() {
        guard let i = chosen else { return }
        var f = folders[i]
        f.access = Self.accessTitles[max(0, access.indexOfSelectedItem)].0
        if let why = SandboxFolders.conflict(f, beside(i), home: home) {
            folderChosen()
            return tell(why)
        }
        folders[i] = f
        folderNote.stringValue = Self.note(folders[i].access)
    }

    @objc func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        // A link stays one here: `choose` follows it.
        panel.resolvesAliases = false
        Presenter.openPanel(panel, nil) { [weak self] url in
            guard let self, let path = url?.path else { return }
            switch SandboxFolders.choose(path, access: .read, home: self.home, own: self.own, beside: self.beside(nil)) {
            case .failure(let refusal): self.tell(refusal.why)
            case .success(let folder):
                if let i = self.folders.firstIndex(where: { $0.path == folder.path }) { return self.showFolders(select: i) }
                self.folders.append(folder)
                self.showFolders(select: self.folders.count - 1)
            }
        }
    }

    @objc func removeFolder() {
        guard let i = chosen else { return }
        folders.remove(at: i)
        showFolders(select: max(0, i - 1))
    }

    // MARK: Result

    struct Invalid: Error { let why: String }

    /// The sandbox as chosen: all the form doesn't show stays.
    func host(taken: [String]) -> Result<RemoteHost, Invalid> {
        var out = draft, box = draft.box ?? SandboxSettings()
        let typed = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return .failure(Invalid(why: "Give the sandbox a name.")) }
        guard !taken.contains(where: { $0.caseInsensitiveCompare(typed) == .orderedSame }) else { return .failure(Invalid(why: "“\(typed)” is already a server or sandbox. Choose another name.")) }
        out.name = typed
        box.agents = agents.filter { $0.box.state == .on }.map(\.kind)
        box.keep = Self.keepTitles[max(0, keep.indexOfSelectedItem)].0
        if box.keep == .lasting { box.closedAt = nil }
        box.internet = Self.internetTitles[max(0, internet.indexOfSelectedItem)].0
        for (i, f) in folders.enumerated() {
            if let why = SandboxFolders.conflict(f, beside(i), home: home) { return .failure(Invalid(why: why)) }
        }
        box.folders = folders
        if memory.superview != nil {
            guard let mb = Self.memory(memory.stringValue) else { return .failure(Invalid(why: "Enter the memory as a size from \(SandboxSettings.leastMemory) MB, for example 2 GB, or choose “\(Self.noLimit)”.")) }
            box.memory = mb
            let p = processors.stringValue.trimmingCharacters(in: .whitespaces)
            guard let n = p.caseInsensitiveCompare(Self.noLimit) == .orderedSame ? 0 : Int(p).flatMap({ (1...1024).contains($0) ? $0 : nil }) else {
                return .failure(Invalid(why: "Enter how many processors it may use, for example 2, or choose “\(Self.noLimit)”."))
            }
            box.processors = n
            let allowed = SandboxSettings.leastProcesses...SandboxSettings.mostProcesses
            guard let n = Int(processes.stringValue.trimmingCharacters(in: .whitespaces)), allowed.contains(n) else {
                return .failure(Invalid(why: "Enter how many processes may run at once, from \(allowed.lowerBound) to \(allowed.upperBound)."))
            }
            box.processes = n
        }
        out.box = box
        return .success(out)
    }
}
