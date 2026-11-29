import AppKit
import SwiftUI
import Carbon.HIToolbox
import ApplicationServices
import ScreenCaptureKit

// MARK: - Vensterwisselaar (⌥⇥ balk, ⌃⌥↑ overzicht) met sluitknoppen

/// Private maar door o.a. AltTab gebruikte functie: het CGWindowID achter een AX-venster.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

struct SwitcherItem: Identifiable {
    let id: String
    let windowID: CGWindowID
    let pid: pid_t
    let bundleID: String?
    let appName: String
    let title: String
    let icon: NSImage?
    let ax: AXUIElement
    let minimized: Bool
    let appHidden: Bool
    var playingAudio = false
    var needsAttention = false
}

/// Kleine paneelklasse die toetsen mag ontvangen zonder Sluiter zelf actief te maken.
final class SwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class Switcher: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = Switcher()

    enum Layout { case strip, grid }

    static let stripHotKeyID: UInt32 = 10
    static let stripBackHotKeyID: UInt32 = 11
    static let gridHotKeyID: UInt32 = 12

    @Published var items: [SwitcherItem] = []
    @Published var selection = 0
    @Published var layout: Layout = .strip
    @Published var thumbnails: [CGWindowID: NSImage] = [:]
    @Published var hovered: String?
    @Published var status = ""
    @Published var columns = 4
    @Published var cardWidth: CGFloat = 220

    private var panel: SwitcherPanel?
    private var keyMonitor: Any?
    private var holdTimer: Timer?
    private var loading = false
    private var pendingSteps = 0
    private var pendingQuit: pid_t?
    private(set) var isVisible = false

    static let spacing: CGFloat = 14
    static let padding: CGFloat = 18
    static let footerHeight: CGFloat = 36
    static func thumbHeight(_ w: CGFloat) -> CGFloat { (w * 0.62).rounded() }
    static func cardHeight(_ w: CGFloat) -> CGFloat { thumbHeight(w) + 16 + 38 }

    // MARK: Sneltoetsen

    func registerHotKeys() {
        let hk = HotKey.shared
        [Self.stripHotKeyID, Self.stripBackHotKeyID, Self.gridHotKeyID].forEach { hk.unregister(id: $0) }
        guard Settings.shared.switcherEnabled else { return }
        hk.register(id: Self.stripHotKeyID, keyCode: kVK_Tab, carbonModifiers: optionKey) { [weak self] in
            self?.hotKey(.strip, step: 1)
        }
        hk.register(id: Self.stripBackHotKeyID, keyCode: kVK_Tab, carbonModifiers: optionKey | shiftKey) { [weak self] in
            self?.hotKey(.strip, step: -1)
        }
        hk.register(id: Self.gridHotKeyID, keyCode: kVK_UpArrow, carbonModifiers: controlKey | optionKey) { [weak self] in
            self?.hotKey(.grid, step: 0)
        }
    }

    private func hotKey(_ requested: Layout, step: Int) {
        if loading { pendingSteps += step; return }
        if isVisible {
            if requested == .grid && layout == .grid { dismiss(); return }
            if requested == .grid { show(.grid, keepSelection: true); return }
            move(step)
            return
        }
        open(requested, initialStep: step)
    }

    // MARK: Openen / sluiten

    func open(_ requested: Layout, initialStep: Int = 0) {
        guard Model.axTrusted(prompt: false) else {
            _ = Model.axTrusted(prompt: true)
            AppDelegate.shared?.show()
            AppDelegate.shared?.model.status = "De vensterwisselaar heeft Toegankelijkheid nodig (zelfde toestemming als het Vensters-tabblad)."
            return
        }
        loading = true
        pendingSteps = 0
        DispatchQueue.global(qos: .userInteractive).async {
            let loaded = Self.loadWindows()
            DispatchQueue.main.async {
                self.loading = false
                self.items = loaded
                self.status = ""
                self.pendingQuit = nil
                guard !loaded.isEmpty else { NSSound.beep(); return }
                // ⌥⇥ = meteen het vorige venster (zoals AltTab/⌘⇥), ⌃⌥↑ begint bij het huidige.
                let start = requested == .strip && loaded.count > 1 ? (initialStep < 0 ? loaded.count - 1 : 1) : 0
                self.selection = Self.wrap(start + self.pendingSteps, loaded.count)
                // Snel tikken: ⌥ al losgelaten voordat de lijst er was → direct wisselen.
                if requested == .strip && !Self.optionHeld() {
                    self.focus(loaded[self.selection])
                    return
                }
                self.show(requested, keepSelection: true)
                self.loadThumbnails()
            }
        }
    }

    private func show(_ newLayout: Layout, keepSelection: Bool) {
        layout = newLayout
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let fit: (cols: Int, width: CGFloat)
        switch newLayout {
        case .strip: fit = Self.fit(count: items.count, maxW: visible.width * 0.9, maxH: visible.height * 0.75, preferred: 220, minimum: 120)
        case .grid: fit = Self.fit(count: items.count, maxW: visible.width * 0.96, maxH: visible.height * 0.94, preferred: 420, minimum: 140)
        }
        columns = fit.cols
        cardWidth = fit.width
        let rows = Int(ceil(Double(items.count) / Double(columns)))
        let contentW = CGFloat(columns) * (cardWidth + Self.spacing) - Self.spacing + 2 * Self.padding
        let contentH = CGFloat(rows) * (Self.cardHeight(cardWidth) + Self.spacing) - Self.spacing + 2 * Self.padding + Self.footerHeight
        let size = NSSize(width: contentW, height: min(contentH, visible.height * 0.94))
        let frame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)

        let p = panel ?? makePanel()
        p.setFrame(frame, display: true)
        p.makeKeyAndOrderFront(nil)
        isVisible = true
        if !keepSelection { selection = 0 }
        startHoldTimer()
    }

    private func makePanel() -> SwitcherPanel {
        let p = SwitcherPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                              backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.delegate = self

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        let host = NSHostingView(rootView: SwitcherView(s: self))
        host.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            host.topAnchor.constraint(equalTo: blur.topAnchor),
            host.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
        p.contentView = blur

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.isVisible, self.panel?.isKeyWindow == true else { return e }
            return self.handle(e) ? nil : e
        }
        panel = p
        return p
    }

    func dismiss() {
        holdTimer?.invalidate()
        holdTimer = nil
        panel?.orderOut(nil)
        isVisible = false
        hovered = nil
        pendingQuit = nil
    }

    /// Klik buiten het paneel = wegklikken.
    func windowDidResignKey(_ notification: Notification) {
        if isVisible { dismiss() }
    }

    /// Balk-modus: zodra ⌥ wordt losgelaten naar het gekozen venster gaan.
    private func startHoldTimer() {
        holdTimer?.invalidate()
        guard layout == .strip else { return }
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self, self.layout == .strip, self.isVisible else { return }
            if !Self.optionHeld() { self.commit() }
        }
    }

    static func optionHeld() -> Bool {
        CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
    }

    // MARK: Toetsen in het paneel

    private func handle(_ e: NSEvent) -> Bool {
        let shift = e.modifierFlags.contains(.shift)
        switch Int(e.keyCode) {
        case kVK_Escape: dismiss()
        case kVK_Return, kVK_ANSI_KeypadEnter: commit()
        case kVK_Space, kVK_ANSI_W: shift ? quitSelected() : closeSelected()
        case kVK_ANSI_Q: quitSelected()
        case kVK_ANSI_M: minimizeSelected()
        case kVK_ANSI_G: if layout == .strip { show(.grid, keepSelection: true) } // overzicht blijft open na ⌥ loslaten
        case kVK_Tab: move(shift ? -1 : 1)
        case kVK_RightArrow: move(1)
        case kVK_LeftArrow: move(-1)
        case kVK_DownArrow: move(columns, wrapAround: false)
        case kVK_UpArrow: move(-columns, wrapAround: false)
        default: return true // alles opslokken, anders piept macOS
        }
        return true
    }

    func move(_ delta: Int, wrapAround: Bool = true) {
        guard !items.isEmpty else { return }
        pendingQuit = nil
        if wrapAround {
            selection = Self.wrap(selection + delta, items.count)
        } else {
            let next = selection + delta
            if items.indices.contains(next) { selection = next }
        }
    }

    // MARK: Acties

    func commit() {
        guard items.indices.contains(selection) else { dismiss(); return }
        let item = items[selection]
        dismiss()
        focus(item)
    }

    func select(_ id: String) {
        if let i = items.firstIndex(where: { $0.id == id }) { selection = i }
    }

    func activate(_ id: String) {
        select(id)
        commit()
    }

    private func focus(_ item: SwitcherItem) {
        guard let app = NSRunningApplication(processIdentifier: item.pid) else { return }
        if item.minimized {
            AXUIElementSetAttributeValue(item.ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        app.unhide()
        AXUIElementSetAttributeValue(item.ax, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(item.ax, kAXRaiseAction as CFString)
        app.activate()
    }

    /// Spatie / W / ✕: venster sluiten. Vraagt het venster om bewaren, dan komt hij terug met een melding.
    func closeSelected(_ id: String? = nil) {
        if let id { select(id) }
        guard items.indices.contains(selection) else { return }
        pendingQuit = nil
        let item = items[selection]
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item.ax, kAXCloseButtonAttribute as CFString, &button) == .success,
              let b = button, CFGetTypeID(b) == AXUIElementGetTypeID() else {
            status = "“\(item.title)” heeft geen sluitknop — Q stopt de hele app."
            return
        }
        AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
        let index = selection
        removeItems { $0.id == item.id }
        status = "Venster “\(item.title)” gesloten."
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.isVisible, Self.stillOpen(item) else { return }
            var back = item
            back.needsAttention = true
            self.items.insert(back, at: min(index, self.items.count))
            self.selection = min(index, self.items.count - 1)
            self.status = "“\(item.title)” vraagt iets (bv. bewaren) — ⏎ om erheen te gaan."
        }
    }

    /// Q / ⇧-spatie: hele app stoppen. Beschermde app: eerst nogmaals drukken.
    func quitSelected(_ id: String? = nil) {
        if let id { select(id) }
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        guard let app = NSRunningApplication(processIdentifier: item.pid) else { return }
        if Settings.shared.isProtected(item.bundleID) && pendingQuit != item.pid {
            pendingQuit = item.pid
            status = "📌 \(item.appName) is beschermd — druk nogmaals Q om hem toch te stoppen."
            return
        }
        pendingQuit = nil
        _ = app.terminate()
        let count = items.filter { $0.pid == item.pid }.count
        removeItems { $0.pid == item.pid }
        status = "\(item.appName) wordt gestopt (\(count) \(count == 1 ? "venster" : "vensters"))."
    }

    func minimizeSelected() {
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        AXUIElementSetAttributeValue(item.ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        status = "“\(item.title)” geminimaliseerd."
    }

    func toggleProtect(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), let bid = item.bundleID else { return }
        let now = Settings.shared.toggleProtected(bid)
        status = now ? "📌 \(item.appName) is beschermd." : "\(item.appName) is niet meer beschermd."
        objectWillChange.send()
    }

    private func removeItems(where predicate: (SwitcherItem) -> Bool) {
        items.removeAll(where: predicate)
        if items.isEmpty {
            dismiss()
            return
        }
        selection = min(selection, items.count - 1)
    }

    private static func stillOpen(_ item: SwitcherItem) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(item.ax, kAXRoleAttribute as CFString, &role) == .success
    }

    // MARK: Vensters ophalen

    /// Alle standaardvensters van gewone apps, in de volgorde waarin ze op het scherm liggen
    /// (bovenste = laatst gebruikt). Geminimaliseerde/verborgen vensters achteraan.
    static func loadWindows() -> [SwitcherItem] {
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isTerminated
        }
        var zOrder: [CGWindowID: Int] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (i, w) in list.enumerated() where (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
                if let n = w[kCGWindowNumber as String] as? NSNumber { zOrder[n.uint32Value] = i }
            }
        }
        let lock = NSLock()
        var found: [(item: SwitcherItem, appIndex: Int, winIndex: Int)] = []
        DispatchQueue.concurrentPerform(iterations: apps.count) { ai in
            let app = apps[ai]
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 0.4)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { return }
            let appName = app.localizedName ?? "App"
            var local: [(SwitcherItem, Int, Int)] = []
            for (wi, w) in windows.enumerated() {
                if let sub = axString(w, kAXSubroleAttribute), sub != (kAXStandardWindowSubrole as String) { continue }
                var wid: CGWindowID = 0
                _ = _AXUIElementGetWindow(w, &wid)
                var minimized: CFTypeRef?
                AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minimized)
                let title = axString(w, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? appName
                local.append((SwitcherItem(id: "\(app.processIdentifier)-\(wid)-\(wi)", windowID: wid,
                                           pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                                           appName: appName, title: title, icon: app.icon, ax: w,
                                           minimized: (minimized as? Bool) ?? false, appHidden: app.isHidden),
                              ai, wi))
            }
            lock.lock(); found += local; lock.unlock()
        }
        found.sort { a, b in
            let za = zOrder[a.item.windowID] ?? Int.max, zb = zOrder[b.item.windowID] ?? Int.max
            if za != zb { return za < zb }
            if a.appIndex != b.appIndex { return a.appIndex < b.appIndex }
            return a.winIndex < b.winIndex
        }
        var items = found.map(\.item)
        // Geluid: hoort het geluid-makende proces (of zijn verantwoordelijke app) bij deze app?
        let audible = AudioActivity.playingPIDs()
        if !audible.isEmpty {
            let tree = ProcTree()
            var cache: [pid_t: Bool] = [:]
            for i in items.indices {
                let pid = items[i].pid
                if cache[pid] == nil { cache[pid] = tree.family(pid).contains(where: audible.contains) }
                items[i].playingAudio = cache[pid] ?? false
            }
        }
        return items
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    // MARK: Miniaturen (Schermopname)

    static var canCaptureThumbnails: Bool { CGPreflightScreenCaptureAccess() }

    static func requestThumbnailPermission() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func loadThumbnails() {
        guard #available(macOS 14.0, *), Self.canCaptureThumbnails else { return }
        let wanted = items.filter { !$0.minimized && $0.windowID != 0 }.map(\.windowID)
        // Oude miniaturen van gesloten vensters opruimen.
        thumbnails = thumbnails.filter { wanted.contains($0.key) }
        let targetWidth = Double(cardWidth) * 2
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
            let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            await withTaskGroup(of: (CGWindowID, NSImage?).self) { group in
                for wid in wanted {
                    guard let scw = byID[wid] else { continue }
                    group.addTask {
                        let cfg = SCStreamConfiguration()
                        let f = scw.frame
                        let ratio = min(1, targetWidth / max(f.width, 1))
                        cfg.width = max(1, Int(f.width * ratio))
                        cfg.height = max(1, Int(f.height * ratio))
                        cfg.showsCursor = false
                        let filter = SCContentFilter(desktopIndependentWindow: scw)
                        guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else {
                            return (wid, nil)
                        }
                        return (wid, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                    }
                }
                for await (wid, image) in group {
                    guard let image else { continue }
                    await MainActor.run { self.thumbnails[wid] = image }
                }
            }
        }
    }

    // MARK: Hulpjes

    static func wrap(_ i: Int, _ n: Int) -> Int { n == 0 ? 0 : ((i % n) + n) % n }

    /// Grootste kaartbreedte waarbij alles past.
    static func fit(count: Int, maxW: CGFloat, maxH: CGFloat, preferred: CGFloat, minimum: CGFloat) -> (cols: Int, width: CGFloat) {
        let n = max(count, 1)
        var w = preferred
        while true {
            let cols = max(1, min(n, Int((maxW - 2 * padding + spacing) / (w + spacing))))
            let rows = Int(ceil(Double(n) / Double(cols)))
            let h = CGFloat(rows) * (cardHeight(w) + spacing) - spacing + 2 * padding + footerHeight
            if h <= maxH || w <= minimum { return (cols, w) }
            w -= 10
        }
    }
}

