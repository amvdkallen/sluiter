import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import Darwin

// MARK: - Model

struct Item: Identifiable {
    enum Kind { case app, window, tab, process }
    let id: String
    let kind: Kind
    let pid: pid_t
    let bundleID: String?
    let title: String
    let subtitle: String
    let icon: NSImage?
    var memoryMB: Double
    let window: AXUIElement?
    var tab: TabRef? = nil
    var cpuPercent: Double? = nil
    var notResponding = false
    var playingAudio = false
    var lastUsed: Date? = nil
}

final class Model: ObservableObject {
    enum Mode: Int, CaseIterable {
        case apps, windows, tabs, processes
        var title: String { ["Apps", "Vensters", "Tabbladen", "Processen"][rawValue] }
        var noun: String { ["apps", "vensters", "tabbladen", "processen"][rawValue] }
        /// Tabbladen met live CPU/geheugen-cijfers.
        var hasMetrics: Bool { self == .apps || self == .processes }
    }

    enum SortOrder: String, CaseIterable {
        case memory = "Geheugen", cpu = "CPU", audio = "Geluid", idle = "Langst ongebruikt", name = "Naam"
        var next: SortOrder {
            let all = Self.allCases
            return all[(all.firstIndex(of: self)! + 1) % all.count]
        }
    }

