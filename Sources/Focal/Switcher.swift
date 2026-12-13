import AppKit
import SwiftUI

// MARK: Model

struct SwitchItem: Identifiable {
    enum Kind {
        case window(WindowItem)
        case offSpace(NSRunningApplication)
        case noWindows(NSRunningApplication)
        case context(WindowContext)
        case layout(Layout, index: Int)
        case launch(URL)
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let icon: NSImage?
    let symbol: String?
    let badges: [String]
    /// Fixed preview image (demo renders); live windows use Thumbnails instead.
    var preview: NSImage? = nil
    /// Extra text the search matches but the UI doesn't show.
    var keywords = ""

    var searchable: String { "\(title) \(subtitle) \(keywords)" }

    var windowID: CGWindowID? {
        if case .window(let w) = kind { return w.id }
        return nil
    }
}

enum SwitcherStyle: String {
    case list, grid

    static var current: SwitcherStyle { SwitcherStyle(rawValue: UserDefaults.standard.string(forKey: Prefs.Key.switcherStyle) ?? "") ?? .list }

    var size: NSSize { self == .list ? NSSize(width: 680, height: 460) : NSSize(width: 980, height: 640) }
    /// Cards per row in the grid; arrow ↑/↓ moves by this much.
    static let gridColumns = 4
}

/// Which desktops the switcher shows.
enum SwitcherScope: Hashable {
    /// The desktops on screen right now (one per display), plus minimized windows.
    case here
    case all
    case space(UInt64)
}

struct ScopeChip: Identifiable {
    let scope: SwitcherScope
    let title: String
    let count: Int
    let isCurrent: Bool
    var id: SwitcherScope { scope }
}

@MainActor
final class SwitcherModel: ObservableObject {
    @Published var query = "" { didSet { refilter() } }
    @Published private(set) var visible: [SwitchItem] = []
    @Published var selection = 0
    @Published var focusToken = UUID()
    @Published private(set) var style = SwitcherStyle.current
    @Published private(set) var isDemo = false
    @Published private(set) var scope = SwitcherScope.here
    @Published private(set) var chips: [ScopeChip] = []
    let thumbnails = Thumbnails()
    private var currentSpaces: Set<UInt64> = []

    private var all: [SwitchItem] = []
    /// Apps that aren't running; offered only while searching, like Spotlight.
    private var installed: [InstalledApps.App] = []
    let contexts: ContextTracker
    let layouts: LayoutStore

    init(contexts: ContextTracker, layouts: LayoutStore) {
        self.contexts = contexts
        self.layouts = layouts
    }

