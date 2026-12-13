import AppKit

/// A window as reported by the window server.
struct CGWin {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let isOnScreen: Bool
    /// Window title; the WindowServer only reveals it with the Screen Recording permission.
    var name: String? = nil
}

/// A window snapshot that can be persisted (contexts, layouts).
struct WindowSnapshot: Codable, Hashable {
    var windowID: CGWindowID
    var pid: pid_t
    var bundleID: String?
    var appName: String
    var title: String
    var frame: CGRect
}

/// What the switcher shows about an app, read in the background. After a pause macOS answers these
/// from LaunchServices again, which cost ~25 ms on the main thread at the moment ⌘Tab opened.
struct AppInfo {
    let app: NSRunningApplication
    let name: String
    let icon: NSImage?
    /// The bundle's file name ("Visual Studio Code"), searchable as well as the display name.
    let fileName: String

    init(_ app: NSRunningApplication) {
        self.app = app
        name = app.localizedName ?? "?"
        icon = app.icon
        fileName = app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
    }
}

/// A window the switcher can show.
struct WindowItem {
    let id: CGWindowID
    let pid: pid_t
    let app: NSRunningApplication
    let title: String
    let frame: CGRect
    let isMinimized: Bool
    let isOnScreen: Bool
    let isFullScreen: Bool
    /// nil for a window on another Space that Accessibility can't see (Electron apps do this);
    /// such a window is switched to by its id instead (Spaces.focus).
    let element: AXUIElement?
    /// The desktop the window is on; nil when minimized or unknown.
    var spaceID: UInt64? = nil
    var info: AppInfo? = nil
}

enum Windows {
    static let ownPID = ProcessInfo.processInfo.processIdentifier

