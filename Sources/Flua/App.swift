import SwiftUI
import AppKit
import Combine
import Sparkle

@MainActor private final class SparkleUpdateManager: ObservableObject {
    static private(set) var shared: SparkleUpdateManager?

    @Published private(set) var canCheck = false
    @Published private(set) var checksAutomatically = false
    @Published private(set) var installsAutomatically = false

    private let controller: SPUStandardUpdaterController
    var updater: SPUUpdater { controller.updater }

    private init() {
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$checksAutomatically)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$installsAutomatically)
    }

    static func startIfEligible(arguments: [String]) {
        guard !LibraryPaths.isVerification(arguments: arguments) else { return }
        shared = SparkleUpdateManager()
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }
}

private struct CheckForUpdatesButton: View {
    @ObservedObject var updates: SparkleUpdateManager

    var body: some View {
        Button("Check for Updates…", action: updates.checkForUpdates)
            .disabled(!updates.canCheck)
    }
}

private struct UpdateSettings: View {
    @ObservedObject var updates: SparkleUpdateManager
    let tint: Color?

    var body: some View {
        let checkLabel = "Check for updates automatically"
        let installLabel = "Download and install updates automatically"
        CheckForUpdatesButton(updates: updates)
        Toggle(checkLabel, isOn: Binding(
            get: { updates.checksAutomatically },
            set: { updates.updater.automaticallyChecksForUpdates = $0 }
        ))
        .accessibilityLabel(Text(checkLabel))
        .tint(tint)
        Toggle(installLabel, isOn: Binding(
            get: { updates.installsAutomatically },
            set: { updates.updater.automaticallyDownloadsUpdates = $0 }
        ))
        .accessibilityLabel(Text(installLabel))
        .disabled(!updates.checksAutomatically)
        .tint(tint)
    }
}

@MainActor final class ViewState: ObservableObject {
    @Published var playlistPicker: String?
    @Published var pickerSelected = Set<String>()
    @Published var pickerQuery = ""
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var isFullScreen = false
    @Published var transportHeight: CGFloat = 0
    @Published var opensBatterySettings = false
    @Published var creatingPlaylist = false
    @Published var playlistName = ""
    @Published var deleting: Wallpaper?
    @Published var dragOver = false
    @Published var draftTitle = ""
    @Published var draftTags = ""
    @Published var draftCategory = ""
    @Published var blockedTagDraft = ""
    @Published var confirmingNativeRemoval = false

    struct FullscreenChrome {
        weak var window: NSWindow?
        let separator: NSTitlebarSeparatorStyle
        let transparent: Bool
        let background: NSColor
    }
    struct FullscreenDecoration {
        weak var view: NSView?
        let alpha: CGFloat
        let hidden: Bool
    }
    var fullscreenChrome: [FullscreenChrome] = []
    var fullscreenDecorations: [FullscreenDecoration] = []

    func restoreFullscreenChrome() {
        for style in fullscreenChrome {
            style.window?.titlebarSeparatorStyle = style.separator
            style.window?.titlebarAppearsTransparent = style.transparent
            style.window?.backgroundColor = style.background
        }
        for decoration in fullscreenDecorations {
            decoration.view?.alphaValue = decoration.alpha
            decoration.view?.isHidden = decoration.hidden
        }
        fullscreenChrome.removeAll()
        fullscreenDecorations.removeAll()
    }

    @MainActor func fullscreenColumns(in window: NSWindow) -> [(CGFloat, CGFloat)] {
        var columnEdges: Set<CGFloat> = [0, window.frame.width]
        if let content = window.contentView {
            func collectColumns(_ view: NSView) {
                if let split = view as? NSSplitView, split.isVertical {
                    for pane in split.arrangedSubviews where !pane.isHiddenOrHasHiddenAncestor {
                        let frame = pane.convert(pane.bounds, to: content)
                        for edge in [frame.minX, frame.maxX] where edge >= 0 && edge <= content.bounds.width {
                            columnEdges.insert(edge)
                        }
                    }
                }
                view.subviews.forEach(collectColumns)
            }
            collectColumns(content)
        }
        // Split content can underlap adjacent panes, so use its edges to recover the columns.
        let edges = columnEdges.sorted()
        return Array(zip(edges, edges.dropFirst()))
    }

    @MainActor func hideFullscreenDecorations(_ view: NSView, in root: NSView, bottom: CGFloat,
                                              height: CGFloat, columns: [(CGFloat, CGFloat)]) {
        func containsMaterial(_ view: NSView) -> Bool {
            view is NSVisualEffectView || view.subviews.contains(where: containsMaterial)
        }
        func containsControl(_ view: NSView) -> Bool {
            view is NSControl || view.accessibilityRole() == .toolbar || view.subviews.contains(where: containsControl)
        }
        let frame = view.convert(view.bounds, to: root)
        let atBottom = root.isFlipped ? abs(frame.maxY - bottom) < 1 : abs(frame.minY - bottom) < 1
        let baseline = !(view is NSControl) && view.subviews.isEmpty
            && frame.height > 0 && frame.height <= 1
        let sidebarGlass = !(view is NSControl) && view.subviews.contains {
            ($0 as? NSGlassEffectView).map { $0.contentView == nil } == true
        } && abs(frame.height - height) < 1
            && abs(frame.minX - root.bounds.minX) < 1 && frame.width < root.bounds.width / 2
        let columnBackdrop = abs(frame.height - height) < 1 && columns.contains {
            abs($0.0 - frame.minX) < 1 && abs($0.1 - frame.maxX) < 1
        } && containsMaterial(view) && !containsControl(view)
        let backdrop = sidebarGlass || columnBackdrop
        // Remove decorative titlebar materials and baselines without touching controls.
        if frame.width > 1, atBottom, baseline || backdrop,
           backdrop ? !view.isHidden : view.alphaValue > 0 {
            if !fullscreenDecorations.contains(where: { $0.view === view }) {
                fullscreenDecorations.append(.init(view: view, alpha: view.alphaValue, hidden: view.isHidden))
            }
            if backdrop { view.isHidden = true }
            else { view.alphaValue = 0 }
        }
        view.subviews.forEach {
            hideFullscreenDecorations($0, in: root, bottom: bottom, height: height, columns: columns)
        }
    }
}


private struct LibraryCommandActions {
    let find: () -> Void
    let createPlaylist: () -> Void
}

private struct LibraryCommandActionsKey: FocusedValueKey {
    typealias Value = LibraryCommandActions
}

extension FocusedValues {
    fileprivate var libraryCommands: LibraryCommandActions? {
        get { self[LibraryCommandActionsKey.self] }
        set { self[LibraryCommandActionsKey.self] = newValue }
    }
}


extension Library {
    func navigate(to section: String) {
        if self.section == "settings" || section == "settings" {
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .default) {
                self.section = section
            }
        } else {
            self.section = section
        }
    }

    func applyTheme() {
        NSApp.appearance = switch state.theme {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: nil
        }
    }

    var accent: Color { accentOverride ?? AppAccent.system.color }
    // Apply only to accent controls; a container tint also restyles neutral buttons.
    var accentOverride: Color? {
        let choice = AppAccent(rawValue: state.accentColor ?? "") ?? .system
        return choice == .system ? nil : choice.color
    }
}

private struct FrostedSurface<S: Shape>: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let clear: Bool
    let solid: Bool

    func body(content: Content) -> some View {
        content
            .background {
                let background = Group {
                    if reduceTransparency || solid {
                        shape.fill(Color(nsColor: .windowBackgroundColor))
                    } else if clear {
                        shape.fill(scheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.35))
                    } else {
                        shape.fill(.ultraThinMaterial)
                            .overlay {
                                shape.fill(scheme == .dark ? Color.black.opacity(0.2) : Color.white.opacity(0.3))
                            }
                    }
                }
                // Shadow the shape without flattening the scrolling control subtree.
                if clear || solid {
                    background
                } else {
                    background.shadow(color: .black.opacity(scheme == .dark ? 0.16 : 0.06), radius: 12, y: 4)
                }
            }
            .overlay {
                shape.stroke(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.24 : 0.7), .white.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

struct FluaGlassButtonStyle: PrimitiveButtonStyle {
    var prominent = false
    var clear = false
    var solid = false

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(GlassPressEffect(prominent: prominent, clear: clear, solid: solid))
    }
}

