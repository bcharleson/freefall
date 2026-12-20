import AppKit

/// Says when the user left this Mac (locked it, let it sleep, or switched to
/// another account) and when they are back. Each is said once, whatever
/// order macOS sends its notices in.
@MainActor
final class AwayWatch {
    private var reasons: Set<String> = []
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    var away: Bool { !reasons.isEmpty }

    init(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         system: NotificationCenter = DistributedNotificationCenter.default(),
         left: @escaping () -> Void, back: @escaping () -> Void) {
        let pairs: [(NotificationCenter, String, Notification.Name, Notification.Name)] = [
            (system, "lock", .init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked")),
            (workspace, "sleep", NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (workspace, "account", NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
        ]
        for (center, reason, went, came) in pairs {
            tokens.append((center, center.addObserver(forName: went, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let first = !self.away
                    self.reasons.insert(reason)
                    if first { left() }
                }
            }))
            tokens.append((center, center.addObserver(forName: came, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.reasons.remove(reason) != nil, !self.away else { return }
                    back()
                }
            }))
        }
    }

    deinit { tokens.forEach { $0.0.removeObserver($0.1) } }
}