    static func regularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isTerminated
        }
    }

    /// Apps whose windows the switcher lists: regular apps, plus menu-bar ("accessory") apps that
    /// currently own a real window — Docker Desktop, for example, registers as an accessory app.
    /// System UI agents (AutoFill, Control Centre, input helpers...) are left out.
    static func windowOwningApps(_ big: [pid_t: [CGWin]]) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != ownPID, !app.isTerminated else { return false }
            switch app.activationPolicy {
            case .regular: return true
            case .accessory: return !(app.bundleIdentifier ?? "").hasPrefix("com.apple.") && big[app.processIdentifier] != nil
            default: return false
            }
        }
    }

    /// Normal (layer 0) windows, front to back.
    static func cgWindows(onScreenOnly: Bool) -> [CGWin] {
        let opts: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let id = d[kCGWindowNumber as String] as? CGWindowID,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  (d[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = d[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: b as CFDictionary),
                  frame.width >= 120, frame.height >= 80 else { return nil }
            return CGWin(id: id, pid: pid, frame: frame, isOnScreen: d[kCGWindowIsOnscreen as String] as? Bool ?? false,
                         name: d[kCGWindowName as String] as? String)
        }
    }

    /// Windows the user can actually see right now (not hidden behind others), front to back.
    static func visibleWindowIDs(minVisibleFraction: CGFloat = 0.2) -> [CGWin] {
        let screens = NSScreen.screens.map(Screens.fullFrame)
        var covered: [CGRect] = []
        var result: [CGWin] = []
        for w in cgWindows(onScreenOnly: true) {
            let step = max(16, min(w.frame.width, w.frame.height) / 12)
            var total = 0, visible = 0
            var y = w.frame.minY + step / 2
            while y < w.frame.maxY {
                var x = w.frame.minX + step / 2
                while x < w.frame.maxX {
                    let p = CGPoint(x: x, y: y)
                    if screens.contains(where: { $0.contains(p) }) {
                        total += 1
                        if !covered.contains(where: { $0.contains(p) }) { visible += 1 }
                    }
                    x += step
                }
                y += step
            }
            if total > 0, CGFloat(visible) / CGFloat(total) >= minVisibleFraction { result.append(w) }
            covered.append(w.frame)
        }
        return result
    }

    /// All switchable windows on every Space, ordered by recency.
    ///
    /// kAXWindows only reports windows on the Spaces currently shown, so windows on other desktops
    /// and in full screen (which is its own Space) are invisible to it, exactly like in App Exposé.
    /// For apps where the window server knows more windows than AX reports, the remaining ones come
    /// from OffSpaceWindows, which looks for them in the background (the switcher refreshes when it
    /// finds some).
    /// What `collect()` found, plus the stacking order that recency sorting falls back to.
    struct WindowList {
        var items: [WindowItem] = []
        var zOrder: [CGWindowID: Int] = [:]
        /// Running apps with no window at all (the switcher offers "new window" for them).
        var windowlessApps: [AppInfo] = []
        var runningBundleURLs: Set<URL> = []
    }

    /// Collects and sorts in one go, on the calling (main) thread. The switcher uses WindowCache instead.
    static func items() -> [WindowItem] {
        MainActor.assumeIsolated { sorted(collect()) }
    }

    /// Every switchable window, unsorted. Safe off the main thread: it talks to the WindowServer and to
    /// each app over Accessibility, which is what can take long when an app is busy.
    static func collect() -> WindowList {
        let zOrder = Perf.time("items.cgOnScreen") { Dictionary(cgWindows(onScreenOnly: true).enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a }) }
        let bigByPID = Perf.time("items.cgAll") { Dictionary(grouping: cgWindows(onScreenOnly: false).filter { $0.frame.width >= 250 && $0.frame.height >= 200 }, by: \.pid) }
        var items: [WindowItem] = []
        Perf.time("items.axPerApp") {
        for app in windowOwningApps(bigByPID) {
            var els = AX.windows(app.processIdentifier)
            let known = Set(els.compactMap(AX.windowID))
            let missing = Set((bigByPID[app.processIdentifier] ?? []).map(\.id)).subtracting(known)
            if !missing.isEmpty {
                els += OffSpaceWindows.shared.windows(pid: app.processIdentifier, missing: missing)
            }
            for el in els {
                guard let id = AX.windowID(el) else { continue }
                let title = AX.string(el, kAXTitleAttribute) ?? ""
                items.append(WindowItem(
                    id: id, pid: app.processIdentifier, app: app,
                    title: title.isEmpty ? (app.localizedName ?? "") : title,
                    frame: AX.frame(el) ?? .zero,
                    isMinimized: AX.bool(el, kAXMinimizedAttribute) ?? false,
                    isOnScreen: zOrder[id] != nil, isFullScreen: AX.bool(el, "AXFullScreen") ?? false, element: el))
            }
        }
        }
        // Windows on other desktops that Accessibility never reported: the WindowServer still knows
        // them and their desktop. A window with no desktop is minimized or a hidden helper, so skip it.
        let spaceOf = Perf.time("items.spaceIDs") { Spaces.spaceIDs(for: bigByPID.values.flatMap { $0.map(\.id) }) }
        let currentSpaces = Set(Spaces.all().filter(\.isCurrent).map(\.id))
        let listed = Set(items.map(\.id))
        let apps = Dictionary(windowOwningApps(bigByPID).map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        for (pid, wins) in bigByPID {
            guard let app = apps[pid] else { continue }
            for w in wins where !listed.contains(w.id) {
                // No desktop: minimized or a hidden helper. On a desktop that's showing but not drawn:
                // hidden (a closed-but-kept settings window, for example).
                guard let sp = spaceOf[w.id], !(currentSpaces.contains(sp) && !w.isOnScreen), Spaces.isShown(w.id) else { continue }
                let title = w.name ?? ""
                items.append(WindowItem(id: w.id, pid: pid, app: app, title: title.isEmpty ? (app.localizedName ?? "") : title,
                                        frame: w.frame, isMinimized: false, isOnScreen: w.isOnScreen,
                                        isFullScreen: false, element: nil))
            }
        }
        var infos: [pid_t: AppInfo] = [:]
        func info(_ app: NSRunningApplication) -> AppInfo {
            if let i = infos[app.processIdentifier] { return i }
            let i = AppInfo(app)
            infos[app.processIdentifier] = i
            return i
        }
        items = items.map { var i = $0; i.spaceID = spaceOf[i.id]; i.info = info(i.app); return i }
        let running = NSWorkspace.shared.runningApplications
        OffSpaceWindows.shared.forget(exceptRunning: Set(running.map(\.processIdentifier)))
        let withWindows = Set(items.map(\.pid))
        return WindowList(items: items, zOrder: zOrder,
                          windowlessApps: regularApps().filter { !withWindows.contains($0.processIdentifier) }.map(info),
                          runningBundleURLs: Set(running.compactMap { $0.bundleURL?.standardizedFileURL }))
    }

    @MainActor
    static func sorted(_ list: WindowList) -> [WindowItem] {
        let zOrder = list.zOrder
        // Most recently focused first (like ⌘Tab); windows Focal has not seen focused yet follow
        // in screen stacking order, minimized ones last.
        let used = Recency.shared.lastFocused
        func key(_ w: WindowItem) -> (Int, Double, Int, Int) {
            if let t = used[w.id] { return (0, -t.timeIntervalSinceReferenceDate, 0, 0) }
            return (1, 0, w.isMinimized ? 1 : 0, zOrder[w.id] ?? Int.max)
        }
        return list.items.sorted { key($0) < key($1) }
    }

    /// Big windows of `pid` that the window server knows about but that are not on a visible Space.
    static func offSpaceWindows(_ pid: pid_t) -> [CGWin] {
        cgWindows(onScreenOnly: false).filter { $0.pid == pid && !$0.isOnScreen && $0.frame.width >= 250 && $0.frame.height >= 200 }
    }

    static func snapshot(_ wins: [CGWin]) -> [WindowSnapshot] {
        var axByPID: [pid_t: [AXUIElement]] = [:]
        return wins.compactMap { w in
            let els = axByPID[w.pid] ?? AX.windows(w.pid)
            axByPID[w.pid] = els
            guard let el = els.first(where: { AX.windowID($0) == w.id }),
                  let app = NSRunningApplication(processIdentifier: w.pid) else { return nil }
            return WindowSnapshot(windowID: w.id, pid: w.pid, bundleID: app.bundleIdentifier,
                                  appName: app.localizedName ?? "?", title: AX.string(el, kAXTitleAttribute) ?? "",
                                  frame: w.frame)
        }
    }
}