// MARK: - Weergave

struct SwitcherView: View {
    @ObservedObject var s: Switcher
    @ObservedObject var settings = Settings.shared

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(s.cardWidth), spacing: Switcher.spacing), count: s.columns),
                              spacing: Switcher.spacing) {
                        ForEach(Array(s.items.enumerated()), id: \.element.id) { index, item in
                            SwitcherCard(s: s, item: item, selected: index == s.selection,
                                         isProtected: settings.isProtected(item.bundleID))
                                .id(item.id)
                        }
                    }
                    .padding(Switcher.padding)
                }
                .onChange(of: s.selection) { i in
                    if s.items.indices.contains(i) { proxy.scrollTo(s.items[i].id) }
                }
            }
            HStack(spacing: 8) {
                Text(s.status.isEmpty ? hint : s.status)
                    .font(.system(size: 11, weight: s.status.isEmpty ? .regular : .semibold))
                    .opacity(s.status.isEmpty ? 0.6 : 1)
                    .lineLimit(1)
                Spacer()
                if !Switcher.canCaptureThumbnails {
                    Button("Miniaturen aanzetten") { Switcher.requestThumbnailPermission() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }
            .padding(.horizontal, Switcher.padding)
            .frame(height: Switcher.footerHeight)
        }
        .foregroundColor(.white)
        .environment(\.colorScheme, .dark)
    }

    private var hint: String {
        s.layout == .strip
            ? "⌥ loslaten = ga erheen · spatie/W sluit venster · Q stopt app · M minimaliseer · G overzicht · esc annuleer"
            : "⏎/klik = ga erheen · spatie/W sluit venster · Q stopt app · M minimaliseer · ←↑↓→ kiezen · esc sluit"
    }
}