    @Published var sortOrder: SortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: "sortOrder") ?? "") ?? .memory {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue, forKey: "sortOrder")
            sortItems()
            selection = 0
        }
    }

    @Published var mode: Mode = .apps
    @Published var items: [Item] = []
    @Published var selection = 0
    @Published var filter = "" { didSet { selection = 0 } }
    @Published var status = ""
    @Published var loading = false
    /// Gemarkeerde items (id's) voor meervoudig sluiten.
    @Published var marked: Set<String> = []
    /// Systeembrede cijfers voor de balk bovenin.
    @Published var stats: SystemStats?

    private var generation = 0
    private var cpuSamples: [pid_t: (ns: UInt64, at: UInt64)] = [:]
    private var hangStrikes: [pid_t: Int] = [:]
    private var liveTimer: Timer?
    private var measuring = false

    init() {
        // Live CPU/geheugen bijwerken zolang het venster in beeld is.
        liveTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshStats()
            self?.refreshMetrics()
        }
        refreshStats()
    }

    private func refreshStats() {
        guard stats == nil || (NSApp.isActive && AppDelegate.shared?.window.isVisible == true) else { return }
        let previous = stats
        DispatchQueue.global(qos: .utility).async {
            let s = SystemStats.measure(previous: previous)
            DispatchQueue.main.async { self.stats = s }
        }
    }
    /// Welke bevestiging openstaat (tweede keer drukken = uitvoeren).
    private var pendingConfirm: String?

    var visible: [Item] {
        guard !filter.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(filter) ||
            $0.subtitle.localizedCaseInsensitiveContains(filter)
        }
    }

    var selectedItem: Item? {
        let v = visible
        return v.indices.contains(selection) ? v[selection] : nil
    }

    // MARK: Laden

    func reload(keepSelection: Bool = false) {
        generation += 1
        let gen = generation
        let mode = self.mode
        let previousID = selectedItem?.id
        loading = true

        if mode == .windows && !Self.axTrusted(prompt: false) {
            items = []
            loading = false
            needsPermission = true
            startPermissionPolling()
            return
        }
        needsPermission = false

        DispatchQueue.global(qos: .userInitiated).async {
            var unresponsive = 0
            var tabErrors: [String] = []
            let result: [Item]
            switch mode {
            case .apps: result = Self.loadApps()
            case .windows: result = Self.loadWindows(unresponsive: &unresponsive)
            case .tabs:
                let loaded = BrowserTabs.load()
                result = loaded.items
                tabErrors = loaded.errors
            case .processes: result = Self.loadProcesses()
            }
            let metrics = mode.hasMetrics ? Metrics.measure(pids: result.map(\.pid), checkHang: false) : nil
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.items = result
                if let metrics { self.apply(metrics) }
                if mode == .processes { self.sortItems() }
                if mode == .apps {
                    let tracker = UsageTracker.shared
                    for i in self.items.indices {
                        if let app = NSRunningApplication(processIdentifier: self.items[i].pid) {
                            self.items[i].lastUsed = tracker.lastUsed(app)
                        }
                    }
                    self.sortItems()
                }
                self.loading = false
                let ids = Set(result.map(\.id))
                self.marked = self.marked.intersection(ids)
                if !tabErrors.isEmpty { self.status = tabErrors.joined(separator: " ") }
                if mode == .windows && unresponsive > 0 && self.status.isEmpty {
                    self.status = "\(unresponsive) app(s) gaven geen antwoord (te traag of geen vensters)."
                }
                if keepSelection, let id = previousID, let idx = self.visible.firstIndex(where: { $0.id == id }) {
                    self.selection = idx
                } else {
                    self.clampSelection()
                }
            }
        }
    }

    private static func regularApps() -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isTerminated
        }
    }

    private static func loadApps() -> [Item] {
        let tree = ProcTree()
        return regularApps()
            .filter { $0.bundleIdentifier != "com.apple.finder" }
            .map { app in
                Item(id: "app-\(app.processIdentifier)", kind: .app, pid: app.processIdentifier,
                     bundleID: app.bundleIdentifier,
                     title: app.localizedName ?? "Onbekend",
                     subtitle: app.isHidden ? "verborgen" : "",
                     icon: app.icon, memoryMB: tree.totalMB(app.processIdentifier), window: nil)
            }
    }

    /// Achtergrondprocessen van jouw gebruiker die niet bij een gewone app horen
    /// (helpers, menubalk-apps, sync-diensten, scripts). macOS-systeemprocessen worden
    /// bewust verborgen, zodat je niet per ongeluk iets kritieks (zoals loginwindow) stopt.
    static func loadProcesses() -> [Item] {
        let tree = ProcTree()
        let me = ProcessInfo.processInfo.processIdentifier
        let uid = getuid()
        // Alles wat al onder een gewone app valt (incl. helpers) overslaan.
        var covered = Set(tree.family(me))
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            covered.formUnion(tree.family(app.processIdentifier))
        }
        let systemPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/", "/private/var/", "/Library/Developer/CommandLineTools/"]
        // 1) Kandidaten: eigen processen, niet onder een app, niet van macOS zelf, ≥ 5 MB.
        var candidates: [pid_t: String] = [:]
        for (pid, info) in tree.info where info.uid == uid && !covered.contains(pid) {
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { continue }
            let path = String(cString: buf)
            if !systemPrefixes.contains(where: path.hasPrefix) { candidates[pid] = path }
        }
        // 2) Alleen de top van elke procesboom tonen; kinderen tellen mee in het totaal.
        let home = NSHomeDirectory()
        var out: [Item] = []
        for (pid, path) in candidates {
            guard let info = tree.info[pid], candidates[info.ppid] == nil else { continue }
            let mb = tree.totalMB(pid)
            guard mb >= 5 else { continue }
            let running = NSRunningApplication(processIdentifier: pid)
            let isMenuBar = running?.activationPolicy == .accessory
            let shortPath = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
            out.append(Item(id: "proc-\(pid)", kind: .process, pid: pid,
                            bundleID: running?.bundleIdentifier,
                            title: running?.localizedName ?? Self.friendlyName(pid: pid, name: info.name, path: path),
                            subtitle: (isMenuBar ? "menubalk-app · " : "") + shortPath,
                            icon: running?.icon ?? NSWorkspace.shared.icon(forFile: path),
                            memoryMB: mb, window: nil))
        }
        return out
    }

    /// Maakt procesnamen leesbaar: "2.1.311" → "claude 2.1.311", "Python" → "Python · server.py".
    static func friendlyName(pid: pid_t, name: String, path: String) -> String {
        let isVersion = { (s: String) in !s.isEmpty && s.allSatisfy { $0.isNumber || $0 == "." } }
        if isVersion(name) {
            let skip: Set<String> = ["versions", "bin", "MacOS", "Contents", "current", "libexec"]
            let parts = path.split(separator: "/").map(String.init).dropLast()
            if let owner = parts.reversed().first(where: { !skip.contains($0) && !isVersion($0) }) {
                return "\(owner) \(name)"
            }
        }
        let interpreters = ["python", "node", "ruby", "java", "perl", "php", "bash", "zsh", "sh", "deno", "bun"]
        if interpreters.contains(where: { name.lowercased().hasPrefix($0) }),
           let script = processArguments(pid).dropFirst().first(where: { !$0.hasPrefix("-") }) {
            return "\(name) · \((script as NSString).lastPathComponent)"
        }
        return name
    }

    /// Opstartargumenten van een proces (via KERN_PROCARGS2).
    static func processArguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }   // pad naar het programma overslaan
        while i < size && buf[i] == 0 { i += 1 }   // opvulling overslaan
        var args: [String] = []
        while args.count < Int(argc) && i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    /// Sorteert de app-lijst volgens de gekozen volgorde (vensters blijven per app gegroepeerd).
    func sortItems() {
        guard mode.hasMetrics else { return }
        let id = selectedItem?.id
        switch sortOrder {
        case .memory: items.sort { $0.memoryMB > $1.memoryMB }
        case .cpu: items.sort { ($0.cpuPercent ?? 0, $0.memoryMB) > ($1.cpuPercent ?? 0, $1.memoryMB) }
        case .audio: items.sort { ($0.playingAudio ? 1 : 0, $0.memoryMB) > ($1.playingAudio ? 1 : 0, $1.memoryMB) }
        case .idle: items.sort { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
        case .name: items.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
        if let id, let idx = visible.firstIndex(where: { $0.id == id }) { selection = idx }
    }

    func cycleSort() {
        sortOrder = sortOrder.next
        status = "Gesorteerd op: \(sortOrder.rawValue.lowercased())"
    }

    private static func loadWindows(unresponsive: inout Int) -> [Item] {
        var out: [Item] = []
        for app in regularApps() {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 1.0) // trage apps niet eindeloos laten blokkeren
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &value)
            guard err == .success, let windows = value as? [AXUIElement] else {
                if err == .cannotComplete { unresponsive += 1 }
                continue
            }
            let appName = app.localizedName ?? "Onbekend"
            for (i, w) in windows.enumerated() {
                if let sub = axString(w, kAXSubroleAttribute), sub != (kAXStandardWindowSubrole as String) { continue }
                let title = axString(w, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? "(zonder titel)"
                var minimized: CFTypeRef?
                AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minimized)
                let isMin = (minimized as? Bool) ?? false
                out.append(Item(id: "win-\(app.processIdentifier)-\(i)-\(title)", kind: .window,
                                pid: app.processIdentifier, bundleID: app.bundleIdentifier, title: title,
                                subtitle: appName + (isMin ? " · geminimaliseerd" : ""),
                                icon: app.icon, memoryMB: 0, window: w))
            }
        }
        return out
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    static func axTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    // MARK: Toestemming

    @Published var needsPermission = false
    private var permissionTimer: Timer?

    /// Opent Systeeminstellingen op de juiste plek en zet Sluiter in de lijst.
    func requestPermission() {
        _ = Self.axTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Controleert elke seconde of de toestemming er is, en laadt dan automatisch.
    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if Self.axTrusted(prompt: false) {
                t.invalidate()
                self.permissionTimer = nil
                self.needsPermission = false
                if self.mode == .windows {
                    self.status = "Toegang gekregen ✓"
                    self.reload()
                }
            }
        }
    }

    // MARK: Acties

    func move(_ delta: Int) {
        let count = visible.count
        guard count > 0 else { return }
        selection = min(max(0, selection + delta), count - 1)
        pendingConfirm = nil
    }

    func jump(toEnd: Bool) {
        selection = toEnd ? max(0, visible.count - 1) : 0
    }

    // MARK: Live meten (CPU, geheugen, hangen)

    private func refreshMetrics() {
        guard mode.hasMetrics, !measuring, !items.isEmpty, NSApp.isActive,
              AppDelegate.shared?.window.isVisible == true else { return }
        measuring = true
        let pids = items.map(\.pid)
        let mode = self.mode
        let checkHang = mode == .apps && Self.axTrusted(prompt: false)
        DispatchQueue.global(qos: .utility).async {
            let m = Metrics.measure(pids: pids, checkHang: checkHang)
            DispatchQueue.main.async {
                self.measuring = false
                if self.mode == mode { self.apply(m) }
            }
        }
    }

    private func apply(_ m: Metrics) {
        for i in items.indices {
            let pid = items[i].pid
            if let mem = m.memoryMB[pid] { items[i].memoryMB = mem }
            if let ns = m.cpuNanos[pid] {
                if let prev = cpuSamples[pid], m.timestamp > prev.at, ns >= prev.ns {
                    items[i].cpuPercent = Double(ns - prev.ns) / Double(m.timestamp - prev.at) * 100
                }
                cpuSamples[pid] = (ns, m.timestamp)
            }
            items[i].playingAudio = m.playingAudio.contains(pid)
            if m.hangChecked {
                // Pas na twee keer achter elkaar geen antwoord markeren (voorkomt valse meldingen).
                hangStrikes[pid] = m.hung.contains(pid) ? (hangStrikes[pid] ?? 0) + 1 : 0
                items[i].notResponding = (hangStrikes[pid] ?? 0) >= 2
            }
        }
    }

    // MARK: Markeren

    /// ⌘-klik: markering van één rij aan/uit.
    func toggleMark(at index: Int) {
        let v = visible
        guard v.indices.contains(index) else { return }
        let id = v[index].id
        if marked.contains(id) { marked.remove(id) } else { marked.insert(id) }
        selection = index
        updateMarkStatus()
    }

    /// ⇧↑/⇧↓: huidige rij markeren en doorschuiven (markering uitbreiden).
    func extendMark(_ delta: Int) {
        let v = visible
        guard v.indices.contains(selection) else { return }
        marked.insert(v[selection].id)
        move(delta)
        if v.indices.contains(selection) { marked.insert(v[selection].id) }
        updateMarkStatus()
    }

    /// ⌘A: alles in de lijst markeren, of — als alles al gemarkeerd is — alles wissen.
    func toggleMarkAll() {
        let ids = Set(visible.map(\.id))
        marked = ids.isSubset(of: marked) ? [] : marked.union(ids)
        updateMarkStatus()
    }

    /// Items die nu geluid maken.
    var audible: [Item] { items.filter(\.playingAudio) }

    /// ⌘G: markeer alles wat geluid maakt (nogmaals = markering eraf), daarna spatie/⏎ om te sluiten.
    func markAudible() {
        let ids = Set(audible.map(\.id))
        guard !ids.isEmpty else {
            status = mode.hasMetrics ? "Er maakt nu niets geluid." : "Geluid zie je in Apps en Processen."
            return
        }
        marked = ids.isSubset(of: marked) ? marked.subtracting(ids) : marked.union(ids)
        if !marked.isEmpty, let first = visible.firstIndex(where: { ids.contains($0.id) }) { selection = first }
        updateMarkStatus()
    }

    func clearMarks() {
        marked = []
        status = ""
    }

    private func updateMarkStatus() {
        status = marked.isEmpty ? "" : "\(marked.count) gemarkeerd — spatie/⏎ sluit ze allemaal, esc wist de markering."
    }

    func toggleMode() {
        setMode(Mode(rawValue: (mode.rawValue + 1) % Mode.allCases.count)!)
    }

    func setMode(_ newMode: Mode) {
        mode = newMode
        filter = ""
        marked = []
        status = ""
        items = []
        reload()
    }

    func closeSelected(force: Bool) {
        if !marked.isEmpty {
            closeMarked(force: force)
            return
        }
        guard let item = selectedItem else { return }
        pendingConfirm = nil
        close(item, force: force)
        items.removeAll { $0.id == item.id }
        clampSelection()
        scheduleResync()
    }

    /// Vraagt bij de eerste keer om bevestiging; geeft true als de actie nu mag.
    private func confirm(_ key: String, _ message: String) -> Bool {
        if pendingConfirm == key {
            pendingConfirm = nil
            return true
        }
        pendingConfirm = key
        status = message
        return false
    }

    /// ⌘⏎: sluit alles wat zichtbaar is in de lijst, behalve beschermde apps.
    func closeAllVisible() {
        let settings = Settings.shared
        let all = visible
        let targets = all.filter { !settings.isProtected($0.bundleID) }
        let skipped = all.count - targets.count
        guard !targets.isEmpty else {
            status = skipped > 0 ? "Alles in deze lijst is beschermd." : ""
            return
        }
        let noun = mode.noun
        guard confirm("all", "Druk nogmaals ⌘⏎ om \(targets.count) \(noun) te sluiten"
                      + (skipped > 0 ? " (\(skipped) beschermd blijven open)." : ".")) else { return }
        closeMany(targets)
    }

    /// Opruimen: sluit álle apps behalve beschermde, ongeacht filter of tabblad.
    func cleanUp() {
        let settings = Settings.shared
        let targets = Self.regularApps().filter {
            $0.bundleIdentifier != "com.apple.finder" && !settings.isProtected($0.bundleIdentifier)
        }
        guard !targets.isEmpty else {
            status = "Niets op te ruimen — alleen beschermde apps zijn open."
            return
        }
        let protectedCount = settings.protectedApps.count
        guard confirm("cleanup", "Opruimen: druk nogmaals ⌘⌫ om \(targets.count) apps te sluiten"
                      + (protectedCount > 0 ? " (beschermde apps blijven open)." : ". Tip: bescherm apps met ⌘P.")) else { return }
        targets.forEach { _ = $0.terminate() }
        if mode == .apps {
            let pids = Set(targets.map(\.processIdentifier))
            items.removeAll { pids.contains($0.pid) }
        }
        clampSelection()
        status = "Opgeruimd: \(targets.count) apps worden afgesloten."
        scheduleResync()
    }

    private func closeMany(_ targets: [Item]) {
        closeTabs(targets.filter { $0.kind == .tab })
        targets.filter { $0.kind != .tab }.forEach { close($0, force: false) }
        let ids = Set(targets.map(\.id))
        items.removeAll { ids.contains($0.id) }
        filter = ""
        clampSelection()
        status = "\(targets.count) gesloten."
        scheduleResync()
    }

    /// Sluit alle gemarkeerde items. Beschermde apps worden overgeslagen,
    /// tenzij je er precies één hebt gemarkeerd.
    private func closeMarked(force: Bool) {
        let settings = Settings.shared
        let chosen = items.filter { marked.contains($0.id) }
        let targets = chosen.count == 1 ? chosen : chosen.filter { !settings.isProtected($0.bundleID) }
        let skipped = chosen.count - targets.count
        pendingConfirm = nil
        closeTabs(targets.filter { $0.kind == .tab })
        targets.filter { $0.kind != .tab }.forEach { close($0, force: force) }
        let ids = Set(targets.map(\.id))
        items.removeAll { ids.contains($0.id) }
        marked = []
        clampSelection()
        status = "\(targets.count) gesloten" + (skipped > 0 ? ", \(skipped) beschermd overgeslagen." : ".")
        scheduleResync()
    }

    /// ⌘P: bescherm de app van het geselecteerde item (of haal de bescherming weg).
    func toggleProtectSelected() {
        guard let item = selectedItem else { return }
        guard let id = item.bundleID else {
            status = "Deze app kan niet beschermd worden (geen bundle-ID)."
            return
        }
        let appName = NSRunningApplication(processIdentifier: item.pid)?.localizedName ?? item.title
        let now = Settings.shared.toggleProtected(id)
        status = now ? "📌 \(appName) is beschermd en wordt niet meer meegesloten."
                     : "\(appName) is niet meer beschermd."
    }

    private func close(_ item: Item, force: Bool) {
        switch item.kind {
        case .app:
            guard let app = NSRunningApplication(processIdentifier: item.pid) else { return }
            let ok = force ? app.forceTerminate() : app.terminate()
            status = ok ? "\(item.title) \(force ? "geforceerd gestopt" : "wordt afgesloten")…"
                        : "\(item.title) reageert niet — probeer ⇧⏎ om te forceren."
        case .window:
            guard let w = item.window else { return }
            var button: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &button) == .success,
               let b = button, CFGetTypeID(b) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
                status = "Venster “\(item.title)” gesloten."
            } else {
                status = "Dit venster heeft geen sluitknop."
            }
        case .tab:
            closeTabs([item])
        case .process:
            if let app = NSRunningApplication(processIdentifier: item.pid), app.activationPolicy != .prohibited {
                _ = force ? app.forceTerminate() : app.terminate()
            } else if kill(item.pid, force ? SIGKILL : SIGTERM) != 0 {
                status = "\(item.title) kon niet gestopt worden (\(String(cString: strerror(errno))))."
                return
            }
            status = "\(item.title) \(force ? "geforceerd gestopt" : "wordt gestopt")…"
        }
    }

    private let tabQueue = DispatchQueue(label: "sluiter.tabs")

    // MARK: Springen (→)

    /// Brengt de geselecteerde app, het venster of het tabblad naar voren.
    func focusSelected() {
        guard let item = selectedItem, let app = NSRunningApplication(processIdentifier: item.pid) else { return }
        switch item.kind {
        case .app, .process:
            app.unhide()
            app.activate(options: [.activateAllWindows])
        case .window:
            if let w = item.window {
                AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            }
            app.unhide()
            app.activate()
        case .tab:
            guard let ref = item.tab else { return }
            tabQueue.async { BrowserTabs.focus(ref) }
        }
    }

    /// Groepssleutel voor kopjes in de lijst (vensters per app, tabbladen per browservenster).
    func groupKey(_ item: Item) -> String? {
        switch item.kind {
        case .app, .process: return nil
        case .window: return "pid-\(item.pid)"
        case .tab: return item.tab.map { "\($0.bundleID)-\($0.windowID)" }
        }
    }

    /// Kopje voor een groep, bv. "Safari · 4 vensters".
    func groupTitle(for item: Item, in list: [Item]) -> String {
        let key = groupKey(item)
        let count = list.filter { groupKey($0) == key }.count
        let appName = NSRunningApplication(processIdentifier: item.pid)?.localizedName ?? "App"
        switch item.kind {
        case .tab:
            // Nummer het browservenster binnen deze browser.
            let windowKeys = list.compactMap { $0.tab?.bundleID == item.tab?.bundleID ? groupKey($0) : nil }
            var seen: [String] = []
            for k in windowKeys where !seen.contains(k) { seen.append(k) }
            let nr = (seen.firstIndex(of: key ?? "") ?? 0) + 1
            return "\(appName) — venster \(nr) · \(count) \(count == 1 ? "tabblad" : "tabbladen")"
        default:
            return "\(appName) · \(count) \(count == 1 ? "venster" : "vensters")"
        }
    }

    /// Sluit tabbladen op de achtergrond. Safari-tabbladen hebben geen vast id, dus die
    /// sluiten we per venster van achter naar voren, en schuiven we de overige indexen op.
    private func closeTabs(_ tabs: [Item]) {
        let refs = tabs.compactMap(\.tab).sorted {
            ($0.bundleID, $0.windowID, -$0.index) < ($1.bundleID, $1.windowID, -$1.index)
        }
        guard !refs.isEmpty else { return }
        for ref in refs where ref.tabID == nil {
            for i in items.indices {
                guard var other = items[i].tab, other.tabID == nil, other.bundleID == ref.bundleID,
                      other.windowID == ref.windowID, other.index > ref.index else { continue }
                other.index -= 1
                items[i].tab = other
            }
        }
        status = refs.count == 1 ? "Tabblad “\(tabs.first?.title ?? "")” gesloten." : "\(refs.count) tabbladen gesloten."
        tabQueue.async {
            let errors = refs.compactMap { BrowserTabs.close($0) }
            if let first = errors.first {
                DispatchQueue.main.async { self.status = first }
            }
        }
    }

    private func clampSelection() {
        selection = min(selection, max(0, visible.count - 1))
    }

    /// Na een sluit-actie de lijst opnieuw ophalen (bv. als een app weigerde te stoppen).
    private func scheduleResync() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, AppDelegate.shared?.window.isVisible == true else { return }
            self.reload(keepSelection: true)
        }
    }
}