    /// Opening the switcher: a fresh start (no search, default desktop) from the cached windows,
    /// shown at once, while the cache collects again in the background.
    func reload() {
        query = ""
        style = SwitcherStyle.current
        scope = Prefs.switcherShowsAllDesktops ? .all : .here
        rebuild(keepSelection: false)
        // Like ⌘Tab: the first row is what you are looking at, so start on the second one.
        selection = 0
        let frontPID = Perf.time("reload.frontmost") { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        if let first = visible.first, case .window(let w) = first.kind, w.pid == frontPID, visible.count > 1 {
            selection = 1
        }
        Perf.time("reload.focusToken") { focusToken = UUID() }
        WindowCache.shared.refresh()
    }

    /// Rebuilds the list from the cached windows, keeping the search, the desktop and, when asked,
    /// the selected row (used when a fresh window list arrives while the switcher is open).
    func rebuild(keepSelection: Bool, loadThumbnails: Bool = true) {
        let keep = keepSelection ? selected?.id : nil
        let here = Perf.time("rebuild.screensCurrent") { Screens.current }
        let windows = Perf.time("reload.cachedItems") { WindowCache.shared.items }
        let list = WindowCache.shared.list
        let spaces = Perf.time("reload.spacesAll") { Spaces.all() }
        currentSpaces = Set(spaces.filter(\.isCurrent).map(\.id))
        // A full-screen Space is named after the app filling it.
        var fullScreenApp: [UInt64: String] = [:]
        for w in windows { if let sp = w.spaceID, fullScreenApp[sp] == nil { fullScreenApp[sp] = w.info?.name } }
        func spaceName(_ id: UInt64) -> String? {
            spaces.first { $0.id == id }.map { Spaces.name(of: $0, in: spaces, fullScreenApp: fullScreenApp[id]) }
        }
        let fullScreenSpaces = Set(spaces.filter(\.isFullScreen).map(\.id))
        var items: [SwitchItem] = Perf.time("rebuild.windowRows") { windows.map { w in
            var badges: [String] = []
            let onOtherDesktop = w.spaceID.map { !currentSpaces.contains($0) } ?? false
            if w.isFullScreen || w.spaceID.map(fullScreenSpaces.contains) == true { badges.append(tr("full screen", "повний екран")) }
            if w.isMinimized { badges.append(tr("minimized", "згорнуте")) }
            else if onOtherDesktop, let sp = w.spaceID, let name = spaceName(sp), !fullScreenSpaces.contains(sp) { badges.append(name) }
            else if !w.isOnScreen { badges.append(w.isFullScreen ? tr("own Space", "окремий Space") : tr("other desktop", "інший робочий стіл")) }
            else if let s = Screens.screen(for: w.frame), s !== here { badges.append(s.localizedName) }
            else if Screens.screen(for: w.frame) == nil { badges.append(tr("off-screen", "за межами екрана")) }
            return SwitchItem(id: "w\(w.id)", kind: .window(w), title: w.title,
                              subtitle: w.info?.name ?? "", icon: w.info?.icon, symbol: nil, badges: badges,
                              keywords: w.info?.fileName ?? "")
        } }

        let now = Perf.time("reload.visibleWindows") { Windows.visibleWindowIDs().signature }
        for ctx in contexts.history.filter({ !$0.signature.isSubset(of: now) }).prefix(6) {
            items.append(SwitchItem(id: "c\(ctx.id)", kind: .context(ctx), title: ctx.label, subtitle: ctx.detail,
                                    icon: nil, symbol: "clock.arrow.circlepath", badges: [tr("previous set", "попередній набір")]))
        }
        for (i, layout) in layouts.layouts.enumerated() {
            items.append(SwitchItem(id: "l\(layout.id)", kind: .layout(layout, index: i), title: layout.name,
                                    subtitle: layout.windows.map(\.appName).joined(separator: " + "),
                                    icon: nil, symbol: "square.grid.2x2", badges: i < 9 ? ["⌃⌥\(i + 1)"] : []))
        }
        // The cache already looked at every desktop, so these apps really have no windows.
        for info in list.windowlessApps {
            items.append(SwitchItem(id: "a\(info.app.processIdentifier)", kind: .noWindows(info.app),
                                    title: info.name, subtitle: tr("no open windows", "немає відкритих вікон"),
                                    icon: info.icon, symbol: nil, badges: [tr("new window", "нове вікно")],
                                    keywords: info.fileName))
        }
        let running = list.runningBundleURLs
        installed = Perf.time("reload.installedApps") { InstalledApps.all().filter { !running.contains($0.url) } }
        if style == .grid && loadThumbnails { Perf.time("rebuild.thumbnails") {
            thumbnails.forget(except: Set(windows.map(\.id)))
            // On an update only capture windows that are new, so existing previews don't restart.
            thumbnails.load(keepSelection ? windows.map(\.id).filter { thumbnails.images[$0] == nil } : windows.map(\.id))
        } }
        all = items
        // One chip per desktop that has windows, in Mission Control order.
        let counts = Dictionary(grouping: windows.compactMap(\.spaceID), by: { $0 }).mapValues(\.count)
        let hereCount = windows.filter { $0.spaceID.map(currentSpaces.contains) ?? true }.count
        chips = Perf.time("rebuild.chips") { [ScopeChip(scope: .here, title: tr("This desktop", "Цей стіл"), count: hereCount, isCurrent: false),
                 ScopeChip(scope: .all, title: tr("All desktops", "Усі столи"), count: windows.count, isCurrent: false)]
            + spaces.filter { counts[$0.id] != nil }.map {
                ScopeChip(scope: .space($0.id), title: spaceName($0.id) ?? "?", count: counts[$0.id] ?? 0, isCurrent: $0.isCurrent)
            } }
        Perf.time("rebuild.refilter") { refilter() }
        if let keep, let i = visible.firstIndex(where: { $0.id == keep }) { selection = i }
    }

    /// Any window Focal knows, whatever desktop the switcher is showing.
    func item(windowID: CGWindowID) -> SwitchItem? { all.first { $0.windowID == windowID } }

    func setScope(_ s: SwitcherScope) {
        scope = s
        refilter()
    }

    /// ⌘← / ⌘→ step through the chips.
    func cycleScope(_ delta: Int) {
        guard !chips.isEmpty else { return }
        let i = chips.firstIndex { $0.scope == scope } ?? 0
        setScope(chips[(i + delta + chips.count) % chips.count].scope)
    }

    private func inScope(_ item: SwitchItem, searching: Bool) -> Bool {
        guard case .window(let w) = item.kind else {
            // Sets, layouts and apps without windows belong to no desktop.
            if case .space = scope { return false }
            return true
        }
        switch scope {
        case .all: return true
        // Searching from "this desktop" looks everywhere: the point is to find a window that's elsewhere.
        case .here: return searching || (w.spaceID.map(currentSpaces.contains) ?? true)
        case .space(let id): return w.spaceID == id
        }
    }

    private func refilter() {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = self.all.filter { inScope($0, searching: !q.isEmpty) }
        if q.isEmpty {
            visible = all
        } else {
            // On a tie an open window or running app wins over launching another one.
            let launchable = installed.compactMap { app in
                score(app.searchable, q).map { (app.item, $0 - 1) }
            }.sorted { $0.1 > $1.1 }.prefix(8)
            visible = (all.compactMap { item in score(item.searchable.lowercased(), q).map { (item, $0) } } + launchable)
                .enumerated()
                .sorted { ($0.element.1, -$0.offset) > ($1.element.1, -$1.offset) }
                .map(\.element.0)
        }
        selection = 0
    }

    /// Substring matches beat word-prefix matches beat loose subsequence matches.
    private func score(_ text: String, _ q: String) -> Int? {
        if let r = text.range(of: q) {
            let start = text.distance(from: text.startIndex, to: r.lowerBound)
            let wordStart = start == 0 || text[text.index(before: r.lowerBound)] == " "
            return 1000 + (wordStart ? 500 : 0) - start
        }
        var it = text.makeIterator()
        var gaps = 0
        for ch in q {
            var matched = false
            while let c = it.next() {
                if c == ch { matched = true; break }
                gaps += 1
            }
            if !matched { return nil }
        }
        return max(1, 500 - gaps)
    }

    /// Shows fixed items instead of live windows (README screenshots).
    func showDemo(_ items: [SwitchItem], style: SwitcherStyle, query: String = "", selection: Int = 0) {
        self.style = style
        isDemo = true
        all = items
        visible = items
        self.query = query
        if !query.isEmpty { visible = items }
        self.selection = selection
    }

    func move(_ delta: Int) {
        guard !visible.isEmpty else { return }
        if abs(delta) > 1 {
            // Grid rows: stop at the edges instead of wrapping into another column.
            let next = selection + delta
            if visible.indices.contains(next) { selection = next }
            return
        }
        selection = (selection + delta + visible.count) % visible.count
    }

    var selected: SwitchItem? { visible.indices.contains(selection) ? visible[selection] : nil }
}

// MARK: View

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel
    @ObservedObject var thumbs: Thumbnails
    var onActivate: (SwitchItem) -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 18))
                TextField(tr("Window, app or set…", "Вікно, застосунок або набір…"), text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($fieldFocused)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            if model.chips.count > 3 {
                ScopeBar(model: model).padding(.horizontal, 12).padding(.bottom, 10)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    if model.style == .grid {
                        if !Thumbnails.hasPermission && !model.isDemo {
                            HStack {
                                Image(systemName: "eye.slash")
                                Text(tr("Allow Focal to use Screen Recording to see what's in each window.", "Щоб бачити вміст вікон, дозволь Focal «Запис екрана»."))
                                Spacer()
                                Button(tr("Allow…", "Дозволити…")) { Thumbnails.requestPermission() }
                            }
                            .font(.system(size: 12)).padding(.horizontal, 14).padding(.top, 10)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(224), spacing: 12), count: SwitcherStyle.gridColumns), spacing: 12) {
                            ForEach(Array(model.visible.enumerated()), id: \.element.id) { i, item in
                                Card(item: item, image: item.preview ?? item.windowID.flatMap { thumbs.images[$0] }, selected: i == model.selection)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture { model.selection = i; onActivate(item) }
                            }
                        }
                        .padding(12)
                    } else {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(model.visible.enumerated()), id: \.element.id) { i, item in
                                Row(item: item, selected: i == model.selection)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture { model.selection = i; onActivate(item) }
                            }
                        }
                        .padding(6)
                    }
                }
                .onChange(of: model.selection) { _, new in
                    if model.visible.indices.contains(new) { proxy.scrollTo(model.visible[new].id) }
                }
            }
            if model.visible.isEmpty {
                Text(tr("Nothing found", "Нічого не знайдено")).foregroundStyle(.secondary).padding()
                Spacer()
            }
            Divider()
            Text(Prefs.bool(Prefs.Key.switcherBringsHere)
                 ? tr("↩ bring here   ⌥↩ open in place   ⌘← ⌘→ desktops   ⌘W close   esc", "↩ перенести сюди   ⌥↩ відкрити на місці   ⌘← ⌘→ столи   ⌘W закрити   esc")
                 : tr("↩ open in place   ⌥↩ bring here   ⌘← ⌘→ desktops   ⌘W close   esc", "↩ відкрити на місці   ⌥↩ перенести сюди   ⌘← ⌘→ столи   ⌘W закрити   esc"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .padding(.vertical, 7)
        }
        .frame(width: model.style.size.width, height: model.style.size.height)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .onChange(of: model.focusToken) { _, _ in fieldFocused = true }
        .onAppear { fieldFocused = true }
    }

    /// Desktop chips: This desktop · All desktops · Desktop 1 · Desktop 2 …
    struct ScopeBar: View {
        @ObservedObject var model: SwitcherModel

        var body: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(model.chips) { chip in
                        let on = chip.scope == model.scope
                        HStack(spacing: 5) {
                            if chip.isCurrent { Circle().fill(on ? Color.white : Color.accentColor).frame(width: 6, height: 6) }
                            Text(chip.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Text("\(chip.count)").font(.system(size: 11)).opacity(0.7)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .foregroundStyle(on ? .white : .primary)
                        .background(Capsule().fill(on ? Color.accentColor : Color.secondary.opacity(0.15)))
                        .contentShape(Capsule())
                        .onTapGesture { model.setScope(chip.scope) }
                    }
                }
            }
        }
    }

    /// A grid card: live preview of the window (or the app icon), title and badges.
    struct Card: View {
        let item: SwitchItem
        let image: NSImage?
        let selected: Bool

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.25))
                    if let image {
                        Image(nsImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 6)).padding(4)
                    } else if let icon = item.icon {
                        Image(nsImage: icon).resizable().frame(width: 64, height: 64).opacity(0.9)
                    } else {
                        Image(systemName: item.symbol ?? "macwindow").font(.system(size: 40)).foregroundStyle(Color.accentColor)
                    }
                    if image != nil, let icon = item.icon {
                        Image(nsImage: icon).resizable().frame(width: 30, height: 30)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(6)
                    }
                }
                .frame(width: 216, height: 136)
                HStack(spacing: 4) {
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 4) {
                    Text(item.subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if let b = item.badges.first {
                        Text(b).font(.system(size: 9.5, weight: .medium)).lineLimit(1)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.2)))
                    }
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 11).fill(selected ? Color.accentColor.opacity(0.25) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2.5))
            .help(item.title)
        }
    }

    struct Row: View {
        let item: SwitchItem
        let selected: Bool

        var body: some View {
            HStack(spacing: 12) {
                Group {
                    if let icon = item.icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: item.symbol ?? "macwindow").resizable().scaledToFit().padding(5)
                            .foregroundStyle(selected ? .white : .accentColor)
                    }
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    Text(item.subtitle).font(.system(size: 11.5)).lineLimit(1)
                        .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                }
                Spacer(minLength: 8)
                ForEach(item.badges, id: \.self) { b in
                    Text(b).font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(selected ? .white.opacity(0.22) : .secondary.opacity(0.15)))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .foregroundStyle(selected ? .white : .primary)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor : .clear))
        }
    }
}