struct SwitcherCard: View {
    @ObservedObject var s: Switcher
    let item: SwitcherItem
    let selected: Bool
    let isProtected: Bool

    var body: some View {
        let hovered = s.hovered == item.id
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                preview
                    .frame(width: s.cardWidth - 16, height: Switcher.thumbHeight(s.cardWidth))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if hovered || selected {
                    Button { s.closeSelected(item.id) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.black.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                    .padding(5)
                    .help("Venster sluiten (spatie)")
                }
            }
            HStack(spacing: 5) {
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                }
                Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                if item.playingAudio {
                    Image(systemName: "speaker.wave.2.fill").font(.system(size: 10)).help("Maakt geluid")
                }
                if isProtected {
                    Image(systemName: "pin.fill").font(.system(size: 10)).foregroundColor(.orange).help("Beschermd")
                }
            }
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundColor(item.needsAttention ? .orange : .white.opacity(0.55))
                .lineLimit(1)
        }
        .padding(8)
        .frame(width: s.cardWidth, height: Switcher.cardHeight(s.cardWidth), alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(
            selected ? Color.accentColor.opacity(0.45) : hovered ? Color.white.opacity(0.08) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(
            item.needsAttention ? Color.orange : selected ? Color.accentColor : Color.clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { s.hovered = item.id } else if s.hovered == item.id { s.hovered = nil }
        }
        .onTapGesture { s.activate(item.id) }
        .contextMenu {
            Button("Ga erheen") { s.activate(item.id) }
            Button("Venster sluiten") { s.closeSelected(item.id) }
            Button("\(item.appName) stoppen") { s.quitSelected(item.id) }
            Divider()
            Button(isProtected ? "Bescherming opheffen" : "Beschermen 📌") { s.toggleProtect(item.id) }
        }
    }

    private var subtitle: String {
        var parts = [item.appName]
        if item.minimized { parts.append("geminimaliseerd") }
        if item.appHidden { parts.append("verborgen") }
        if item.needsAttention { parts.append("wacht op jou") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var preview: some View {
        if let img = s.thumbnails[item.windowID] {
            ZStack {
                Color.black.opacity(0.25)
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
            }
        } else {
            ZStack {
                Color.white.opacity(0.06)
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().frame(width: 64, height: 64)
                        .opacity(item.minimized ? 0.6 : 1)
                }
            }
        }
    }
}