private struct GlassPressEffect: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var prominent = false
    var clear = false
    var solid = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .fluaGlass(clear: clear, solid: solid, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                if prominent {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(.tint.opacity(0.16))
                        .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.tint.opacity(0.4), lineWidth: 1) }
                        .allowsHitTesting(false)
                }
            }
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct FluaGlassTextFieldStyle: @MainActor TextFieldStyle {
    @MainActor func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain).multilineTextAlignment(.leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .fluaGlass(clear: true, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct ToolbarWindowObserver: NSViewRepresentable {
    let prepare: (NSWindow) -> Void
    func makeNSView(context: Context) -> Anchor { Anchor(prepare: prepare) }
    func updateNSView(_ nsView: Anchor, context: Context) { nsView.prepare = prepare }

    final class Anchor: NSView {
        var prepare: (NSWindow) -> Void
        init(prepare: @escaping (NSWindow) -> Void) {
            self.prepare = prepare
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override var canBecomeKeyView: Bool { false }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                prepare(window)
                SmokeRunner.observeToolbarWindow(window, phase: "attached")
            }
        }
        override func viewWillDraw() {
            if let window {
                prepare(window)
                SmokeRunner.observeToolbarWindow(window, phase: "draw")
            }
            super.viewWillDraw()
        }
    }
}

struct ClearInitialFocus: NSViewRepresentable {
    var onDelete: (() -> Bool)? = nil
    func makeNSView(context: Context) -> FocusClearView {
        FocusClearView(onDelete: onDelete) { SmokeRunner.configureVerificationWindow($0) }
    }
    func updateNSView(_ nsView: FocusClearView, context: Context) { nsView.onDelete = onDelete }
}

struct FluaSegmentedPicker<Value: Hashable>: View {
    @EnvironmentObject private var library: Library
    let title: String
    @Binding var selection: Value
    let choices: [(String, Value)]
    var showsLabel = true
    @FocusState private var focusedChoice: Value?

    var body: some View {
        LabeledContent {
            HStack(spacing: 2) {
                ForEach(choices, id: \.1) { label, value in
                    let isTabTarget = segmentedPickerTabTarget(selection: selection, choices: choices) == value
                    Button {
                        selection = value
                        if NSApp.currentEvent?.type == .keyDown || NSApp.currentEvent?.type == .keyUp {
                            focusedChoice = value
                        } else {
                            focusedChoice = nil
                        }
                    } label: {
                        Text(label)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6).padding(.vertical, 5)
                            .background {
                                if selection == value {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(.tint.opacity(0.15))
                                        .fluaGlass(clear: true, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focusedChoice, equals: value)
                    .focusable(isTabTarget || focusedChoice == value)
                    .accessibilityLabel(title + ": " + label)
                    .accessibilityAddTraits(selection == value ? [.isSelected] : [])
                }
            }
            .font(.system(size: 13))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .padding(3)
            .fluaGlass(clear: true, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .onMoveCommand { direction in
                guard let index = choices.firstIndex(where: { $0.1 == (focusedChoice ?? selection) }) else { return }
                let next: Int
                switch direction {
                case .left: next = max(0, index - 1)
                case .right: next = min(choices.count - 1, index + 1)
                default: return
                }
                selection = choices[next].1
                focusedChoice = selection
            }
        } label: {
            if showsLabel { Text(title).fixedSize(horizontal: true, vertical: false) }
        }.tint(library.accent)
    }
}

struct LibraryColorOption: View {
    let color: String

    private var swatchColor: NSColor {
        let color: Color
        switch self.color {
        case "Red": color = .red
        case "Orange": color = .orange
        case "Yellow": color = .yellow
        case "Green": color = .green
        case "Cyan": color = .cyan
        case "Blue": color = .blue
        case "Purple": color = .purple
        case "Pink": color = .pink
        default: color = .gray
        }
        return NSColor(color)
    }

    private var swatch: NSImage {
        let nativeColor = swatchColor
        return NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            nativeColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    var body: some View {
        Label {
            Text(color)
        } icon: {
            Image(nsImage: swatch).renderingMode(.original)
        }
    }
}

extension View {
    func fluaGlass(clear: Bool = false, solid: Bool = false, in shape: some Shape) -> some View {
        modifier(FrostedSurface(shape: shape, clear: clear, solid: solid))
    }
    func fluaProminentButton(clear: Bool = false) -> some View {
        buttonStyle(FluaGlassButtonStyle(prominent: true, clear: clear))
    }
    func fluaGlassButton() -> some View {
        buttonStyle(FluaGlassButtonStyle())
    }
    func fluaGlassMenu() -> some View {
        menuStyle(.borderlessButton).buttonStyle(.borderless).toggleStyle(.automatic)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .fluaGlass(clear: true, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    func fluaMenuPicker() -> some View {
        pickerStyle(.menu).fluaGlassMenu()
    }
    func fluaGlassGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
    }
    func fluaGlassRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8, content: content)
    }
    func fluaClearInitialFocus(onDelete: (() -> Bool)? = nil) -> some View {
        background(ClearInitialFocus(onDelete: onDelete))
    }
    func fluaBackdrop(accent: Color) -> some View {
        background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                RadialGradient(colors: [accent.opacity(0.16), .clear], center: .topLeading, startRadius: 0, endRadius: 700)
                RadialGradient(colors: [Color.orange.opacity(0.07), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 600)
            }.ignoresSafeArea()
        }
    }
}

@MainActor enum AppContext {
    static let library: Library = {
        let args = ProcessInfo.processInfo.arguments
        let isolatedVerification = LibraryPaths.isVerification(arguments: args)
        do {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let configuration = try LibraryPaths.launchConfiguration(arguments: args, applicationSupport: support,
                                                                     boundCatalog: NativeWallpaper.boundCatalogURL)
            return try Library(root: configuration.root, systemPlaybackEnabled: configuration.systemPlaybackEnabled)
        }
        catch {
            if isolatedVerification {
                fputs("Flua smoke: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            let alert = NSAlert()
            alert.messageText = "Flua could not open its library"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            exit(1)
        }
    }()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var openLibrary: (() -> Void)?
    private var terminationReady = false
    private var terminationPending = false
    private var configuringFullscreenShortcut = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openLibrary?()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !terminationPending else { return .terminateCancel }
        terminationPending = true
        let library = AppContext.library
        library.beginMediaShutdown()
        Task { @MainActor in
            await library.finishMediaTransfers()
            if let warning = await library.finishNativeWork() {
                Self.unfinishedWallpaperAlert(warning).runModal()
            }
            terminationReady = true
            sender.terminate(nil)
        }
        // Returning first lets a Quit requested inside a main-actor task finish that task.
        return .terminateCancel
    }
    @MainActor static func unfinishedWallpaperAlert(_ warning: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Wallpaper updates are unfinished"
        alert.informativeText = warning
        alert.addButton(withTitle: "Quit")
        return alert
    }
    @objc private func menuItemChanged(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { configureFullscreenShortcut(in: menu) }
    }
    private func configureFullscreenShortcut(in menu: NSMenu) {
        guard !configuringFullscreenShortcut else { return }
        configuringFullscreenShortcut = true
        defer { configuringFullscreenShortcut = false }
        for item in menu.items where item.action == #selector(NSWindow.toggleFullScreen(_:)) {
            if item.keyEquivalent != "f" { item.keyEquivalent = "f" }
            if item.keyEquivalentModifierMask != [.control, .command] {
                item.keyEquivalentModifierMask = [.control, .command]
            }
        }
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuItemChanged(_:)), name: name, object: nil)
        }
        AppContext.library.applyTheme()
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--accessibility-audit") || arguments.contains("--preview-smoke") || arguments.contains("--smoke-test") {
            if arguments.contains("--accessibility-audit") { NSApp.setActivationPolicy(.accessory) }
            return
        }
        AppContext.library.applyPresence()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppContext.library.recoverNativeWallpaperOnLaunch()
        SparkleUpdateManager.startIfEligible(arguments: ProcessInfo.processInfo.arguments)
        for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
            configureFullscreenShortcut(in: menu)
        }
        if ProcessInfo.processInfo.arguments.contains("--accessibility-audit") {
            for window in NSApp.windows { SmokeRunner.park(window) }
            Task { await SmokeRunner.runAuditIfRequested(library: AppContext.library) }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--preview-smoke") {
            Task { await SmokeRunner.runPreviewSmokeIfRequested() }
            return
        }
        if AppContext.library.state.showWindowOnStartup || ProcessInfo.processInfo.arguments.contains("--smoke-test") {
            DispatchQueue.main.async { self.openLibrary?() }
        }
        Task { await SmokeRunner.runIfRequested(library: AppContext.library) }
    }
    func application(_ sender: NSApplication, openFiles filenames: [String]) { AppContext.library.importMedia(filenames.map { URL(fileURLWithPath: $0) }) }
}

