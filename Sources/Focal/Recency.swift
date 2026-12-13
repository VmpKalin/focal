import AppKit

/// Remembers when each window was last the focused one, so the switcher can list windows in
/// most-recently-used order like ⌘Tab / Alt+Tab. Screen stacking order alone is not enough:
/// a window in full screen or on another desktop has no place in it and would sink to the end.
///
/// Driven by notifications rather than polling: app switches come from NSWorkspace, and window
/// changes inside the frontmost app (⌘`, clicking another Chrome window) from an Accessibility
/// observer on that one app. Nothing runs while you aren't switching.
@MainActor
final class Recency {
    static let shared = Recency()

    private(set) var lastFocused: [CGWindowID: Date] = [:]
    private var current: CGWindowID?
    private var activation: NSObjectProtocol?
    private var axObserver: AXObserver?
    private var observedPID: pid_t?
    /// Talking to an app over Accessibility can take up to the 1 s timeout when it's busy, so it
    /// never happens on the main thread.
    private let queue = DispatchQueue(label: "focal.recency", qos: .utility)
    /// Event counts for `focal://dump`.
    var trace: [String: Int] = [:]

    func start() {
        guard activation == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appActivated(app) }
        }
        appActivated(NSWorkspace.shared.frontmostApplication)
    }

    private func appActivated(_ app: NSRunningApplication?) {
        trace["activated", default: 0] += 1
        guard AX.isTrusted, let app, app.processIdentifier != Windows.ownPID else { trace["skipped", default: 0] += 1; return }
        let pid = app.processIdentifier
        observeFocusChanges(of: pid)
        askFocusedWindow(of: pid, attempt: 0)
    }

    /// Right after an app comes forward (or launches) it may have no focused window yet: ask again shortly.
    private func askFocusedWindow(of pid: pid_t, attempt: Int) {
        queue.async {
            let id = AX.element(AX.app(pid), kAXFocusedWindowAttribute).flatMap(AX.windowID)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.trace[id == nil ? "queryNil" : "queryOK", default: 0] += 1
                    if let id {
                        self.note(id)
                    } else if attempt < 4, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            MainActor.assumeIsolated { self.askFocusedWindow(of: pid, attempt: attempt + 1) }
                        }
                    }
                }
            }
        }
    }

    /// Follows focused-window changes in the frontmost app only; the previous app's observer goes.
    private func observeFocusChanges(of pid: pid_t) {
        guard pid != observedPID else { return }
        if let old = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
        }
        axObserver = nil
        observedPID = pid
        subscribe(pid, attempt: 0)
    }

    /// A just-launched app's Accessibility interface isn't ready at once, so subscribing is retried.
    private func subscribe(_ pid: pid_t, attempt: Int) {
        queue.async {
            var created: AXObserver?
            let callback: AXObserverCallback = { _, element, _, _ in
                MainActor.assumeIsolated { Recency.shared.trace["axCallback", default: 0] += 1 }
                // The element is the newly focused window.
                guard let id = AX.windowID(element) else { return }
                MainActor.assumeIsolated {
                    Recency.shared.trace["axNotification", default: 0] += 1
                    Recency.shared.note(id)
                }
            }
            var ok = false
            if AXObserverCreate(pid, callback, &created) == .success, let obs = created {
                ok = AXObserverAddNotification(obs, AX.app(pid), kAXFocusedWindowChangedNotification as CFString, nil) == .success
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Another app may have come forward while this one was being set up.
                    guard self.observedPID == pid else { return }
                    if ok, let obs = created {
                        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
                        self.axObserver = obs
                        self.trace["observing", default: 0] += 1
                    } else if attempt < 4 {
                        self.trace["subscribeRetry", default: 0] += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            MainActor.assumeIsolated { self.subscribe(pid, attempt: attempt + 1) }
                        }
                    }
                }
            }
        }
    }

    private func note(_ id: CGWindowID) {
        guard id != current else { return }
        current = id
        lastFocused[id] = Date()
        if lastFocused.count > 500 {
            // Forget the oldest half; closed windows never come back with the same id.
            let keep = lastFocused.sorted { $0.value > $1.value }.prefix(250)
            lastFocused = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }
}
