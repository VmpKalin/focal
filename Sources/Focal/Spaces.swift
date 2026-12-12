import AppKit

/// macOS desktops (Spaces) as the WindowServer sees them.
///
/// Accessibility only reports windows on the Spaces currently shown, and some apps (Electron ones in
/// particular) never expose windows on other Spaces through it at all. The WindowServer knows every
/// window's Space, so desktops and their windows come from its private SkyLight API, the same calls
/// yabai and AltTab use. Symbols are looked up at runtime: if Apple removes one, Focal just has no
/// desktop information instead of crashing.
enum Spaces {
    struct Space: Hashable, Identifiable {
        let id: UInt64
        let displayUUID: String
        /// 1-based among the regular desktops of its display; 0 for a full-screen Space.
        let number: Int
        let isFullScreen: Bool
        let isCurrent: Bool
    }

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias SetFrontProcess = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias PostEventRecord = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias IsOrderedIn = @convention(c) (Int32, CGWindowID, UnsafeMutablePointer<UInt8>) -> Int32
    private typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let hiServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY)

    private static func load<T>(_ handle: UnsafeMutableRawPointer?, _ names: [String], as _: T.Type) -> T? {
        guard let handle else { return nil }
        for name in names { if let p = dlsym(handle, name) { return unsafeBitCast(p, to: T.self) } }
        return nil
    }

    private static let mainConnection = load(skyLight, ["SLSMainConnectionID", "CGSMainConnectionID"], as: MainConnection.self)
    private static let copyDisplaySpaces = load(skyLight, ["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"], as: CopyManagedDisplaySpaces.self)
    private static let copySpacesForWindows = load(skyLight, ["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], as: CopySpacesForWindows.self)
    private static let setFrontProcess = load(skyLight, ["_SLPSSetFrontProcessWithOptions"], as: SetFrontProcess.self)
    private static let postEventRecord = load(skyLight, ["SLPSPostEventRecordTo"], as: PostEventRecord.self)
    private static let isOrderedIn = load(skyLight, ["SLSWindowIsOrderedIn", "CGSWindowIsOrderedIn"], as: IsOrderedIn.self)
    private static let getProcessForPID = load(hiServices, ["GetProcessForPID"], as: GetProcessForPID.self)

    static var isAvailable: Bool { mainConnection != nil && copyDisplaySpaces != nil && copySpacesForWindows != nil }

    /// Every Space, display by display, in Mission Control order.
    static func all() -> [Space] {
        guard let conn = mainConnection?(), let raw = copyDisplaySpaces?(conn)?.takeRetainedValue(),
              let displays = raw as? [[String: Any]] else { return [] }
        var result: [Space] = []
        for d in displays {
            let uuid = d["Display Identifier"] as? String ?? ""
            let current = (d["Current Space"] as? [String: Any])?["id64"] as? UInt64
            var number = 0
            for s in d["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = s["id64"] as? UInt64 else { continue }
                // type 0 is a desktop, 4 a full-screen app; others are system Spaces.
                let type = s["type"] as? Int ?? 0
                guard type == 0 || type == 4 else { continue }
                if type == 0 { number += 1 }
                result.append(Space(id: id, displayUUID: uuid, number: type == 0 ? number : 0,
                                    isFullScreen: type == 4, isCurrent: id == current))
            }
        }
        return result
    }

    /// The Space each window is on. Minimized and hidden windows are on none and are left out.
    static func spaceIDs(for windows: [CGWindowID]) -> [CGWindowID: UInt64] {
        guard let conn = mainConnection?(), let copy = copySpacesForWindows else { return [:] }
        var result: [CGWindowID: UInt64] = [:]
        for id in windows {
            // 0x7: current, other and full-screen Spaces.
            guard let raw = copy(conn, 0x7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue(),
                  let first = (raw as? [NSNumber])?.first else { continue }
            result[id] = first.uint64Value
        }
        return result
    }

    /// False for a window that is assigned to a desktop but not shown on it (a closed-but-kept
    /// window, a hidden helper). On another desktop such a window looks like any other one:
    /// none of them are on screen. Unknown (no API) counts as shown.
    static func isShown(_ windowID: CGWindowID) -> Bool {
        guard let f = isOrderedIn, let conn = mainConnection?() else { return true }
        var value: UInt8 = 1
        return f(conn, windowID, &value) != 0 || value != 0
    }

    /// Brings a window to the front by its WindowServer id, which also switches to its Space.
    /// Works for windows Accessibility can't see. Same event sequence AltTab uses.
    /// Steps to a Space with the "Move left/right a space" shortcuts (⌃← / ⌃→, on by default), the
    /// only public way to change desktops. Returns once the WindowServer reports the switch.
    @MainActor
    static func switchTo(_ target: UInt64) async -> Bool {
        let spaces = all()
        guard let t = spaces.first(where: { $0.id == target }) else { lastFocusTrace = "space gone"; return false }
        let onDisplay = spaces.filter { $0.displayUUID == t.displayUUID }
        guard let from = onDisplay.firstIndex(where: \.isCurrent), let to = onDisplay.firstIndex(where: { $0.id == target }) else { return false }
        if from == to { return true }
        // The shortcut acts on the display under the pointer, so it has to be on the target one.
        if let screen = screen(uuid: t.displayUUID), Screens.current !== screen {
            let f = Screens.fullFrame(screen)
            CGWarpMouseCursorPosition(CGPoint(x: f.midX, y: f.midY))
        }
        let key: CGKeyCode = to > from ? 124 : 123 // → / ←
        let src = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<abs(to - from) {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
                e?.flags = [.maskControl, .maskSecondaryFn]
                e?.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        for _ in 0..<40 {
            if all().first(where: { $0.id == target })?.isCurrent == true { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        lastFocusTrace = "switch to \(target) timed out"
        return false
    }

    /// What the last `focus` call did, for `focal://dump`.
    static var lastFocusTrace = ""

    @discardableResult
    static func focus(windowID: CGWindowID, pid: pid_t) -> Bool {
        guard let getPSN = getProcessForPID, let setFront = setFrontProcess, let post = postEventRecord else {
            lastFocusTrace = "symbols missing"; return false
        }
        var psn = ProcessSerialNumber()
        let st = getPSN(pid, &psn)
        guard st == noErr else { lastFocusTrace = "GetProcessForPID \(st)"; return false }
        let fr = setFront(&psn, windowID, 0x200) // kCPSUserGenerated
        lastFocusTrace = "psn \(psn.highLongOfPSN)/\(psn.lowLongOfPSN) setFront \(fr.rawValue)"
        // Synthetic "make key window" event records for that window.
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        withUnsafeBytes(of: windowID.littleEndian) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
        for i in 0x20..<0x30 { bytes[i] = 0xff }
        bytes[0x08] = 0x01
        let p1 = post(&psn, &bytes)
        bytes[0x08] = 0x02
        let p2 = post(&psn, &bytes)
        lastFocusTrace += " post \(p1.rawValue)/\(p2.rawValue)"
        return true
    }

    /// The app's name for a full-screen Space; otherwise "Desktop 3". With several displays the
    /// display is named too, so two "Desktop 1"s can't be confused: a display with a single desktop
    /// is just its name ("U28"), one with several is "Desktop 3 · Built-in".
    static func name(of space: Space, in spaces: [Space], fullScreenApp: String?) -> String {
        if space.isFullScreen { return fullScreenApp.map { "⤢ \($0)" } ?? tr("Full screen", "Повний екран") }
        let desktop = tr("Desktop \(space.number)", "Стіл \(space.number)")
        let byDisplay = Dictionary(grouping: spaces.filter { !$0.isFullScreen }, by: \.displayUUID)
        guard byDisplay.count > 1, let screen = screen(uuid: space.displayUUID) else { return desktop }
        let display = shortName(screen)
        return (byDisplay[space.displayUUID]?.count ?? 0) > 1 ? "\(desktop) · \(display)" : display
    }

    /// "Built-in Retina Display" → "Built-in"; external names are kept.
    private static func shortName(_ s: NSScreen) -> String {
        let n = s.localizedName
        return n.hasPrefix("Built-in") ? tr("Built-in", "Вбудований") : n
    }

    static func screen(uuid: String) -> NSScreen? {
        NSScreen.screens.first { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let u = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return false }
            return (CFUUIDCreateString(nil, u) as String?) == uuid
        }
    }
}