@main struct FluaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject var library = AppContext.library
    @FocusedValue(\.libraryCommands) private var libraryCommands

    init() {
        guard !LibraryWindowLaunchPolicy.isVerificationLaunch(arguments: ProcessInfo.processInfo.arguments) else { return }
        LibraryWindowLaunchPolicy.current.prepareInitialPlacement {
            NSWindow.removeFrame(usingName: "library")
        }
    }

    var body: some Scene {
        let _ = appDelegate.openLibrary = {
            openWindow(id: "library")
            if !ProcessInfo.processInfo.arguments.contains("--smoke-test") && !ProcessInfo.processInfo.arguments.contains("--startup-smoke") { NSApp.activate() }
        }
        Window("Flua", id: "library") {
            LibraryView().environmentObject(library)
                .onChange(of: library.state.theme) { _, _ in library.applyTheme() }
                .toolbar(removing: .title)
                .windowToolbarFullScreenVisibility(.visible)
                .frame(minWidth: 700, minHeight: 440)
                .windowFullScreenBehavior(ProcessInfo.processInfo.arguments.contains("--smoke-test") || ProcessInfo.processInfo.arguments.contains("--preview-smoke") ? .disabled : .enabled)
                .onAppear {
                    if !LibraryWindowLaunchPolicy.isVerificationLaunch(arguments: ProcessInfo.processInfo.arguments) {
                        LibraryWindowLaunchPolicy.current.markLibraryWindowPresented()
                    }
                }
        }
        .defaultSize(width: 1320, height: 840)
        .defaultWindowPlacement { _, context in
            let visibleRect = context.defaultDisplay.visibleRect
            return WindowPlacement(visibleRect.origin, size: visibleRect.size)
        }
        .restorationBehavior(LibraryWindowLaunchPolicy.isVerificationLaunch(arguments: ProcessInfo.processInfo.arguments) ? .disabled : .automatic)
        // Smoke tests exercise explicit launch handling; background startup leaves the window closed.
        .defaultLaunchBehavior(ProcessInfo.processInfo.arguments.contains("--smoke-test") || ProcessInfo.processInfo.arguments.contains("--preview-smoke") || !library.state.showWindowOnStartup ? .suppressed : .presented)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    library.navigate(to: "settings")
                    openWindow(id: "library")
                }.keyboardShortcut(",")
            }
            CommandGroup(after: .newItem) {
                Button("New Playlist…") { libraryCommands?.createPlaylist() }
                    .keyboardShortcut("n").disabled(libraryCommands == nil)
                Button("Import…") { library.chooseMedia() }.keyboardShortcut("i")
            }
            CommandGroup(after: .textEditing) {
                Button("Find…") { libraryCommands?.find() }
                    .keyboardShortcut("f").disabled(libraryCommands == nil)
            }
            CommandMenu("Playback") {
                Button(library.state.paused ? "Resume playlists" : "Pause playlists") { library.togglePlaylistPause() }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Previous on every display") { library.advancePlaylists(force: true, backwards: true, allDisplays: true) }.keyboardShortcut(.leftArrow, modifiers: [.command])
                Button("Next on every display") { library.advancePlaylists(force: true, allDisplays: true) }.keyboardShortcut(.rightArrow, modifiers: [.command])
                Button("Stop wallpapers") { library.stop() }.disabled(!library.hasTargets)
            }
        }
        MenuBarExtra(isInserted: Binding(get: { library.state.showsMenuBar }, set: { library.setShowsMenuBar($0) })) {
            TrayView().environmentObject(library)
        } label: {
            Image(nsImage: MenuBarIcon.sakura).accessibilityLabel("Flua")
        }
    }
}

