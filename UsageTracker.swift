import AppKit

// MARK: - Bijhouden wanneer je een app voor het laatst gebruikte

/// Onthoudt per app wanneer hij voor het laatst op de voorgrond stond.
/// Wordt bewaard in UserDefaults, zodat het een herstart van Sluiter overleeft.
/// Sleutel = pid + startmoment van de app: een opnieuw gestarte app (of een hergebruikt pid)
/// erft dus nooit een oude tijd.
final class UsageTracker {
    static let shared = UsageTracker()

    private static let defaultsKey = "usageLastUsed.v2"
    private var lastUsed: [String: Date] = [:]
    private var observers: [Any] = []

    private init() {
        restore()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.record(app)
            })
        }
        observers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self.lastUsed[Self.key(app)] = nil
            self.save()
        })
        if let front = NSWorkspace.shared.frontmostApplication { record(front) }
    }

    private static func key(_ app: NSRunningApplication) -> String {
        "\(app.processIdentifier)-\(Int(app.launchDate?.timeIntervalSince1970 ?? 0))"
    }

    private func record(_ app: NSRunningApplication) {
        lastUsed[Self.key(app)] = Date()
        save()
    }

    private func save() {
        UserDefaults.standard.set(lastUsed.mapValues(\.timeIntervalSince1970), forKey: Self.defaultsKey)
    }

    /// Oude tijden terugzetten, alleen voor apps die nog steeds (dezelfde instantie) draaien.
    private func restore() {
        let stored = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: Double] ?? [:]
        let running = Set(NSWorkspace.shared.runningApplications.map(Self.key))
        lastUsed = stored.filter { running.contains($0.key) }.mapValues { Date(timeIntervalSince1970: $0) }
        save()
    }

    /// Laatste keer op de voorgrond; nil = niet waargenomen (dan tonen we dat eerlijk).
    func lastUsed(_ app: NSRunningApplication) -> Date? {
        if app.isActive { return Date() }
        return lastUsed[Self.key(app)]
    }

    /// Bv. "zojuist gebruikt", "gebruikt 12 min. geleden", "gebruik onbekend · open sinds 09:14".
    func describe(_ date: Date?, launched: Date? = nil) -> String {
        guard let date else {
            guard let launched else { return "gebruik onbekend" }
            let f = DateFormatter()
            f.locale = Locale(identifier: "nl_NL")
            f.dateFormat = Calendar.current.isDateInToday(launched) ? "HH:mm" : "d MMM HH:mm"
            return "gebruik onbekend · open sinds \(f.string(from: launched))"
        }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "zojuist gebruikt" }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "nl_NL")
        f.unitsStyle = .short
        return "gebruikt " + f.localizedString(for: date, relativeTo: Date())
    }
}