// MARK: Panel

private final class SwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class SwitcherController: NSObject, NSWindowDelegate {
    let model: SwitcherModel
    private var panel: SwitcherPanel?
    private var keyMonitor: Any?
    private var flagsMonitors: [Any] = []
    /// Opened with ⌘Tab: letting go of ⌘ opens the selection, like the system switcher.
    private var commitOnCommandUp = false
    /// ⌘Tab pressed, panel not on screen yet: a quick tap switches without ever showing it.
    private var armed = false
    private var pendingPresent: DispatchWorkItem?
    /// How long ⌘ has to stay down before the panel appears; about what macOS waits.
    private let presentDelay = 0.12
    var onNeedsPermission: () -> Void = {}

    init(model: SwitcherModel) {
        self.model = model
        super.init()
        NotificationCenter.default.addObserver(forName: WindowCache.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cacheChanged() }
        }
    }

    var isShown: Bool { panel?.isVisible == true }

    /// A fresh window list arrived: update an open switcher without losing what the user typed or picked.
    private func cacheChanged() {
        if isShown || armed {
            model.rebuild(keepSelection: true)
        } else if !warmed, let panel {
            // First real list: lay the hidden panel out with it once, so the first ⌘Tab
            // doesn't do SwiftUI's first full layout (~60 ms) while you wait.
            warmed = true
            // No previews yet: they'd sit in memory until someone opens the switcher.
            model.rebuild(keepSelection: false, loadThumbnails: false)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
        }
    }
    private var warmed = false

    func toggle() { isShown ? hide() : show() }

    /// ⌘Tab / ⌘⇧Tab: the first press picks the previous window, further presses move the selection.
    /// The panel only appears if ⌘ is still held after a moment, like the system switcher.
    func cycle(backward: Bool) {
        if isShown || armed {
            model.move(backward ? -1 : 1)
            return
        }
        guard AX.isTrusted else { onNeedsPermission(); return }
        Perf.time("cycle.reload") { model.reload() }
        if backward { model.selection = max(0, model.visible.count - 1) }
        armed = true
        commitOnCommandUp = true
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if self?.armed == true { self?.present() } }
        }
        pendingPresent = work
        DispatchQueue.main.asyncAfter(deadline: .now() + presentDelay, execute: work)
        if flagsMonitors.isEmpty {
            let onFlags: (NSEvent) -> Void = { [weak self] e in
                MainActor.assumeIsolated { if !e.modifierFlags.contains(.command) { self?.commandReleased() } }
            }
            flagsMonitors = [
                NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { onFlags($0); return $0 },
                NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: onFlags),
            ].compactMap { $0 }
        }
        // A quick tap can let go of ⌘ before the hotkey even reached us.
        if !CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand) { commandReleased() }
    }

    private func commandReleased() {
        guard commitOnCommandUp, isShown || armed else { return }
        commitOnCommandUp = false
        if let s = model.selected { activate(s, flipPlacement: false) } else { hide() }
    }

    func show() {
        commitOnCommandUp = false
        guard AX.isTrusted else { onNeedsPermission(); return }
        Perf.time("show.reload") { model.reload() }
        present()
    }

    /// Builds the panel ahead of time, so the first ⌘Tab doesn't pay for creating it (~0.5 s).
    func prepare() {
        guard panel == nil else { return }
        let p = makePanel()
        panel = p
        p.setContentSize(model.style.size)
        p.contentView?.layoutSubtreeIfNeeded()
        p.displayIfNeeded()
    }

    /// Puts the already filled panel on screen.
    private func present() {
        armed = false
        pendingPresent?.cancel()
        pendingPresent = nil
        let panel = Perf.time("show.makePanel") { self.panel ?? makePanel() }
        self.panel = panel
        // Resizing relays the whole SwiftUI list out; only do it when the style changed the size.
        if panel.contentRect(forFrameRect: panel.frame).size != model.style.size {
            Perf.time("show.setSize") { panel.setContentSize(model.style.size) }
        }
        let screen = Screens.current.frame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - screen.height * 0.22 - size.height))
        Perf.time("show.orderFront") { panel.makeKeyAndOrderFront(nil) }
        if Perf.enabled { Perf.time("show.render") { panel.displayIfNeeded() } }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                MainActor.assumeIsolated { self?.handle(e) ?? e }
            }
        }
    }

    func hide() {
        armed = false
        pendingPresent?.cancel()
        pendingPresent = nil
        panel?.orderOut(nil)
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        flagsMonitors.forEach(NSEvent.removeMonitor)
        flagsMonitors = []
        commitOnCommandUp = false
    }

    func windowDidResignKey(_ notification: Notification) { hide() }

    private func makePanel() -> SwitcherPanel {
        let p = SwitcherPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                              styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.delegate = self
        let host = NSHostingView(rootView: SwitcherView(model: model, thumbs: model.thumbnails) { [weak self] item in
            self?.activate(item, flipPlacement: false)
        })
        // Focal sets the panel size; letting SwiftUI resize the window to its content made every
        // open undo that resize and lay the whole list out again (~20 ms).
        host.sizingOptions = []
        p.contentView = host
        return p
    }

    private func handle(_ e: NSEvent) -> NSEvent? {
        guard isShown, e.window === panel else { return e }
        let cmd = e.modifierFlags.contains(.command)
        switch Int(e.keyCode) {
        case 125: model.move(model.style == .grid ? SwitcherStyle.gridColumns : 1)   // ↓
        case 126: model.move(model.style == .grid ? -SwitcherStyle.gridColumns : -1) // ↑
        case 123 where cmd: model.cycleScope(-1)                // ⌘← previous desktop
        case 124 where cmd: model.cycleScope(1)                 // ⌘→ next desktop
        case 123 where model.style == .grid: model.move(-1)     // ←
        case 124 where model.style == .grid: model.move(1)      // →
        case 48: model.move(e.modifierFlags.contains(.shift) ? -1 : 1) // tab
        case 36, 76: if let s = model.selected { activate(s, flipPlacement: cmd) } // return
        case 53: hide()                                          // esc
        case 13 where cmd: closeSelected()                       // ⌘W
        case 46 where cmd: minimizeSelected()                    // ⌘M
        default: return e
        }
        return nil
    }

    /// Picks a window as if chosen in the switcher (`focal://pick`); `flip` stands in for holding ⌥.
    func pick(windowID: CGWindowID, flip: Bool) {
        model.reload()
        guard let item = model.item(windowID: windowID) else { NSSound.beep(); return }
        activate(item, flipPlacement: flip)
    }

    /// `flipPlacement` (⌘↩) or holding ⌥ while picking does the opposite of the
    /// "bring to my display" setting, just this once.
    private func activate(_ item: SwitchItem, flipPlacement: Bool) {
        hide()
        let flip = flipPlacement || NSEvent.modifierFlags.contains(.option)
        let bringHere = Prefs.bool(Prefs.Key.switcherBringsHere) != flip
        Task { @MainActor in
            switch item.kind {
            case .window(let w):
                if bringHere, let el = w.element {
                    await Actions.bringHere(el, pid: w.pid, moveToCurrentDisplay: true)
                } else if let el = w.element, w.isOnScreen || w.isMinimized {
                    // Marked busy so auto-summon doesn't drag the window over anyway.
                    Actions.beginBusy()
                    Actions.raise(el, pid: w.pid)
                    Actions.endBusy()
                } else {
                    // On another desktop (or invisible to Accessibility): go to it there.
                    await Actions.focusByID(w.id, pid: w.pid)
                }
            case .offSpace(let app):
                await Actions.summon(app)
            case .noWindows(let app):
                await Actions.reopenHere(app, moveToCurrentDisplay: bringHere)
            case .launch(let url):
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            case .context(let ctx):
                await model.contexts.restore(ctx)
            case .layout(let layout, _):
                await model.layouts.restore(layout)
            }
        }
    }

    private func closeSelected() {
        guard let s = model.selected, case .window(let w) = s.kind else { NSSound.beep(); return }
        guard let el = w.element else { NSSound.beep(); return }
        if let btn = AX.element(el, kAXCloseButtonAttribute) { AX.perform(btn, kAXPressAction) }
        refreshSoon()
    }

    private func minimizeSelected() {
        guard let s = model.selected, case .window(let w) = s.kind else { NSSound.beep(); return }
        guard let el = w.element else { NSSound.beep(); return }
        AX.set(el, kAXMinimizedAttribute, kCFBooleanTrue)
        refreshSoon()
    }

    private func refreshSoon() {
        let keep = model.selection
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard isShown else { return }
            model.reload()
            model.selection = min(keep, max(0, model.visible.count - 1))
        }
    }
}