struct TrayView: View {
    @EnvironmentObject var library: Library
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("Open Flua") { openWindow(id: "library"); NSApp.activate(ignoringOtherApps: true) }
        if let status = library.batteryPauseStatus { Text(status) }
        Divider()
        Button(library.state.paused ? "Resume playlists" : "Pause playlists") { library.togglePlaylistPause() }
        Button("Next on every display") { library.advancePlaylists(force: true, allDisplays: true) }
        Button("Stop wallpapers") { library.stop() }.disabled(!library.hasTargets)
        Divider()
        Button("Settings…") {
            library.navigate(to: "settings")
            openWindow(id: "library")
            NSApp.activate(ignoringOtherApps: true)
        }
        if let updates = SparkleUpdateManager.shared {
            CheckForUpdatesButton(updates: updates)
        }
        Button("Quit Flua") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct LibraryView: View {
    @FocusState private var searchFocused: Bool
    @StateObject private var ui = ViewState()
    @StateObject private var onlineDownloads = OnlineDownloadCoordinator()
    @StateObject private var onlineCatalogBrowser: OnlineCatalogBrowser
    @EnvironmentObject var library: Library

    init(catalogLoader: any OnlineCatalogPageLoading = OnlineCatalogProviderService()) {
        _onlineCatalogBrowser = StateObject(wrappedValue: OnlineCatalogBrowser(loader: catalogLoader))
    }

    var body: some View {
        GeometryReader { windowGeometry in
            NavigationSplitView(columnVisibility: $ui.columnVisibility) {
                sidebar
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                if library.section == "settings" {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12) {
                            Text("Settings")
                                .font(.system(size: 32, weight: .bold, design: .serif))
                            Spacer()
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 24)
                        SettingsView(opensBatterySettings: ui.opensBatterySettings)
                    }
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { geometry in
                        let isCompact = geometry.size.width < 650
                        VStack(spacing: 0) {
                            VStack(spacing: 12) {
                                pageHeader(compact: isCompact)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if library.showsBatteryPauseTip { batteryPauseTip }
                            }
                            .padding(.horizontal, 24)
                            .padding(.top, 24)
                            .background(LibraryHeaderTarget().allowsHitTesting(false))
                            ScrollViewReader { proxy in
                                ScrollView {
                                    primaryContent(width: geometry.size.width)
                                        .padding(.bottom, ui.transportHeight)
                                }
                                .overlay(alignment: .bottom) {
                                    VStack(spacing: 0) {
                                        if let status = library.batteryPauseStatus {
                                            Label(status, systemImage: "pause.circle")
                                                .font(.callout).foregroundStyle(.secondary)
                                                .padding(.horizontal, 12).padding(.top, 12)
                                        }
                                        transport(stackedControls: geometry.size.width < 380)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .fluaGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .padding(12)
                                    .padding(.trailing, NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle))
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                        if abs(ui.transportHeight - $0) > 0.5 { ui.transportHeight = $0 }
                                    }
                                }
                                .onChange(of: library.lastImportIDs) { _, ids in
                                    if !ids.isEmpty {
                                        DispatchQueue.main.async { if let id = library.selection { proxy.scrollTo(id, anchor: .top) } }
                                    }
                                }
                            }
                        }
                    }
                    .navigationSplitViewColumnWidth(min: 280, ideal: 800)
                }
            }
            .inspector(isPresented: .constant(library.section != "settings" && windowGeometry.size.width >= 1000)) {
                InspectorView(fullScreen: ui.isFullScreen).inspectorColumnWidth(min: 220, ideal: 280, max: 360)
            }
            // Keep the inspector from starting a separate transition after a window resize.
            .transaction(value: windowGeometry.size.width) { transaction in
                transaction.disablesAnimations = true
            }
        }
        .onChange(of: library.section) { _, section in
            if section != "settings" { ui.opensBatterySettings = false }
        }
        .sheet(isPresented: Binding(get: { ui.playlistPicker != nil }, set: { if !$0 { ui.playlistPicker = nil } })) {
            if let id = ui.playlistPicker { PlaylistWallpaperPicker(playlistID: id).environmentObject(library) }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                sidebarToggle
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar)
        .toolbarBackgroundVisibility(ui.isFullScreen ? .visible : .hidden, for: .windowToolbar)
        .scrollEdgeEffectHidden(ui.isFullScreen, for: .top)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification),
                   NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification),
                   NotificationCenter.default.publisher(for: NSWindow.didResizeNotification),
                   NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification))) { notification in
            guard let changedWindow = notification.object as? NSWindow,
                  let window = changedWindow.identifier?.rawValue == "library" ? changedWindow : changedWindow.parent,
                  window.identifier?.rawValue == "library" else { return }
            let updating = notification.name == NSWindow.didUpdateNotification || notification.name == NSWindow.didResizeNotification
            if updating && !ui.isFullScreen { return }
            if !updating { ui.isFullScreen = notification.name != NSWindow.didExitFullScreenNotification }
            let fullScreen = ui.isFullScreen
            let separator: NSTitlebarSeparatorStyle = fullScreen ? .none : .automatic
            if window.titlebarSeparatorStyle != separator { window.titlebarSeparatorStyle = separator }
            if fullScreen {
                ui.fullscreenChrome.removeAll { $0.window == nil }
                ui.fullscreenDecorations.removeAll { $0.view == nil }
                let columns = ui.fullscreenColumns(in: window)
                // Style the source titlebar before AppKit takes its transition snapshot.
                if let root = window.contentView?.superview {
                    let bottom = root.convert(NSPoint(x: 0, y: window.contentLayoutRect.maxY), from: nil).y
                    let top = root.isFlipped ? root.bounds.minY : root.bounds.maxY
                    ui.hideFullscreenDecorations(root, in: root, bottom: bottom, height: abs(top - bottom), columns: columns)
                }
                // Native fullscreen toolbar windows keep their own background and separator.
                for chrome in window.childWindows ?? [] where !chrome.isSheet
                    && abs(chrome.frame.minX - window.frame.minX) < 1
                    && abs(chrome.frame.width - window.frame.width) < 1
                    && abs(chrome.frame.maxY - window.frame.maxY) < 1
                    && chrome.frame.height < window.frame.height {
                    if !ui.fullscreenChrome.contains(where: { $0.window === chrome }) {
                        ui.fullscreenChrome.append(.init(window: chrome, separator: chrome.titlebarSeparatorStyle,
                            transparent: chrome.titlebarAppearsTransparent, background: chrome.backgroundColor))
                    }
                    if chrome.titlebarSeparatorStyle != .none { chrome.titlebarSeparatorStyle = .none }
                    if !chrome.titlebarAppearsTransparent { chrome.titlebarAppearsTransparent = true }
                    if chrome.backgroundColor != .windowBackgroundColor { chrome.backgroundColor = .windowBackgroundColor }
                    if let root = chrome.contentView {
                        let bottom = root.isFlipped ? root.bounds.maxY : root.bounds.minY
                        ui.hideFullscreenDecorations(root, in: root, bottom: bottom, height: root.bounds.height, columns: columns)
                    }
                }
            } else {
                ui.restoreFullscreenChrome()
            }
        }
        .onDisappear {
            ui.isFullScreen = false
            ui.restoreFullscreenChrome()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if ui.isFullScreen { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
        }
        .fluaBackdrop(accent: library.accent)
        .fluaClearInitialFocus(onDelete: {
            guard library.section != "settings", library.section != "downloads",
                  let selected = library.selected, displayed.contains(where: { $0.id == selected.id }) else { return false }
            ui.deleting = selected
            return true
        })
        .focusedSceneValue(\.libraryCommands, LibraryCommandActions(
            find: {
                ui.columnVisibility = .all
                DispatchQueue.main.async { searchFocused = true }
            },
            createPlaylist: { ui.creatingPlaylist = true }
        ))
        .toggleStyle(.switch)
        .textFieldStyle(FluaGlassTextFieldStyle())
        .overlay {
            if ui.dragOver {
                RoundedRectangle(cornerRadius: 16).strokeBorder(library.accent, lineWidth: 2).padding(16)
                    .overlay(Text("Drop wallpapers to add").font(.title3).padding(16).fluaGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous)))
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $ui.dragOver) { providers in
            guard !library.isQuitting else { return false }
            Task { @MainActor in await library.importDroppedFiles(providers) }
            return !providers.isEmpty
        }
        .alert("Flua", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .alert("New playlist", isPresented: $ui.creatingPlaylist) {
            TextField("Playlist name", text: $ui.playlistName)
            Button("Create") { library.createPlaylist(ui.playlistName); ui.playlistName = "" }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove wallpaper?", isPresented: Binding(get: { ui.deleting != nil }, set: { if !$0 { ui.deleting = nil } })) {
            Button("Remove", role: .destructive) { if let w = ui.deleting { library.remove(w) }; ui.deleting = nil }
            Button("Cancel", role: .cancel) { ui.deleting = nil }
        } message: { Text("The wallpaper will be removed from playlists and stopped on any display. Imported files are kept in Flua’s media folder.") }
    }
    private var displayed: [Wallpaper] { library.visible }
    @ViewBuilder
    private func primaryContent(width: CGFloat) -> some View {
        if library.section == "downloads" {
            OnlineDownloadsView(browser: onlineCatalogBrowser).environmentObject(onlineDownloads)
        } else {
            libraryContent(width: width)
        }
    }
    private var sectionSelection: Binding<String?> {
        Binding(get: { library.section }, set: { value in
            guard let value, value != library.section else { return }
            library.navigate(to: value)
            if value == "discover" { library.query = "" }
        })
    }
    private func libraryContent(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            browseToolbar(compact: width < 650)
            if let notice = library.importNotice {
                HStack(spacing: 8) {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                    Button("Undo") { library.undoImport() }.fluaGlassButton()
                    Button { library.importNotice = nil } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Dismiss confirmation").fluaGlassButton()
                }
            }
            if displayed.isEmpty {
                ContentUnavailableView {
                    Label("No Wallpapers", systemImage: "photo.on.rectangle.angled")
                }
                    .frame(maxWidth: .infinity, minHeight: 320)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 16)], spacing: 16) {
                    ForEach(displayed) { wallpaperCard($0).id($0.id) }
                }
            }
        }.padding(24)
    }
    private var sidebarToggle: some View {
        Button {
            withAnimation { ui.columnVisibility = ui.columnVisibility == .detailOnly ? .all : .detailOnly }
        } label: {
            Image(systemName: "sidebar.left")
        }
        .fluaGlassButton()
        .help(ui.columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")
        .accessibilityLabel(ui.columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")
        .background(ToolbarWindowObserver { window in
            guard ui.isFullScreen,
                  let libraryWindow = NSApp.windows.first(where: { $0.identifier?.rawValue == "library" }),
                  window !== libraryWindow, !window.isSheet,
                  window.frame.height < libraryWindow.frame.height,
                  abs(window.frame.width - libraryWindow.frame.width) < 1,
                  let root = window.contentView else { return }
            // AppKit can draw this window before attaching it to the library window.
            let bottom = root.isFlipped ? root.bounds.maxY : root.bounds.minY
            ui.hideFullscreenDecorations(root, in: root, bottom: bottom, height: root.bounds.height,
                                         columns: ui.fullscreenColumns(in: libraryWindow))
        }.allowsHitTesting(false))
    }
    private func pageHeader(compact: Bool) -> some View {
        let stacked = compact || library.section.hasPrefix("playlist:")
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            HStack(spacing: 12) {
                Text(library.sectionTitle).font(.system(size: compact ? 26 : 32, weight: .bold, design: .serif))
                    .lineLimit(1)
            }
            if !stacked { Spacer(minLength: 8) }
            pageHeaderActions(compact: compact)
        }
    }
    private func pageHeaderActions(compact: Bool) -> some View {
        let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        return layout {
            if library.section.hasPrefix("playlist:") {
                let id = String(library.section.dropFirst(9))
                Menu {
                    Picker("Change wallpaper", selection: Binding(
                        get: { library.state.playlist(id)?.interval ?? library.state.interval },
                        set: { library.updatePlaylist(id, interval: $0) })) {
                        Text("Every minute").tag(60.0)
                        Text("Every 5 minutes").tag(300.0)
                        Text("Every 15 minutes").tag(900.0)
                        Text("Every hour").tag(3600.0)
                        Text("Every day").tag(86400.0)
                    }
                    Toggle("Shuffle", isOn: Binding(
                        get: { library.state.playlist(id)?.shuffle ?? library.state.shuffle },
                        set: { library.updatePlaylist(id, shuffle: $0) }))
                    Button("Duplicate Playlist") { library.duplicatePlaylist(id) }
                } label: { Label("Playlist Options", systemImage: "ellipsis.circle") }.fluaGlassMenu()
            }
            let buttonLayout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            buttonLayout {
                if library.section.hasPrefix("playlist:") {
                    let id = String(library.section.dropFirst(9))
                    Button { library.startPlaylist(id) } label: { Label("Set Playlist", systemImage: "desktopcomputer") }
                        .disabled(!library.hasTargets)
                        .fluaProminentButton().tint(library.accentOverride)
                }
                if library.section.hasPrefix("playlist:") {
                    Button("Add Wallpapers…") { ui.playlistPicker = String(library.section.dropFirst(9)) }.fluaGlassButton()
                }
                if library.section != "downloads" {
                    Button { library.chooseMedia() } label: { Label(library.importing ? "Importing…" : "Import…", systemImage: "plus") }
                        .disabled(library.importing || library.isQuitting)
                        .fluaProminentButton().tint(library.accentOverride)
                }
            }
        }
    }
    private func browseToolbar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            FluaSegmentedPicker(title: "Source", selection: $library.filter.source,
                choices: [("All", "all"), ("Built-in", "builtin"), ("Imported", "imported")])
            layout {
                FluaSegmentedPicker(title: "Playback type", selection: $library.filter.kind,
                    choices: [("All", "all"), ("Animated", "animated"), ("Still", "still")])
                    .frame(maxWidth: 260)
                if !compact { Spacer(minLength: 8) }
                if !library.section.hasPrefix("playlist:") {
                    Picker("Sort By", selection: $library.browseSort) {
                        Text("Name").tag("name"); Text("Favorites First").tag("favorites"); Text("Recently Added").tag("recent")
                    }.fluaMenuPicker().frame(width: 230)
                }
            }
            ScrollView(.horizontal) {
                HStack {
                    FilterMenu(title: "Category", choices: Array(Set(LibraryChoices.categories + library.state.wallpapers.filter { !library.state.isBlocked($0) }.map(\.category))).sorted(), selection: $library.filter.categories)
                    FilterMenu(title: "Color", choices: LibraryChoices.colors, selection: $library.filter.colors, showsColorSwatches: true)
                    FilterMenu(title: "Motion", choices: LibraryChoices.motions, selection: $library.filter.motions)
                    FilterMenu(title: "Resolution", choices: LibraryChoices.resolutions, selection: $library.filter.resolutions)
                    FilterMenu(title: "Aspect", choices: LibraryChoices.aspects, selection: $library.filter.aspects)
                }
            }
            if library.filter.activeCount > 0 || !library.query.isEmpty || library.browseSort != "name" {
                HStack {
                    Text("\(library.filter.activeCount) selected · \(library.visible.count) matches").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear filters") { library.clearFilters() }.fluaGlassButton()
                }
                if !library.filter.tags.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(library.filter.tags.sorted(), id: \.self) { tag in
                                Button { library.filter.tags.remove(tag) } label: { Label(tag, systemImage: "xmark.circle") }
                                    .accessibilityLabel("Remove " + tag + " filter")
                                    .help("Remove tag filter: " + tag)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .fluaGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    private func wallpaperCard(_ w: Wallpaper) -> some View {
        WallpaperCard(wallpaper: w, selected: library.selection == w.id || (library.importNotice != nil && library.lastImportIDs.contains(w.id)))
            .onTapGesture { library.selection = w.id }
            .contextMenu {
                Button("Set Wallpaper") { library.selection = w.id; library.applySelected() }
                Button(w.favorite ? "Remove from Favorites" : "Add to Favorites") { library.favorite(w) }
                if w.kind == "video", let source = library.disk.url(for: w) {
                    Button("Edit Video…") { VideoEditorWindow.open(wallpaper: library.state.item(w.id) ?? w, source: source, library: library) }
                }
                if w.file != nil {
                    Button("Export Wallpaper…") { library.choosePackageExport(w) }
                        .disabled(library.isQuitting)
                }
                Menu("Add to Playlist") {
                    ForEach(library.state.playlists) { p in
                        Button((p.items.contains(w.id) ? "✓ " : "") + p.name) { library.toggleInPlaylist(w.id, p.id) }
                    }
                }
                if library.section.hasPrefix("playlist:") {
                    let id = String(library.section.dropFirst(9))
                    Button("Move Earlier") { library.moveInPlaylist(w.id, playlist: id, delta: -1) }
                    Button("Move Later") { library.moveInPlaylist(w.id, playlist: id, delta: 1) }
                }
                Divider()
                Button("Remove from Library…", role: .destructive) { ui.deleting = w }
            }
    }
    private var sidebar: some View {
        List(selection: sectionSelection) {
            Section("Library") {
                Label("Wallpapers", systemImage: "rectangle.grid.2x2").tag("all")
                Label("Favorites", systemImage: "heart").tag("favorites")
                Label("Discover", systemImage: "globe.americas").tag("downloads")
            }
            Section("Playlists") {
                Button { ui.creatingPlaylist = true } label: { Label("Create playlist", systemImage: "plus") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).tint(.secondary).help("Create playlist")
                ForEach(library.state.playlists) { playlist in
                    Label(playlist.name, systemImage: "music.note.list").tag("playlist:" + playlist.id)
                        .contextMenu { Button("Delete playlist", role: .destructive) { library.deletePlaylist(playlist.id) } }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background {
            if ui.isFullScreen { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
            else { Rectangle().fill(.ultraThinMaterial).ignoresSafeArea() }
        }
        .tint(library.accent)
        .safeAreaInset(edge: .top, spacing: 0) { sidebarHeader }
        .safeAreaInset(edge: .bottom, spacing: 0) { sidebarFooter }
        .navigationSplitViewColumnWidth(min: 180, ideal: 224, max: 256)
    }
    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(nsImage: MenuBarIcon.sakura).renderingMode(.template).resizable().frame(width: 22, height: 22).foregroundStyle(library.accent).accessibilityHidden(true)
                Text("Flua").font(.system(size: 22, weight: .semibold, design: .serif))
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $library.query).textFieldStyle(.plain).accessibilityLabel("Search")
                    .focused($searchFocused)
                    .onChange(of: library.query) { _, value in
                        if !value.isEmpty && library.section == "settings" { library.navigate(to: "all") }
                        if !value.isEmpty && library.section == "discover" { library.section = "browse" }
                    }
                if !library.query.isEmpty {
                    Button { library.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search").help("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .fluaGlass(in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .padding(16)
    }
    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { library.navigate(to: "settings") } label: { Label("Settings", systemImage: "gearshape") }
                .buttonStyle(.plain)
                .foregroundStyle(library.section == "settings" ? library.accent : .secondary)
                .accessibilityAddTraits(library.section == "settings" ? .isSelected : [])
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
    private var batteryPauseTip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Save battery with automatic pauses", systemImage: "battery.25percent").font(.headline)
            Text("Flua can pause wallpaper animation at \(library.state.playbackPolicy.lowPowerThreshold)% battery or less while unplugged. Plug in to clear the low-battery pause.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { batteryPauseTipActions }
                VStack(alignment: .leading, spacing: 8) { batteryPauseTipActions }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var batteryPauseTipActions: some View {
        Button("Enable Low Battery Pause") { library.setBatteryPause(\.pauseOnLowBattery, enabled: true) }
            .fluaProminentButton().tint(library.accentOverride)
        Button("Battery Settings…") {
            library.dismissBatteryPauseTip()
            ui.opensBatterySettings = true
            library.navigate(to: "settings")
        }.fluaGlassButton()
        Button("Not Now") { library.dismissBatteryPauseTip() }.fluaGlassButton()
    }

    private func transport(stackedControls: Bool) -> some View {
        let controlsLayout = stackedControls ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return controlsLayout {
            FluaSegmentedPicker(title: "Display Mode", selection: Binding(get: { library.playbackMode }, set: { library.setPlaybackMode($0) }),
                choices: [("Mirrored", "mirrored"), ("Per Display", "perDisplay")], showsLabel: false)
                .frame(maxWidth: 190)
            fluaGlassRow {
                Button { library.advancePlaylists(force: true, backwards: true) } label: { Image(systemName: "backward.end.fill") }
                    .accessibilityLabel("Previous in playlist").help("Previous in playlist").fluaGlassButton()
                    .disabled(!library.hasActivePlaylist)
                Button { library.advancePlaylists(force: true) } label: { Image(systemName: "forward.end.fill") }
                    .accessibilityLabel("Next in playlist").help("Next in playlist").fluaGlassButton()
                    .disabled(!library.hasActivePlaylist)
                Button { library.stop() } label: { Image(systemName: "stop.fill") }
                    .accessibilityLabel("Stop on selected displays").help("Stop on selected displays").fluaGlassButton()
                    .disabled(!library.hasTargets)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }
}

struct WallpaperCard: View {
    @EnvironmentObject var library: Library
    let wallpaper: Wallpaper
    let selected: Bool
    var body: some View {
        // The photo is a background so its pixel size cannot stretch the card.
        Color.clear
            .aspectRatio(16/10, contentMode: .fit)
            .background {
                if let image = library.thumbnails[wallpaper.id] {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Color(nsColor: .quaternarySystemFill).overlay(Image(systemName: wallpaper.kind == "video" ? "film" : "photo").foregroundStyle(.secondary))
                }
            }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .bottomLeading) {
                HStack(alignment: .bottom, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(wallpaper.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        Text(wallpaper.kind == "image" ? "Still" : "Animated").font(.caption).foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer(minLength: 0)
                }.padding(12)
                    .fluaGlass(clear: true, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .environment(\.colorScheme, .dark)
                    .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                Button { library.favorite(wallpaper) } label: {
                    Image(systemName: wallpaper.favorite ? "heart.fill" : "heart").font(.system(size: 12)).foregroundStyle(.white).padding(8)
                        .fluaGlass(clear: true, in: Circle()).environment(\.colorScheme, .dark)
                }
                .buttonStyle(.plain)
                .padding(8)
                .contentShape(Circle())
                .accessibilityLabel((wallpaper.favorite ? "Remove favorite: " : "Add favorite: ") + wallpaper.title)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? library.accent : Color.primary.opacity(0.12), lineWidth: selected ? 2 : 1))
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }
            // Render the thumbnail and its overlays together as the card scrolls.
            .drawingGroup()
            .contentShape(Rectangle())
    }
}

struct SurfacePreview: NSViewRepresentable {
    let wallpaper: Wallpaper
    let url: URL?
    let mode: WallpaperMode?
    func makeNSView(context: Context) -> MediaSurface {
        let view = MediaSurface(frame: NSRect(x: 0, y: 0, width: 256, height: 160))
        configure(view, coordinator: context.coordinator)
        return view
    }
    func updateNSView(_ view: MediaSurface, context: Context) {
        configure(view, coordinator: context.coordinator)
    }
    static func dismantleNSView(_ view: MediaSurface, coordinator: Coordinator) {
        coordinator.stillTask?.cancel()
        view.cleanup()
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func configure(_ view: MediaSurface, coordinator: Coordinator) {
        let resolvedMode = mode ?? .animated
        if coordinator.current == wallpaper, coordinator.mode == resolvedMode { return }
        if let current = coordinator.current, current.id == wallpaper.id,
           current.file == wallpaper.file, current.kind == wallpaper.kind, coordinator.mode == resolvedMode,
           !(resolvedMode == .still && wallpaper.kind == "video" && stillStamp(for: current) != stillStamp(for: wallpaper)) {
            view.updateParameters(wallpaper)
            coordinator.current = wallpaper
            return
        }
        coordinator.stillTask?.cancel()
        let stillImage = resolvedMode == .still ? immediateStillImage() : nil
        view.configure(wallpaper, url: url, mode: resolvedMode, stillImage: stillImage)
        coordinator.current = wallpaper
        coordinator.mode = resolvedMode
        if resolvedMode == .still, wallpaper.kind == "video", let url {
            let requestedStamp = stillStamp(for: wallpaper)
            coordinator.stillTask = Task { [weak view] in
                guard let data = try? await VideoTools.thumbnail(source: url,
                    time: stillFrameTime(edit: wallpaper.videoEdit, duration: wallpaper.mediaFacts?.sourceDuration)) else { return }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard coordinator.current?.id == wallpaper.id,
                          coordinator.current.map({ stillStamp(for: $0) }) == requestedStamp,
                          coordinator.mode == .still,
                          let image = NSImage(data: data) else { return }
                    view?.useStill(image)
                }
            }
        }
    }
    private func immediateStillImage() -> NSImage? {
        if wallpaper.kind == "image", let url { return NSImage(contentsOf: url) }
        guard builtInSceneKinds.contains(wallpaper.kind) else { return nil }
        let width = 640, height = 400
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        SceneDrawing.render(scene: wallpaper.kind, time: 7, dimming: 0,
            in: context.cgContext, bounds: CGRect(x: 0, y: 0, width: width, height: height))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(bitmap)
        return image
    }
    final class Coordinator {
        var current: Wallpaper?
        var mode: WallpaperMode?
        var stillTask: Task<Void, Never>?
    }
}

struct InspectorView: View {
    var fullScreen = false
    @StateObject private var ui = ViewState()
    @EnvironmentObject var library: Library
    var body: some View {
        GeometryReader { _ in
            ScrollView { content }
        }
        .ignoresSafeArea(.container, edges: fullScreen ? [] : .top)
        .background {
            if fullScreen { Color(nsColor: .windowBackgroundColor).ignoresSafeArea() }
            else { Rectangle().fill(.ultraThinMaterial).ignoresSafeArea() }
        }
    }
    private var content: some View {
        Group {
            if let w = library.selected {
                VStack(alignment: .leading, spacing: 20) {
                    Text(w.title).font(.system(size: 24, weight: .semibold, design: .serif))
                    SurfacePreview(wallpaper: w, url: library.disk.url(for: w), mode: library.surfaceMode)
                        .id(w.id).aspectRatio(16/10, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    detailsSection(w)
                    sourceAttributionSection(w)
                    Divider().opacity(0.3)
                    settingsSection(w)
                    if w.kind == "video", let source = library.disk.url(for: w) {
                        trimSection(wallpaper: w, source: source)
                    }
                    setWallpapersSection(w)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .onAppear { ui.draftTitle = w.title; ui.draftTags = w.tags; ui.draftCategory = w.metadata?.category ?? "" }
                .onChange(of: w.id) { _, _ in ui.draftTitle = w.title; ui.draftTags = w.tags; ui.draftCategory = w.metadata?.category ?? "" }
            } else {
                ContentUnavailableView("Select a wallpaper", systemImage: "sparkles")
            }
        }
        .padding(.top, 24)
        .textFieldStyle(FluaGlassTextFieldStyle())
        .toggleStyle(.switch)
        .buttonStyle(FluaGlassButtonStyle())
    }

    private func detailsSection(_ w: Wallpaper) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Library details").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Used to find and filter wallpapers in your library.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            detailsFields(w)

            Text("Press Return to save text edits.").font(.caption).foregroundStyle(.tertiary)

            Menu {
                ForEach(library.state.playlists) { p in
                    Button((p.items.contains(w.id) ? "✓ " : "") + p.name) { library.toggleInPlaylist(w.id, p.id) }
                }
            } label: {
                Label("Add to playlist", systemImage: "text.badge.plus")
            }
            .fluaGlassMenu()
            .frame(maxWidth: .infinity)
            .padding(.top, 24)
        }
    }

    @ViewBuilder
    private func sourceAttributionSection(_ wallpaper: Wallpaper) -> some View {
        if let attribution = wallpaper.sourceAttribution {
            VStack(alignment: .leading, spacing: 6) {
                Text("Source and license").font(.caption.weight(.semibold))
                Text("\(attribution.sourceName) · \(attribution.creator)").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let url = URL(string: attribution.sourceURL) { Link("Source", destination: url).font(.caption) }
                    if let url = URL(string: attribution.licenseURL) { Link("License", destination: url).font(.caption).fixedSize() }
                }
                if let notice = attribution.modificationNotice {
                    Text(notice).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .fluaGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func detailsFields(_ w: Wallpaper) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Wallpaper name", text: $ui.draftTitle)
                .accessibilityLabel("Wallpaper name")
                .onSubmit {
                    var v = library.state.item(w.id) ?? w
                    if !ui.draftTitle.trimmingCharacters(in: .whitespaces).isEmpty { v.title = ui.draftTitle; library.edit(v) }
                }
            TextField("Tags, separated by commas", text: $ui.draftTags)
                .accessibilityLabel("Tags")
                .onSubmit { var v = library.state.item(w.id) ?? w; v.tags = ui.draftTags; library.edit(v) }
            TextField("Category", text: $ui.draftCategory)
                .accessibilityLabel("Category")
                .onSubmit {
                    var value = library.state.item(w.id) ?? w
                    if value.metadata == nil { value.metadata = SceneMetadata() }
                    value.metadata?.category = ui.draftCategory.trimmingCharacters(in: .whitespacesAndNewlines)
                    library.edit(value)
                }
            Picker("Color", selection: classificationBinding(\.color, w)) {
                ForEach(LibraryChoices.colors, id: \.self) { color in LibraryColorOption(color: color).tag(color) }
            }.fluaMenuPicker()
            Picker("Motion intensity", selection: classificationBinding(\.motion, w)) {
                ForEach(LibraryChoices.motions, id: \.self) { Text($0).tag($0) }
            }.fluaMenuPicker()
        }
    }

    private func settingsSection(_ w: Wallpaper) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Wallpaper settings").font(.headline).accessibilityAddTraits(.isHeader)

            Toggle("Mirror all displays", isOn: Binding(
                get: { library.playbackMode == "mirrored" },
                set: { library.setPlaybackMode($0 ? "mirrored" : "perDisplay") }
            ))
            .font(.caption).tint(library.accentOverride)

            if library.playbackMode == "perDisplay" {
                ForEach(library.connectedDisplays, id: \.id) { display in
                    let selected = library.selectedDisplayIDs.contains(display.id)
                    let saved = library.state.displays[display.id]?.selection(for: library.surface)
                    Button {
                        library.toggleDisplay(display.id)
                    } label: {
                        HStack {
                            Image(systemName: selected ? "checkmark.square.fill" : "square")
                                .foregroundStyle(selected ? library.accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(display.name)
                                Text(library.state.item(saved?.wallpaperID)?.title ?? "Unassigned")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
                if !library.hasTargets {
                    Text("Select at least one display.").font(.caption)
                } else if library.mirrorDisplays.count > 1 {
                    Text("While macOS mirrors these displays, only the main display’s wallpaper is visible.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if library.mirrorDisplays.count > 1 {
                Label(library.mirrorDisplays.map(\.name).formatted(.list(type: .and)), systemImage: "rectangle.on.rectangle")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("Mirror Desktop and Lock Screen", isOn: Binding(
                get: { library.surfacesLinked },
                set: { library.setSurfacesLinked($0) }
            ))
            .font(.caption).tint(library.accentOverride)
            .disabled(!library.hasTargets)

            if !library.surfacesLinked {
                FluaSegmentedPicker(title: "Configure", selection: $library.surface,
                    choices: [("Desktop", .desktop), ("Lock Screen", .lockScreen)], showsLabel: false)
            }

            FluaSegmentedPicker(title: "Rendering mode", selection: Binding<WallpaperMode?>(get: { library.surfaceMode }, set: { if let mode = $0 { library.setSurfaceMode(mode) } }),
                choices: (library.surfaceMode == nil ? [("Mixed", nil)] : []) + [("Animated", .animated), ("Still", .still)])
                .disabled(!library.hasTargets)

            if w.file != nil {
                Toggle("Fit entire image", isOn: binding(\.fit, w)).font(.caption).tint(library.accentOverride)
            }

            if w.kind != "image" { NumericSlider(name: "Speed", value: binding(\.speed, w), range: 0.25...2, format: { String(format: "%.2f", $0) }, parse: { Double($0) }, unit: "×", accent: library.accent).id(w.id) }
            NumericSlider(name: "Dim", value: binding(\.dimming, w), range: 0...0.85, format: formatPercentage, parse: { Double($0).map { $0 / 100 } }, unit: "%", accent: library.accent).id(w.id)
        }
    }

    private func trimSection(wallpaper w: Wallpaper, source: URL) -> some View {
        fluaGlassGroup {
            VStack(alignment: .leading, spacing: 8) {
                Button { VideoEditorWindow.open(wallpaper: library.state.item(w.id) ?? w, source: source, library: library) } label: {
                    Label("Trim range and choose cover", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity)
                }.fluaGlassButton()
            }
        }
    }

    private func setWallpapersSection(_ w: Wallpaper) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            fluaGlassGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        library.applySelected()
                    } label: {
                        Label(library.nativeSetupBusy ? "Working…" : "Set Wallpapers", systemImage: "desktopcomputer")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .disabled(library.nativeSetupBusy || !library.hasTargets)
                    .accessibilityLabel("Set Wallpapers")
                    .fluaProminentButton()
                    .background {
                        if ProcessInfo.processInfo.arguments.contains("--smoke-test") {
                            InspectorApplyTarget().allowsHitTesting(false)
                        }
                    }
                    .tint(library.accentOverride)
                }
            }
            Text("Applies the selected wallpaper to the chosen displays and surface. Enable Mirror all displays to update every display together. Continues playing when Flua quits.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private func classificationBinding(_ key: WritableKeyPath<SceneMetadata, String?>, _ w: Wallpaper) -> Binding<String> {
        Binding(get: { let value = library.state.item(w.id) ?? w; return key == \.color ? value.color : value.motion }, set: { value in
            var updated = library.state.item(w.id) ?? w
            if updated.metadata == nil { updated.metadata = SceneMetadata() }
            updated.metadata?[keyPath: key] = value
            library.edit(updated)
        })
    }
    private func binding<T>(_ key: WritableKeyPath<Wallpaper, T>, _ original: Wallpaper) -> Binding<T> {
        Binding(get: { (library.previewWallpaper(original.id) ?? original)[keyPath: key] }, set: { newValue in var v = library.previewWallpaper(original.id) ?? original; v[keyPath: key] = newValue; library.editConfiguration(v) })
    }
}

private struct NumericSlider: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String
    let parse: (String) -> Double?
    let unit: String
    let accent: Color
    @FocusState private var isFocused: Bool
    @StateObject private var draft = NumericDraft()

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(name)
                Spacer()
                HStack(spacing: 2) {
                    TextField("", text: $draft.text)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .focused($isFocused)
                        .onSubmit { commit() }
                        .onChange(of: isFocused) { _, focused in
                            if focused { draft.text = format(value) } else { commit() }
                        }
                        .frame(width: 56)
                        .accessibilityLabel("\(name) value")
                        .help("Enter \(format(range.lowerBound))–\(format(range.upperBound))\(unit). Press Return to apply.")
                    Text(unit).font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            Slider(value: $value, in: range).tint(accent).accessibilityLabel(name)
        }
        .onAppear { draft.text = format(value) }
        .onChange(of: value) { _, newValue in draft.text = format(newValue) }
    }

    private func commit() {
        let (newValue, text) = applyNumericEntry(draft: draft.text, current: value, range: range, parse: parse, format: format)
        if value != newValue { value = newValue }
        draft.text = text
    }
}

private final class NumericDraft: ObservableObject {
    @Published var text: String = ""
}

struct SettingsView: View {
    @StateObject private var ui = ViewState()
    @EnvironmentObject var library: Library
    var opensBatterySettings = false
    private func addBlockedTags() {
        if library.blockTags(ui.blockedTagDraft) { ui.blockedTagDraft = "" }
    }
    var body: some View {
        ScrollViewReader { proxy in
            form.task {
                if opensBatterySettings { proxy.scrollTo("battery", anchor: .top) }
            }
        }
    }

    private func batteryPauseBinding(_ setting: WritableKeyPath<LibraryState, Bool>) -> Binding<Bool> {
        Binding(get: { library.state[keyPath: setting] }, set: { library.setBatteryPause(setting, enabled: $0) })
    }

    private func preferenceBinding<Value>(_ key: WritableKeyPath<LibraryState, Value>) -> Binding<Value> {
        Binding(get: { library.state[keyPath: key] }, set: { library.setPreference(key, to: $0) })
    }

    private func settingsNote(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func described<Content: View>(_ note: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            content()
            settingsNote(note)
        }
    }

    private func describedToggle(_ title: String, note: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            described(note) { Text(title) }
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(note))
        .tint(library.accentOverride)
    }

    private var form: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: preferenceBinding(\.theme)) {
                    Text("System").tag(String?.none)
                    Text("Light").tag(String?.some("light"))
                    Text("Dark").tag(String?.some("dark"))
                }.fluaMenuPicker()
                described("System follows the accent color in macOS Settings.") {
                    Picker("Accent color", selection: Binding(
                        get: { AppAccent(rawValue: library.state.accentColor ?? "") ?? .system },
                        set: { library.setPreference(\.accentColor, to: $0 == .system ? nil : $0.rawValue) }
                    )) {
                        ForEach(AppAccent.allCases, id: \.self) { choice in
                            Label {
                                Text(choice.rawValue)
                            } icon: {
                                Image(nsImage: choice.swatch).renderingMode(.original)
                            }.tag(choice)
                        }
                    }.fluaMenuPicker()
                }
            }
            Section("Playback") {
                describedToggle("Pause behind fullscreen apps",
                                note: "Pauses animation only on the display showing the fullscreen app.",
                                isOn: preferenceBinding(\.pauseOnFullscreen))
            }
            Section {
                describedToggle("Pause whenever unplugged",
                                note: "Pauses animation as soon as you unplug your Mac.",
                                isOn: batteryPauseBinding(\.pauseOnBattery))
                describedToggle("Pause when battery is low",
                                note: "Pauses animation while unplugged at or below your chosen battery percentage.",
                                isOn: batteryPauseBinding(\.pauseOnLowBattery))
                if library.state.pauseOnLowBattery {
                    Picker("Pause on battery at or below", selection: preferenceBinding(\.lowPowerThreshold)) {
                        Text("10%").tag(10)
                        Text("20%").tag(20)
                        Text("30%").tag(30)
                        Text("50%").tag(50)
                    }.fluaMenuPicker()
                }
                Toggle("Pause in Low Power Mode", isOn: Binding(get: { library.state.pauseOnLowPower ?? false },
                    set: { library.setPreference(\.pauseOnLowPower, to: $0) })).tint(library.accentOverride)
            } header: {
                Text("Battery")
            } footer: {
                settingsNote("Battery settings apply to Desktop and Lock Screen animation.")
            }
            .id("battery")
            Section {
                HStack {
                    TextField("", text: $ui.blockedTagDraft, prompt: Text("Tags, separated by commas")).accessibilityLabel("Blocked tags").onSubmit { addBlockedTags() }
                    Button("Block") { addBlockedTags() }.disabled(normalizedTags(ui.blockedTagDraft).isEmpty)
                }
                if !library.state.blockedTags.isEmpty {
                    ScrollView {
                        VStack {
                            ForEach(library.state.blockedTags, id: \.self) { tag in
                                HStack {
                                    Text(tag)
                                    Spacer()
                                    Button("Unblock") { library.unblockTag(tag) }.accessibilityLabel("Unblock " + tag)
                                }
                            }
                        }
                    }.frame(maxHeight: 110)
                }
            } header: {
                Text("Blocked tags")
            } footer: {
                settingsNote("Matching tags hide wallpapers throughout the library. Your files, playlists and wallpaper assignments stay intact.")
            }
            Section {
                Toggle("Show in menu bar", isOn: Binding(get: { library.state.showsMenuBar }, set: { library.setShowsMenuBar($0) })).tint(library.accentOverride)
                describedToggle("Hide from Dock", note: "Available when Flua is shown in the menu bar.",
                                isOn: Binding(get: { library.state.hidesDockIcon }, set: { library.setHidesDockIcon($0) }))
                .disabled(!library.state.showsMenuBar)
                describedToggle("Show window on startup", note: "Shows the library window when Flua launches.",
                                isOn: preferenceBinding(\.showWindowOnStartup))
                describedToggle("Open at login", note: "Launches Flua automatically when you log in to your Mac.",
                                isOn: Binding(get: { library.loginEnabled() }, set: { library.setLogin($0) }))
                described("Flua stores its own copies of imported wallpapers here.") {
                    Button("Show wallpaper folder in Finder") { NSWorkspace.shared.open(library.disk.assets) }
                }
            } header: {
                Text("General")
            } footer: {
                settingsNote("Your wallpapers continue playing after you quit Flua.")
            }
            Section {
                if NativeWallpaper.available {
                    described("Restores your previous system wallpapers and stops Flua playback.") {
                        Button("Remove native provider…", role: .destructive) { ui.confirmingNativeRemoval = true }
                            .disabled(library.nativeSetupBusy)
                            .confirmationDialog("Remove native wallpaper provider?", isPresented: $ui.confirmingNativeRemoval) {
                                Button("Restore wallpapers and remove provider", role: .destructive) { library.removeNativeProvider() }
                            } message: {
                                Text("Restores the saved system wallpapers wherever Flua is still selected, then unregisters this copy of the provider. Your library and wallpapers are kept. Set Wallpaper again to set it up later.")
                            }
                    }
                } else {
                    settingsNote(NativeWallpaper.explanation)
                }
            } header: {
                Text("Lock Screen")
            } footer: {
                if NativeWallpaper.available {
                    settingsNote(NativeWallpaper.explanation + " Keep Flua and your library in place while its wallpapers are selected.")
                }
            }
            Section("About") {
                described("Completely free live wallpapers for your Mac Desktop, Lock Screen and Screen Saver.") {
                    Text("Flua \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0")").font(.callout)
                }
                if let updates = SparkleUpdateManager.shared {
                    CheckForUpdatesButton(updates: updates)
                }
                Link("GitHub", destination: URL(string: "https://github.com/Eclipter/flua")!)
            }
            if let updates = SparkleUpdateManager.shared {
                Section {
                    UpdateSettings(updates: updates, tint: library.accentOverride)
                } header: {
                    Text("Updates")
                } footer: {
                    settingsNote("Manual checks ask before downloading or installing updates. Automatic installation is opt-in and happens when Flua quits.")
                }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).padding(8)
            .fluaClearInitialFocus()
            .toggleStyle(.switch)
            .buttonStyle(FluaGlassButtonStyle())
            .textFieldStyle(FluaGlassTextFieldStyle())
    }
}

struct FilterMenu: View {
    let title: String
    let choices: [String]
    @Binding var selection: Set<String>
    var showsColorSwatches = false

    var body: some View {
        Menu {
            ForEach(choices, id: \.self) { value in
                Toggle(isOn: Binding(get: { selection.contains(value) }, set: { included in
                    if included { selection.insert(value) } else { selection.remove(value) }
                })) {
                    if showsColorSwatches {
                        LibraryColorOption(color: value)
                    } else {
                        Text(value)
                    }
                }
            }
        } label: {
            Text(selection.isEmpty ? title : title + ": " + selection.sorted().joined(separator: ", "))
                .lineLimit(1)
        }
        .fluaGlassMenu()
        .fixedSize()
        .accessibilityLabel(title + " filter")
        .accessibilityValue(selection.isEmpty ? "All" : selection.sorted().joined(separator: ", "))
    }
}

struct PlaylistWallpaperPicker: View {
    @EnvironmentObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = ViewState()
    let playlistID: String
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Wallpapers").font(.title2)
            TextField("Search wallpapers", text: $ui.pickerQuery)
            List(library.state.browsing(section: "all", query: ui.pickerQuery)) { wallpaper in
                Toggle(wallpaper.title, isOn: Binding(get: { ui.pickerSelected.contains(wallpaper.id) || library.state.playlist(playlistID)?.items.contains(wallpaper.id) == true }, set: { enabled in
                    if enabled { ui.pickerSelected.insert(wallpaper.id) } else { ui.pickerSelected.remove(wallpaper.id) }
                })).disabled(library.state.playlist(playlistID)?.items.contains(wallpaper.id) == true)
            }
            HStack {
                Button("Add Files…") { library.chooseMedia(playlistID: playlistID); dismiss() }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add Selected") { library.addToPlaylist(ui.pickerSelected, playlistID: playlistID); dismiss() }.disabled(ui.pickerSelected.isEmpty)
            }
        }.padding(24).frame(width: 440, height: 500)
    }
}
