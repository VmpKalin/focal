import AppKit

/// The switcher's window list, kept ready in the background so ⌘Tab never waits on other apps.
///
/// Collecting windows means an Accessibility call into every app, and a busy app answers slowly (up
/// to the 1 s messaging timeout), which used to freeze the panel while it opened. Now the list is
/// collected off the main thread whenever something changes (an app switch, launch or quit, a desktop
/// switch, windows found on other desktops) and each time the switcher opens. The switcher shows the
/// last list at once and updates in place when the fresh one lands, a few milliseconds later.
@MainActor
final class WindowCache {
    static let shared = WindowCache()
    static let didChange = Notification.Name("FocalWindowCacheChanged")

    private(set) var list = Windows.WindowList()
    private var inFlight = false
    private var pending = false
    private let queue = DispatchQueue(label: "focal.window-cache", qos: .userInitiated)
    private var observers: [NSObjectProtocol] = []

    /// The last collected windows, most recently used first.
    var items: [WindowItem] { Windows.sorted(list) }

    func start() {
        let ws = NSWorkspace.shared.notificationCenter
        let names = [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification]
        for name in names {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: OffSpaceWindows.didFind, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        refresh()
    }

    /// Collects again in the background; requests made meanwhile are folded into one more pass.
    func refresh() {
        guard AX.isTrusted else { return }
        if inFlight { pending = true; return }
        inFlight = true
        queue.async {
            let fresh = Windows.collect()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.list = fresh
                    self.inFlight = false
                    NotificationCenter.default.post(name: Self.didChange, object: nil)
                    if self.pending {
                        self.pending = false
                        self.refresh()
                    }
                }
            }
        }
    }
}
