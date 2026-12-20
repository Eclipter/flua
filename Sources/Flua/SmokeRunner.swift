import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI
import Darwin
import Combine

/// Runs opt-in isolated runtime checks and writes outputs only to their supplied directories.
enum SmokeRunner {
    @MainActor private final class AccessibilityAuditWindow: NSWindow {
        // Native inspector resizing must not move opaque audit hosts back onto a display.
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }
    @MainActor private static var running = false
    @MainActor private static var toolbarFrames: [[String: Any]] = []
    @MainActor private static func hasVisibleToolbarBackdrop(_ view: NSView) -> Bool {
        if view.accessibilityRole() == .toolbar { return false }
        let emptyGlass = (view as? NSGlassEffectView).map { $0.contentView == nil } == true
        if (view is NSVisualEffectView || emptyGlass), !view.isHiddenOrHasHiddenAncestor { return true }
        return view.subviews.contains(where: hasVisibleToolbarBackdrop)
    }
    @MainActor private static func hasVisibleToolbarLine(_ view: NSView, in root: NSView, bottom: CGFloat) -> Bool {
        let frame = view.convert(view.bounds, to: root)
        let distance = root.isFlipped ? abs(frame.maxY - bottom) : abs(frame.minY - bottom)
        if !(view is NSControl), view.subviews.isEmpty, frame.width > 1,
           frame.height > 0, frame.height <= 1, distance < 1,
           !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0 { return true }
        return view.subviews.contains { hasVisibleToolbarLine($0, in: root, bottom: bottom) }
    }
    @MainActor static func observeToolbarWindow(_ window: NSWindow, phase: String) {
        guard ProcessInfo.processInfo.arguments.contains("--fullscreen-chrome"),
              window.frame.height > 0, window.frame.height < 200, window.frame.width >= 700,
              !toolbarFrames.contains(where: { $0["window"] as? Int == window.windowNumber && $0["phase"] as? String == phase }),
              let root = window.contentView else { return }
        let bottom = root.isFlipped ? root.bounds.maxY : root.bounds.minY
        let prepared = !hasVisibleToolbarBackdrop(root) && !hasVisibleToolbarLine(root, in: root, bottom: bottom)
        toolbarFrames.append(["window": window.windowNumber, "phase": phase,
            "parent": window.parent?.identifier?.rawValue ?? "none", "frame": NSStringFromRect(window.frame),
            "prepared": prepared])
    }
    @MainActor static func configureVerificationWindow(_ window: NSWindow, playback: Bool = false) {
        let args = ProcessInfo.processInfo.arguments
        guard ["--smoke-test", "--preview-smoke", "--accessibility-audit"].contains(where: args.contains) else { return }
        if playback {
            window.collectionBehavior = [.primary, .fullScreenNone, .stationary, .ignoresCycle]
            window.hidesOnDeactivate = false
            window.ignoresMouseEvents = true
        } else if !window.ignoresMouseEvents || window.alphaValue > 0.01 {
            park(window)
        }
    }
    /// Keeps verification windows offscreen while audit hosts follow the active Space.
    @MainActor static func park(_ window: NSWindow) {
        if window is AccessibilityAuditWindow {
            window.alphaValue = 1
        } else {
            window.alphaValue = ProcessInfo.processInfo.arguments.contains("--accessibility-audit") ? 0.01 : 0
        }
        window.ignoresMouseEvents = true
        if window is AccessibilityAuditWindow {
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
        } else { window.collectionBehavior = [.stationary, .ignoresCycle] }
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
    }
    @MainActor static func runAuditIfRequested(library: Library) async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--accessibility-audit"), args.indices.contains(i + 1) else { return }
        let destination = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        for window in NSApp.windows { park(window); window.orderOut(nil) }
        await pause(0.4)
        for window in NSApp.windows { park(window); window.orderOut(nil) }
        let hosted = AccessibilityAuditWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1320, height: 840), styleMask: [.titled], backing: .buffered, defer: false)
        hosted.title = "Flua Library Audit"
        hosted.isReleasedWhenClosed = false
        hosted.contentView = NSHostingView(rootView: LibraryView().environmentObject(library).frame(width: 1320, height: 840).preferredColorScheme(.dark))
        park(hosted)
        hosted.orderBack(nil)
        await pause(0.4)
        let libraryNames = [
            "Playback type: All", "Playback type: Animated", "Playback type: Still",
            "Display Mode: Mirrored", "Display Mode: Per Display", "Configure: Lock Screen", "Mirror all displays",
            "Rendering mode: Animated", "Rendering mode: Still", "Mirror Desktop and Lock Screen",
            "Hide Sidebar", "Search", "Category filter", "Color filter", "Motion filter", "Resolution filter", "Aspect filter",
            "Add favorite: Northern lights", "Add favorite: Deep space", "Wallpaper name", "Tags", "Category",
            "Color", "Motion intensity",
            "Speed", "Dim", "Previous in playlist", "Next in playlist", "Stop on selected displays", "Create playlist"
        ]
        var missing = await missingAuditNames(hosted.title, libraryNames)
        func requireAudit(_ failure: String, _ condition: () -> Bool) async {
            if !(await waitForAudit(condition)) { missing.append(failure) }
        }
        let auditTitle = "Flua Library Audit"
        let filterNames = ["Category", "Color", "Motion", "Resolution", "Aspect"]
        func filterValue(_ name: String) -> String? {
            auditElement(auditTitle, named: name + " filter").map { ax($0, kAXValueAttribute) }
        }
        for name in filterNames {
            await requireAudit(name + " filter must announce All") { filterValue(name) == "All" }
        }
        if let favorite = auditElement(auditTitle, named: "Add favorite: Northern lights") {
            if AXUIElementPerformAction(favorite, kAXPressAction as CFString) != .success {
                missing.append("Favorite accessibility action")
            }
            await requireAudit("Favorite action updates its accessibility name and saved state") {
                missingNames(auditTitle, ["Remove favorite: Northern lights"]).isEmpty
                    && library.state.item("aurora")?.favorite == true
            }
            if let remove = auditElement(auditTitle, named: "Remove favorite: Northern lights") {
                if AXUIElementPerformAction(remove, kAXPressAction as CFString) != .success {
                    missing.append("Remove favorite accessibility action")
                }
            }
            await requireAudit("Remove favorite updates its accessibility name and saved state") {
                missingNames(auditTitle, ["Add favorite: Northern lights"]).isEmpty
                    && library.state.item("aurora")?.favorite == false
            }
        } else { missing.append("Favorite accessibility target") }
        if let playlistLibrary = try? Library(root: destination.deletingLastPathComponent().appendingPathComponent("PlaylistControlValidation"), systemPlaybackEnabled: false),
           let key = playlistLibrary.screens.first.map(displayID) {
            // Keep the main audit's accessibility tree attached while testing another library.
            let playlistWindow = AccessibilityAuditWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1320, height: 840), styleMask: [.titled], backing: .buffered, defer: false)
            playlistWindow.title = "Flua Playlist Control Audit"
            playlistWindow.isReleasedWhenClosed = false
            playlistWindow.contentView = NSHostingView(rootView: LibraryView().environmentObject(playlistLibrary).frame(width: 1320, height: 840))
            park(playlistWindow)
            playlistWindow.orderBack(nil)
            defer { playlistWindow.close() }
            let auditTitle = playlistWindow.title
            playlistLibrary.tick?.invalidate()
            playlistLibrary.state.displayMode = "perDisplay"
            playlistLibrary.selectedDisplayIDs = [key]
            playlistLibrary.state.shuffle = false
            playlistLibrary.state.assign("ember", display: key)
            let desktop = playlistLibrary.state.displays[key]?.desktop
            func playlistControlEnabled(_ name: String) -> Bool? {
                guard let button = auditElement(auditTitle, named: name) else { return nil }
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &value) == .success else { return nil }
                return (value as? NSNumber)?.boolValue
            }
            func checkPlaylistControls(_ enabled: Bool, context: String, captureTo: URL? = nil) async {
                let controls = [("Previous in playlist", enabled), ("Next in playlist", enabled), ("Stop on selected displays", true)]
                for (name, expected) in controls {
                    await requireAudit(context + ": missing or incorrect availability of " + name) {
                        playlistControlEnabled(name) == expected
                    }
                }
                if let captureTo {
                    captureView(playlistWindow, to: captureTo)
                    let settled = await waitForAudit { controls.allSatisfy { playlistControlEnabled($0.0) == $0.1 } }
                    if !settled { missing.append(context + ": controls settle after snapshot") }
                }
            }
            await checkPlaylistControls(false, context: "Single wallpaper", captureTo: destination.deletingLastPathComponent().appendingPathComponent("Flua-transport-inactive.png"))
            playlistLibrary.surface = .lockScreen
            playlistLibrary.startPlaylist("ambient")
            await waitForNativePublication(playlistLibrary)
            await checkPlaylistControls(true, context: "Active Lock Screen playlist", captureTo: destination.deletingLastPathComponent().appendingPathComponent("Flua-transport-active.png"))
            playlistLibrary.togglePlaylistPause()
            await checkPlaylistControls(true, context: "Paused playlist")
            playlistLibrary.togglePlaylistPause()
            playlistLibrary.surface = .desktop
            await checkPlaylistControls(false, context: "Other surface has a playlist")
            playlistLibrary.surface = .lockScreen
            var controlsPassed = playlistLibrary.state.displays[key]?.lockScreen?.wallpaperID == "aurora"
                && playlistLibrary.state.displays[key]?.desktop == desktop
            for (name, expected) in [("Next in playlist", "ocean"), ("Previous in playlist", "aurora")] {
                let ready = await waitForAudit { playlistControlEnabled(name) == true }
                controlsPassed = controlsPassed && ready
                if let button = auditElement(auditTitle, named: name) {
                    controlsPassed = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success && controlsPassed
                } else { controlsPassed = false }
                let advanced = await waitForAudit {
                    playlistLibrary.state.displays[key]?.lockScreen?.wallpaperID == expected
                        && playlistLibrary.state.displays[key]?.desktop == desktop
                }
                controlsPassed = controlsPassed && advanced
            }
            if !controlsPassed { missing.append("Lock Screen playlist Previous/Next preserve Desktop") }
            playlistLibrary.state.nativePlayback[key] = true
            await requireAudit("Stop control is available") { playlistControlEnabled("Stop on selected displays") == true }
            if let stop = auditElement(auditTitle, named: "Stop on selected displays") {
                if AXUIElementPerformAction(stop, kAXPressAction as CFString) != .success {
                    missing.append("Stop accessibility action")
                }
            } else { missing.append("Stop accessibility target") }
            await checkPlaylistControls(false, context: "Stopped playlist with saved assignment")
            if playlistLibrary.state.displays[key]?.lockScreen?.playlistID != "ambient" {
                missing.append("Stop retains the saved playlist")
            }
            playlistLibrary.nativeSetupBusy = true
            await checkPlaylistControls(false, context: "Native setup busy")
            playlistLibrary.nativeSetupBusy = false
            if let error = playlistLibrary.error { missing.append("Lock Screen playlist verification: " + error) }
        } else { missing.append("Lock Screen playlist verification library") }
        let selectedBeforeSettings = library.selection
        let windowsBeforeSettings = NSApp.windows.count
        await requireAudit("Settings sidebar button") { auditElement(auditTitle, named: "Settings") != nil }
        if let settingsButton = auditElement(auditTitle, named: "Settings") {
            if AXUIElementPerformAction(settingsButton, kAXPressAction as CFString) != .success {
                missing.append("Open internal Settings action")
            }
        } else { missing.append("Settings sidebar button") }
        func settingsReady() -> Bool {
            library.section == "settings"
                && missingNames(auditTitle, ["Accent color", "Blocked tags", "Show window on startup"]).isEmpty
                && auditElement(auditTitle, named: "Set Wallpapers") == nil
                && auditElement(auditTitle, named: "Wallpaper name") == nil
                && auditElement(auditTitle, named: "Display mode") == nil
                && auditElement(auditTitle, named: "Shuffle playlists") == nil
        }
        await requireAudit("Settings replaces browsing, inspector and global controls", settingsReady)
        if NSApp.windows.count > windowsBeforeSettings { missing.append("Settings must not open another window") }
        captureView(hosted, to: destination.deletingLastPathComponent().appendingPathComponent("Flua-settings-navigation.png"))
        let settingsSnapshotSettled = await waitForAudit(settingsReady)
        if !settingsSnapshotSettled { missing.append("Settings controls settle after snapshot") }
        library.navigate(to: "all")
        missing += await missingAuditNames(auditTitle, ["Set Wallpapers", "Wallpaper name"])
        if library.selection != selectedBeforeSettings { missing.append("Settings preserves wallpaper selection") }
        library.filter.categories = ["Nature"]
        library.filter.colors = ["Green", "Purple"]
        library.filter.motions = ["Low"]
        library.filter.resolutions = ["4K"]
        library.filter.aspects = ["16:9"]
        let filterValues = Array(zip(filterNames, ["Nature", "Green, Purple", "Low", "4K", "16:9"]))
        for (name, expected) in filterValues {
            await requireAudit(name + " filter must announce " + expected) { filterValue(name) == expected }
        }
        library.clearFilters()
        await requireAudit("Cleared filters retain the inspector without duplicate tag buttons") {
            let names = spokenNames(titled: auditTitle)
            return filterNames.allSatisfy { filterValue($0) == "All" }
                && names.contains("Wallpaper name") && !names.contains(where: { $0.hasPrefix("Filter by ") })
        }
        library.query = "no-match"
        library.filterTag("ambient")
        library.blockTags("test")
        for window in NSApp.windows { park(window) }
        let resetNames = ["Clear search", "Clear filters", "Remove ambient filter"]
        missing += await missingAuditNames(hosted.title, resetNames)
        let settings = hosted
        library.section = "settings"
        let settingsNames = ["Accent color", "Blocked tags", "Block", "Unblock test", "Show in menu bar", "Hide from Dock"]
        missing += await missingAuditNames(settings.title, settingsNames)
        var startupControlPassed = await waitForAudit {
            checkboxValue(settings.title, named: "Show window on startup") == true
                && checkboxValue(settings.title, named: "Pause in Low Power Mode") == true
                && checkboxValue(settings.title, named: "Pause when battery is low") == false
        }
        for shown in [false, true] {
            if let checkbox = checkboxElement(settings.title, named: "Show window on startup") {
                startupControlPassed = AXUIElementPerformAction(checkbox, kAXPressAction as CFString) == .success && startupControlPassed
            } else {
                startupControlPassed = false
            }
            let saved = await waitForAudit {
                checkboxValue(settings.title, named: "Show window on startup") == shown
                    && (try? library.disk.load())?.showWindowOnStartup == shown
            }
            startupControlPassed = startupControlPassed && saved
        }
        if !startupControlPassed { missing.append("Startup window control saves both states") }
        func powerControlsReady(_ lowPower: Bool, _ lowBattery: Bool) -> Bool {
            let saved = try? library.disk.load()
            return saved?.pauseOnLowPower == lowPower && saved?.pauseOnLowBattery == lowBattery
                && checkboxValue(settings.title, named: "Pause in Low Power Mode") == lowPower
                && checkboxValue(settings.title, named: "Pause when battery is low") == lowBattery
        }
        var powerControlsPassed = true
        for (name, lowPower, lowBattery) in [("Pause in Low Power Mode", false, false),
                                             ("Pause when battery is low", false, true),
                                             ("Pause in Low Power Mode", true, true),
                                             ("Pause when battery is low", true, false)] {
            await requireAudit(name + " is available") {
                checkboxValue(settings.title, named: name) != nil && checkboxEnabled(settings.title, named: name) == true
            }
            if let checkbox = checkboxElement(settings.title, named: name) {
                powerControlsPassed = AXUIElementPerformAction(checkbox, kAXPressAction as CFString) == .success && powerControlsPassed
            } else {
                powerControlsPassed = false
            }
            let saved = await waitForAudit { powerControlsReady(lowPower, lowBattery) }
            powerControlsPassed = powerControlsPassed && saved
            captureView(settings, to: destination.deletingLastPathComponent().appendingPathComponent("Flua-settings-power-\(lowPower)-\(lowBattery).png"))
            let settled = await waitForAudit { powerControlsReady(lowPower, lowBattery) }
            if !settled { missing.append("Power controls settle after snapshot") }
        }
        if !powerControlsPassed { missing.append("Independent Low Power Mode and low battery controls") }
        await requireAudit("Hide from Dock while menu bar is shown") {
            checkboxValue(settings.title, named: "Show in menu bar") == true
                && checkboxValue(settings.title, named: "Hide from Dock") == false
                && checkboxEnabled(settings.title, named: "Hide from Dock") == true
        }
        library.state.setShowsMenuBar(false)
        await requireAudit("Hide from Dock while menu bar is hidden") {
            checkboxValue(settings.title, named: "Hide from Dock") == false
                && checkboxEnabled(settings.title, named: "Hide from Dock") == false
        }
        library.state.setShowsMenuBar(true)
        library.tick?.invalidate()
        library.state = .initial
        library.navigate(to: "all")
        library.selection = "aurora"
        library.surface = .desktop
        library.clearFilters()
        let enableTip = "Enable Low Battery Pause"
        let batterySettings = "Battery Settings…"
        let dismissTip = "Not Now"
        func press(_ name: String) {
            guard let target = auditElement(auditTitle, named: name),
                  AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
                missing.append("Press \(name)")
                return
            }
        }
        func tipReady() -> Bool { missingNames(auditTitle, [enableTip, batterySettings, dismissTip]).isEmpty }
        library.batteryPower = BatteryPower(hasInternalBattery: false, onBattery: false, lowPower: false, percentage: nil)
        library.applySelected()
        await requireAudit("An animated wallpaper on a Mac without a battery leaves the tip unoffered") {
            !library.nativeSetupBusy && library.state.batteryPauseTip == nil && !tipReady()
        }
        library.batteryPower = BatteryPower(hasInternalBattery: true, onBattery: false, lowPower: false, percentage: 99)
        library.setSurfaceMode(.still)
        library.applySelected()
        await requireAudit("Applying a Still wallpaper leaves the tip unoffered") {
            !library.nativeSetupBusy && library.state.batteryPauseTip == nil && !tipReady()
        }
        library.setSurfaceMode(.animated)
        library.applySelected()
        await requireAudit("Applying an animated wallpaper offers low-battery pause without enabling it") {
            !library.nativeSetupBusy && library.state.batteryPauseTip == .offered && !library.state.pauseOnLowBattery && tipReady()
        }
        press(batterySettings)
        await requireAudit("Battery Settings opens the battery controls without enabling a pause") {
            library.section == "settings" && library.state.batteryPauseTip == .dismissed
                && checkboxValue(auditTitle, named: "Pause whenever unplugged") == false
                && checkboxValue(auditTitle, named: "Pause when battery is low") == false
        }
        library.navigate(to: "all")
        library.state.batteryPauseTip = .offered
        await requireAudit("Dismiss action is available") { tipReady() }
        press(dismissTip)
        library.applySelected()
        await requireAudit("Dismissing the tip persists across later applications") {
            !library.nativeSetupBusy && (try? library.disk.load())?.batteryPauseTip == .dismissed && !tipReady()
        }
        library.state.batteryPauseTip = .offered
        await requireAudit("Enable action is available") { tipReady() }
        press(enableTip)
        await requireAudit("Opting in saves the low-battery rule and dismisses the tip") {
            (try? library.disk.load())?.pauseOnLowBattery == true && library.state.batteryPauseTip == .dismissed && !tipReady()
        }
        for screen in library.screens { library.state.nativePlayback[displayID(screen)] = true }
        library.batteryPower = BatteryPower(hasInternalBattery: true, onBattery: true, lowPower: false, percentage: 18)
        await requireAudit("The library announces a low-battery wallpaper pause") {
            auditElement(auditTitle, named: "Wallpaper paused · Battery at 18%") != nil
        }
        library.batteryPower = BatteryPower(hasInternalBattery: true, onBattery: false, lowPower: false, percentage: 18)
        await requireAudit("Plugging in clears the low-battery status") {
            library.batteryPauseStatus == nil && auditElement(auditTitle, named: "Wallpaper paused · Battery at 18%") == nil
        }
        let report: [String: Any] = ["passed": missing.isEmpty, "missing": missing]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: destination)
        }
        exit(missing.isEmpty ? 0 : 1)
    }
    @MainActor private static func missingAuditNames(_ title: String, _ required: [String]) async -> [String] {
        if await waitForAudit({ missingNames(title, required).isEmpty }) { return [] }
        let missing = missingNames(title, required)
        return missing.isEmpty ? ["Accessibility names did not settle in " + title] : missing
    }
    @MainActor private static func refreshAuditLayout() {
        for window in NSApp.windows where ["Flua Library Audit", "Flua Playlist Control Audit"].contains(window.title) {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }
    @discardableResult @MainActor private static func waitForAudit(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        var readySince: Date?
        while Date() < deadline {
            refreshAuditLayout()
            if condition() {
                if let readySince, Date().timeIntervalSince(readySince) >= 0.2 { return true }
                readySince = readySince ?? Date()
            } else { readySince = nil }
            await pause(0.05)
        }
        return false
    }
    @MainActor static func runPreviewSmokeIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--preview-smoke"), args.indices.contains(i + 1) else { return }
        if args.contains("--scroll-benchmark") {
            await runScrollBenchmark(destination: URL(fileURLWithPath: args[i + 1]))
            return
        }
        let destination = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var frameRates: [String: Double] = [:]
        var cpuUsage: [String: Double] = [:]
        var visibility: [String: String] = [:]
        for kind in AmbientSceneView.scenes.map(\.id) {
            let window = NSPanel(contentRect: NSRect(x: 120, y: 120, width: 640, height: 392), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            window.title = "Flua Scene Preview Benchmark — " + kind
            window.isReleasedWhenClosed = false
            configureVerificationWindow(window, playback: true)
            window.animationBehavior = .none
            let preview = AmbientSceneView(frame: NSRect(origin: .zero, size: NSSize(width: 640, height: 392)), scene: kind)
            window.contentView = preview
            window.orderBack(nil)
            await waitUntilVisible(window)
            visibility[kind] = "occlusion=\(window.occlusionState.rawValue) hidden=\(preview.isHiddenOrHasHiddenAncestor) rect=\(preview.visibleRect)"
            await pause(0.2)
            let initialFrames = preview.frameCount
            let cpuStart = processCPUTime()
            let start = CACurrentMediaTime()
            await pause(0.6)
            let duration = CACurrentMediaTime() - start
            frameRates[kind] = Double(preview.frameCount - initialFrames) / duration
            cpuUsage[kind] = (processCPUTime() - cpuStart) / duration * 100
            if args.contains("--preview-hold"), kind == AmbientSceneView.scenes.last?.id {
                await pause(30)
            }
            preview.isPaused = true
            window.close()
            await pause(0.1)
        }
        let report: [String: Any] = [
            "passed": frameRates.values.allSatisfy { $0 > 0 },
            "framesPerSecond": frameRates,
            "cpuPercentOfOneCore": cpuUsage,
            "visibility": visibility
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: destination)
            print(String(decoding: data, as: UTF8.self))
        }
        exit(frameRates.values.allSatisfy { $0 > 0 } ? 0 : 1)
    }
    @MainActor private static func runScrollBenchmark(destination: URL) async {
        let library = AppContext.library
        library.tick?.invalidate()
        await pause(0.2)
        for original in library.state.wallpapers {
            var copy = original
            copy.id += "-scroll-fixture"
            copy.title += " copy"
            library.state.wallpapers.append(copy)
            library.thumbnails[copy.id] = library.thumbnails[original.id]
        }
        let window = NSPanel(contentRect: NSRect(x: 10, y: 20, width: 1440, height: 900),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Flua Scroll Benchmark"
        window.isReleasedWhenClosed = false
        let thumbnails = ["contour", "dunes", "ink", "lanterns", "opal", "pelagic", "rain"].compactMap {
            Bundle.module.url(forResource: $0, withExtension: "png", subdirectory: "SceneAssets")
        }
        guard !thumbnails.isEmpty else { exit(1) }
        let root = NSHostingView(rootView: LibraryView(catalogLoader: ScrollCatalog(thumbnails: thumbnails))
            .environmentObject(library))
        window.contentView = root
        await pause(1)
        window.alphaValue = 1
        window.ignoresMouseEvents = true
        window.setFrameOrigin(NSPoint(x: 10, y: 20))
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        window.orderFrontRegardless()
        let ready = destination.appendingPathExtension("ready")
        let start = destination.appendingPathExtension("start")
        try? Data(String(window.windowNumber).utf8).write(to: ready)
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: start.path), Date() < deadline { await pause(0.05) }
        guard FileManager.default.fileExists(atPath: start.path) else { window.close(); exit(1) }
        func verticalScrolls(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView, scroll.hasVerticalScroller, scroll.bounds.width > 260 {
                return [scroll]
            }
            return view.subviews.flatMap(verticalScrolls(in:))
        }
        func scrollPhase(_ scroll: NSScrollView, distance: CGFloat = .greatestFiniteMagnitude) async -> [Double] {
            let began = CACurrentMediaTime()
            for step in 0..<360 {
                let clip = scroll.contentView
                let maximum = min(distance, max(0, (scroll.documentView?.bounds.height ?? 0) - clip.bounds.height))
                let phase = Double(step % 120) / 119
                clip.scroll(to: NSPoint(x: 0, y: maximum * (1 - cos(phase * 2 * .pi)) / 2))
                scroll.reflectScrolledClipView(clip)
                await pause(1.0 / 60)
            }
            return [began, CACurrentMediaTime()]
        }

        let scrolls = verticalScrolls(in: root)
        guard scrolls.count == 2 else { window.close(); exit(1) }
        var phases: [[Double]] = []
        for scroll in scrolls { phases.append(await scrollPhase(scroll)) }

        library.navigate(to: "downloads")
        let catalogDeadline = Date().addingTimeInterval(5)
        var discover = verticalScrolls(in: root).max { $0.bounds.width < $1.bounds.width }
        while (discover?.documentView?.bounds.height ?? 0) < 2000, Date() < catalogDeadline {
            await pause(0.05)
            discover = verticalScrolls(in: root).max { $0.bounds.width < $1.bounds.width }
        }
        guard let discover, (discover.documentView?.bounds.height ?? 0) >= 2000 else { window.close(); exit(1) }
        phases.append(await scrollPhase(discover, distance: 1800))
        capture(window, to: destination.deletingLastPathComponent().appendingPathComponent("discover.png"))
        if let data = try? JSONSerialization.data(withJSONObject: phases) { try? data.write(to: destination) }
        window.close()
        exit(0)
    }

    private struct ScrollCatalog: OnlineCatalogPageLoading {
        let thumbnails: [URL]

        func load(_ request: OnlineCatalogPageRequest) async throws -> OnlineCatalogPage {
            guard request.source == .nasaSVS,
                  let template = OnlineCatalog.items.first(where: { $0.sourceName == request.source.title }) else {
                return OnlineCatalogPage(items: [], nextCursor: nil)
            }
            let items = (0..<48).map { index in
                var item = template
                item.id = "scroll-clip-\(index)"
                item.title = "Sample Clip \(index)"
                item.thumbnailURL = URL(string: "https://svs.gsfc.nasa.gov/fixture/\(index).png")!
                if index.isMultiple(of: 4) { item.previewUnavailableReason = "Preview unavailable for this clip." }
                return item
            }
            return OnlineCatalogPage(items: items, nextCursor: nil)
        }

        func loadThumbnail(for item: OnlineWallpaper) async throws -> Data {
            let filename = item.thumbnailURL.deletingPathExtension().lastPathComponent
            guard let index = Int(filename), index >= 0, !thumbnails.isEmpty else { throw URLError(.badURL) }
            if index == 1 { throw URLError(.cannotDecodeContentData) }
            return try Data(contentsOf: thumbnails[index % thumbnails.count])
        }
    }
    private static func checkboxValue(_ title: String, named name: String) -> Bool? {
        checkboxAttribute(title, named: name, kAXValueAttribute)
    }
    private static func checkboxEnabled(_ title: String, named name: String) -> Bool? {
        checkboxAttribute(title, named: name, kAXEnabledAttribute)
    }
    private static func checkboxElement(_ title: String, named name: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let window = windows.first(where: { ax($0, kAXTitleAttribute) == title }) else { return nil }
        return findCheckbox(window, name, 0)
    }
    private static func checkboxAttribute(_ title: String, named name: String, _ attribute: String) -> Bool? {
        guard let box = checkboxElement(title, named: name) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(box, attribute as CFString, &value) == .success else { return nil }
        if let enabled = value as? Bool { return enabled }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }
    private static func findCheckbox(_ element: AXUIElement, _ name: String, _ depth: Int) -> AXUIElement? {
        if depth > 16 { return nil }
        if ["AXCheckBox", "AXSwitch"].contains(ax(element, kAXRoleAttribute)) {
            let label = ax(element, kAXDescriptionAttribute) + " " + ax(element, kAXTitleAttribute) + " " + ax(element, kAXTitleUIElementAttribute)
            if label.contains(name) { return element }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findCheckbox(child, name, depth + 1) { return found }
        }
        return nil
    }
    private static func auditElement(_ title: String, named name: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let window = windows.first(where: { ax($0, kAXTitleAttribute) == title }) else { return nil }
        func find(_ element: AXUIElement, _ depth: Int) -> AXUIElement? {
            guard depth <= 16 else { return nil }
            if ax(element, kAXDescriptionAttribute) == name || ax(element, kAXTitleAttribute) == name { return element }
            if ax(element, kAXRoleAttribute) == kAXStaticTextRole && ax(element, kAXValueAttribute) == name { return element }
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { return nil }
            for child in children {
                if let match = find(child, depth + 1) { return match }
            }
            return nil
        }
        return find(window, 0)
    }
    private static func missingNames(_ title: String, _ required: [String]) -> [String] {
        let names = spokenNames(titled: title)
        return required.filter { !names.contains($0) }
    }
    private static func spokenNames(titled title: String) -> Set<String> {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let window = windows.first(where: { ax($0, kAXTitleAttribute) == title }) else { return [] }
        var names: Set<String> = []
        let roles: Set<String> = ["AXButton", "AXTextField", "AXTextArea", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXComboBox"]
        func add(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { names.insert(trimmed) }
        }
        func visit(_ element: AXUIElement, _ depth: Int) {
            if depth > 16 { return }
            if roles.contains(ax(element, kAXRoleAttribute)) {
                add(ax(element, kAXDescriptionAttribute))
                add(ax(element, kAXTitleAttribute))
                add(ax(element, kAXHelpAttribute))
                add(ax(element, kAXTitleUIElementAttribute))
            }
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { return }
            for child in children { visit(child, depth + 1) }
        }
        visit(window, 0)
        return names
    }
    private static func ax(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return "" }
        if attribute == kAXTitleUIElementAttribute, CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() {
            let named = Unmanaged<AXUIElement>.fromOpaque(Unmanaged.passUnretained(value as AnyObject).toOpaque()).takeUnretainedValue()
            return ax(named, kAXValueAttribute) + " " + ax(named, kAXTitleAttribute) + " " + ax(named, kAXDescriptionAttribute)
        }
        let text = "\(value)".replacingOccurrences(of: "\n", with: " ")
        return text.count > 140 ? String(text.prefix(140)) : text
    }
    @MainActor private static func windowControlsVisible(_ window: NSWindow) -> Bool {
        [.closeButton, .miniaturizeButton, .zoomButton].allSatisfy { (kind: NSWindow.ButtonType) in
            guard let button = window.standardWindowButton(kind), button.window === window,
                  !button.isHiddenOrHasHiddenAncestor, !button.visibleRect.isEmpty else { return false }
            var ancestor: NSView? = button
            while let view = ancestor {
                if view.alphaValue <= 0.01 { return false }
                ancestor = view.superview
            }
            return true
        }
    }
    @MainActor private static func imageThumbnailLoadingCheck(in directory: URL) async throws -> Bool {
        let disk = try LibraryDisk(root: directory.appendingPathComponent("image-thumbnails"))
        let size = NSSize(width: 6144, height: 3456)
        let image = AmbientSceneView.thumbnail(scene: "ocean", size: size)
        let data = try png(image)
        try data.write(to: disk.assets.appendingPathComponent("wallpaper.png"))

        var state = LibraryState()
        state.wallpapers = (0..<48).map { index in
            Wallpaper(id: "image-\(index)", title: "Image \(index)", kind: "image", file: "wallpaper.png",
                      mediaFacts: MediaFacts(width: Int(size.width), height: Int(size.height), bytes: Int64(data.count)))
        }
        try disk.saveManifest(state)
        let started = CACurrentMediaTime()
        let library = try Library(root: disk.root, systemPlaybackEnabled: false)
        defer { library.tick?.invalidate() }

        var last = started
        var longestGap = 0.0
        while library.thumbnails.count < state.wallpapers.count, last - started < 20 {
            await pause(0.02)
            let now = CACurrentMediaTime()
            longestGap = max(longestGap, now - last)
            last = now
        }
        await library.finishCatalogWrites()
        return longestGap < 0.5 && library.thumbnails.count == state.wallpapers.count
            && library.disk.thumbnails.count == state.wallpapers.count
    }

    @MainActor static func runIfRequested(library: Library) async {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--startup-smoke"), args.indices.contains(i + 1), args.contains("--data-dir") {
            await pause(1)
            let window = NSApp.windows.first { $0.identifier?.rawValue == "library" }
            if args.contains("--fullscreen-chrome"), let window {
                let appearance = NSAppearance(named: args.contains("--fullscreen-light") ? .aqua : .darkAqua)
                NSApp.appearance = appearance
                window.appearance = appearance
                window.contentView?.appearance = appearance
                await pause(0.3)
                window.collectionBehavior.insert(.moveToActiveSpace)
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                await pause(0.3)
                if window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline && (window.styleMask.contains(.fullScreen) || !windowControlsVisible(window)) {
                        await pause(0.1)
                    }
                }
            }
            let visible = window?.isVisible == true
            let fullScreenPrimary = window?.collectionBehavior.contains(.fullScreenPrimary) == true
            let fullScreenNone = window?.collectionBehavior.contains(.fullScreenNone) == true
            let fullScreenEligible = fullScreenPrimary && !fullScreenNone
            let controlsVisible = visible && window.map(windowControlsVisible) == true
            let windowFrame = window.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] }
            let visibleFrame = window?.screen.map { [$0.visibleFrame.minX, $0.visibleFrame.minY, $0.visibleFrame.width, $0.visibleFrame.height] }
            var passed = visible == library.state.showWindowOnStartup
                && (!visible || (fullScreenEligible && controlsVisible))
            var report: [String: Any] = [
                "passed": passed,
                "windowVisible": visible,
                "showWindowOnStartup": library.state.showWindowOnStartup,
                "hidesDockIcon": library.state.hidesDockIcon,
                "activationPolicy": NSApp.activationPolicy().rawValue,
                "fullScreenPrimary": fullScreenPrimary,
                "fullScreenNone": fullScreenNone,
                "fullScreenEligible": fullScreenEligible,
                "windowControlsVisible": controlsVisible,
                "windowFrame": windowFrame as Any? ?? NSNull(),
                "screenVisibleFrame": visibleFrame as Any? ?? NSNull(),
                "isNativeFullScreen": window?.styleMask.contains(.fullScreen) == true
            ]
            if args.contains("--fullscreen-chrome"), let window, visible {
                // This opt-in check changes Spaces; ordinary smoke stays in the background.
                var enteredNotification = false
                var exitedNotification = false
                var transitionPrepared = false
                var transitionSamples = 0
                var transitionLineHidden = true
                let willEnterObserver = NotificationCenter.default.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { transitionPrepared = window.titlebarSeparatorStyle == .none }
                }
                let enterObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in MainActor.assumeIsolated { enteredNotification = true } }
                let exitObserver = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in MainActor.assumeIsolated { exitedNotification = true } }
                func checkTransitionLines() {
                    func check(_ root: NSView, bottom: CGFloat) {
                        transitionSamples += 1
                        transitionLineHidden = transitionLineHidden && !hasVisibleToolbarLine(root, in: root, bottom: bottom)
                    }
                    if let root = window.contentView?.superview {
                        check(root, bottom: root.convert(NSPoint(x: 0, y: window.contentLayoutRect.maxY), from: nil).y)
                    }
                    for chrome in window.childWindows ?? [] where !chrome.isSheet && chrome.frame.height < window.frame.height {
                        guard let root = chrome.contentView else { continue }
                        check(root, bottom: root.isFlipped ? root.bounds.maxY : root.bounds.minY)
                    }
                }
                defer {
                    NotificationCenter.default.removeObserver(willEnterObserver)
                    NotificationCenter.default.removeObserver(enterObserver)
                    NotificationCenter.default.removeObserver(exitObserver)
                }
                window.toggleFullScreen(nil)
                var deadline = Date().addingTimeInterval(5)
                while Date() < deadline && !enteredNotification {
                    checkTransitionLines()
                    await pause(0.1)
                }
                await pause(0.3)
                let entered = enteredNotification && window.styleMask.contains(.fullScreen)
                let chromeWindows = (window.childWindows ?? []).filter { !$0.isSheet }
                let backdropsHidden = !chromeWindows.isEmpty && chromeWindows.allSatisfy {
                    $0.contentView.map { !hasVisibleToolbarBackdrop($0) } == true
                }
                let separatorHidden = window.titlebarSeparatorStyle == .none
                    && !chromeWindows.isEmpty && chromeWindows.allSatisfy { $0.titlebarSeparatorStyle == .none }
                let toolbarVisible = window.toolbar?.isVisible == true
                let onActiveSpace = window.isOnActiveSpace
                let firstFrames = toolbarFrames.filter { $0["phase"] as? String == "draw" }
                let firstDrawPrepared = !firstFrames.isEmpty && firstFrames.allSatisfy { $0["prepared"] as? Bool == true }
                report["fullscreenEntered"] = entered
                report["fullscreenTransitionPrepared"] = transitionPrepared
                report["fullscreenTransitionSamples"] = transitionSamples
                report["fullscreenTransitionLineHidden"] = transitionLineHidden && transitionSamples > 0
                report["fullscreenBackdropsHidden"] = backdropsHidden
                report["fullscreenToolbarFrames"] = toolbarFrames
                report["fullscreenToolbarFirstDrawPrepared"] = firstDrawPrepared
                report["fullscreenSeparatorHidden"] = separatorHidden
                report["fullscreenToolbarVisible"] = toolbarVisible
                report["fullscreenWindowOnActiveSpace"] = onActiveSpace
                report["fullscreenAppActive"] = NSApp.isActive
                let snapshot = URL(fileURLWithPath: args[i + 1]).deletingPathExtension().appendingPathExtension("png")
                captureView(window, to: snapshot)
                var backgroundMatches = false
                var sidebarLineHidden = false
                if let chrome = chromeWindows.first {
                    let toolbarSnapshot = snapshot.deletingPathExtension().appendingPathExtension("toolbar.png")
                    captureView(chrome, to: toolbarSnapshot)
                    if let headerData = try? Data(contentsOf: toolbarSnapshot), let contentData = try? Data(contentsOf: snapshot),
                       let header = NSBitmapImageRep(data: headerData), let content = NSBitmapImageRep(data: contentData) {
                        func colorsMatch(_ first: NSColor?, _ second: NSColor?) -> Bool {
                            guard let a = first?.usingColorSpace(.sRGB), let b = second?.usingColorSpace(.sRGB) else { return false }
                            return abs(a.redComponent - b.redComponent) <= 2.0 / 255
                                && abs(a.greenComponent - b.greenComponent) <= 2.0 / 255
                                && abs(a.blueComponent - b.blueComponent) <= 2.0 / 255
                        }
                        let scale = CGFloat(header.pixelsWide) / chrome.frame.width
                        let contentScale = CGFloat(content.pixelsWide) / window.frame.width
                        backgroundMatches = [CGFloat(15), chrome.frame.width / 2, chrome.frame.width - 20].allSatisfy { x in
                            colorsMatch(header.colorAt(x: Int(x * scale), y: Int(10 * scale)),
                                content.colorAt(x: Int(x * contentScale), y: Int(10 * contentScale)))
                        }
                        let toolbarBottom = min(header.pixelsHigh, Int(chrome.frame.height * scale)) - 1
                        sidebarLineHidden = colorsMatch(header.colorAt(x: Int(15 * scale), y: toolbarBottom),
                            header.colorAt(x: Int(15 * scale), y: toolbarBottom - 3))
                    }
                }
                report["fullscreenBackgroundMatches"] = backgroundMatches
                report["fullscreenSidebarLineHidden"] = sidebarLineHidden
                if entered { window.toggleFullScreen(nil) }
                deadline = Date().addingTimeInterval(5)
                while Date() < deadline && (!exitedNotification || window.styleMask.contains(.fullScreen) || window.titlebarSeparatorStyle != .automatic || !windowControlsVisible(window)) {
                    await pause(0.1)
                }
                let restored = !window.styleMask.contains(.fullScreen)
                    && window.titlebarSeparatorStyle == .automatic && windowControlsVisible(window)
                report["windowedChromeRestored"] = restored
                report["stillFullscreen"] = window.styleMask.contains(.fullScreen)
                report["windowedSeparator"] = window.titlebarSeparatorStyle.rawValue
                passed = passed && entered && transitionPrepared && transitionLineHidden && transitionSamples > 0
                    && firstDrawPrepared && backdropsHidden && separatorHidden && toolbarVisible && restored && onActiveSpace
                    && backgroundMatches && sidebarLineHidden
                report["passed"] = passed
                if !args.contains("--fullscreen-observe") { window.close() }
            } else if args.contains("--fullscreen-chrome") {
                passed = false
                report["passed"] = false
            }
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: args[i + 1]))
            }
            if passed && args.contains("--fullscreen-chrome") && args.contains("--fullscreen-observe") { return }
            exit(passed ? 0 : 1)
        }
        guard !running, let i = args.firstIndex(of: "--smoke-test"), args.indices.contains(i + 1) else { return }
        running = true
        let out = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        var results: [String: Any] = [:]
        var failures: [String] = []
        results["systemPlayback"] = "Not exercised: saved assignments and provider descriptors are validated without OS integration."
        results["backgroundLaunch"] = !NSApp.isActive
        results["onlinePreviewFrameLayout"] = previewFrameLayoutPasses()
        let catalogSources = Set(OnlineCatalog.items.map(\.sourceName))
        let requiredCatalogSources = Set(["Dareful", "NASA SVS", "ISO Republic", "Cute Stock Footage",
            "Grand Canyon National Park", "Joshua Tree National Park"])
        results["onlineCatalogContract"] = OnlineCatalog.items.count == 6
            && Set(OnlineCatalog.items.map(\.id)).count == OnlineCatalog.items.count
            && catalogSources == requiredCatalogSources
            && OnlineCatalog.items.allSatisfy { (try? $0.validate()) != nil }
        let activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { failures.append("Smoke verification activated Flua") }
        }
        defer { NotificationCenter.default.removeObserver(activationObserver) }
        var expectingEditorSaveError = false
        let errorObservation = library.$error.compactMap { $0 }.sink {
            guard !expectingEditorSaveError else { return }
            failures.append("Unexpected library error: " + $0)
        }
        defer { errorObservation.cancel() }
        let originalWallpapers = library.screens.map { NSWorkspace.shared.desktopImageURL(for: $0) }
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            do {
                let quitWarning = "Your library changes are saved. The wallpaper refresh has 1 display update and 1 wallpaper edit pending."
                let quitAlert = AppDelegate.unfinishedWallpaperAlert(quitWarning)
                quitAlert.layout()
                park(quitAlert.window)
                captureView(quitAlert.window, to: out.appendingPathComponent("Flua-unfinished-wallpaper-updates.png"))
                results["unfinishedWallpaperAlert"] = quitAlert.informativeText == quitWarning && quitAlert.buttons.map(\.title) == ["Quit"]
            }
            let validation = try Library(root: out.appendingPathComponent("NativeValidation"), systemPlaybackEnabled: false)
            validation.tick?.invalidate()
            validation.applySelected()
            await waitForNativePublication(validation)
            results["nativeDescriptorValidation"] = validation.error == nil && !validation.nativeSetupBusy
                && validation.activity == "Validated saved wallpaper choices. System playback is disabled for verification."
                && validation.state.nativePlayback.isEmpty
            if let selectedID = validation.selected?.id {
                validation.state.wallpapers.removeAll { $0.id == selectedID }
                validation.applySavedNativeAssignments()
                await waitForNativePublication(validation)
                results["nativeDescriptorValidationRejectsMissing"] = validation.error?.contains("unavailable or blocked") == true
            }
            let mismatch = try Library(root: out.appendingPathComponent("NativeMismatch"))
            mismatch.tick?.invalidate()
            if NativeWallpaper.available, NativeWallpaper.catalogURL.resolvingSymlinksInPath() != mismatch.disk.catalog.resolvingSymlinksInPath() {
                mismatch.applySelected()
                await waitForNativePublication(mismatch)
                results["nativeCatalogMismatchRejected"] = mismatch.error?.contains("This build uses a different library") == true
                    && !mismatch.nativeSetupBusy && mismatch.state.nativePlayback.isEmpty
            }
            await pause(1)
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                window.setContentSize(NSSize(width: 1320, height: 840))
                park(window)
            }
            await pause(0.3)
            if let screen = library.screens.first {
                let key = displayID(screen)
                let original = library.state
                for mode in ["mirrored", "perDisplay"] {
                    var idle = original
                    idle.displayMode = mode
                    idle.interval = 300
                    if let playlist = idle.playlists.first {
                        idle.playlists[0].interval = 300
                        idle.assign("aurora", display: key, playlistID: playlist.id)
                    }
                    library.state = idle
                    library.applySavedNativeAssignments()
                    await waitForNativePublication(library)
                    var publications = 0
                    let observation = library.$state.dropFirst().sink { _ in publications += 1 }
                    library.advancePlaylists(force: false)
                    await waitForNativePublication(library)
                    observation.cancel()
                    results["idlePlaylistDoesNotPublish_" + mode] = publications == 0
                    if publications != 0 { failures.append("idlePlaylistDoesNotPublish_" + mode) }
                }
                library.state = original
                // A missing saved choice catches launch-time Apply before any system mutation.
                let launchDisk = library.disk
                let beforeLaunch = try launchDisk.load()
                var launchState = LibraryState.initial
                launchState.displayMode = "perDisplay"
                launchState.assign("aurora", display: key)
                launchState.wallpapers.removeAll { $0.id == "aurora" }
                launchState.nativePlayback[key] = true
                try launchDisk.save(launchState)
                let launched = try Library(root: launchDisk.root)
                launched.tick?.invalidate()
                await pause(0.2)
                results["launchDoesNotApplySavedWallpaper"] = NativeWallpaper.available
                    && NativeWallpaper.catalogURL.resolvingSymlinksInPath() == launchDisk.catalog.resolvingSymlinksInPath()
                    && launched.error == nil
                    && !launched.nativeSetupBusy
                    && launched.state.nativePlayback[key] == true
                    && launched.state.displays[key]?.desktop.wallpaperID == "aurora"
                try launchDisk.save(beforeLaunch)
                if results["launchDoesNotApplySavedWallpaper"] as? Bool != true {
                    failures.append("launchDoesNotApplySavedWallpaper")
                }
                let root = out.appendingPathComponent("LaunchRestoration", isDirectory: true)
                let disk = try LibraryDisk(root: root)
                var saved = LibraryState.initial
                saved.displayMode = "perDisplay"
                saved.assign("aurora", display: key)
                saved.nativePlayback[key] = false
                try disk.save(saved)
                let stopped = try Library(root: root)
                await pause(0.2)
                results["nativeStoppedSurvivesLaunch"] = stopped.state.nativePlayback[key] == false
                    && stopped.state.displays[key]?.desktop.wallpaperID == "aurora"
                stopped.tick?.invalidate()
                saved.nativePlayback[key] = true
                try disk.save(saved)
                let fallback = try Library(root: root)
                await pause(0.2)
                results["nativeUnavailableLaunchFallback"] = fallback.state.nativePlayback[key] == true
                let fallbackActivity = fallback.activity
                let catalogMismatch = NativeWallpaper.available
                    && NativeWallpaper.catalogURL.resolvingSymlinksInPath() != fallback.disk.catalog.resolvingSymlinksInPath()
                if catalogMismatch { fallback.stop() }
                let stoppedFallback = try disk.load()
                results["nativeCatalogMismatchStopPreservesIntent"] = catalogMismatch
                    && fallback.state.nativePlayback[key] == true
                    && fallback.state.displays[key]?.desktop.wallpaperID == "aurora"
                    && stoppedFallback.nativePlayback[key] == true
                    && stoppedFallback.displays[key]?.desktop.wallpaperID == "aurora"
                    && fallback.error?.contains("This build uses a different library") == true
                    && fallback.activity == fallbackActivity
                fallback.tick?.invalidate()
                for check in ["nativeStoppedSurvivesLaunch", "nativeUnavailableLaunchFallback", "nativeCatalogMismatchStopPreservesIntent"] {
                    if results[check] as? Bool != true { failures.append(check) }
                }
            }
            results["libraryVisibleOnLaunch"] = NSApp.windows.contains { $0.title == "Flua" && $0.isVisible }
            if results["libraryVisibleOnLaunch"] as? Bool != true { failures.append("libraryVisibleOnLaunch") }
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                results["libraryWindowChrome"] = window.titleVisibility == .hidden
                    && windowControlsVisible(window)
            }
            if results["libraryWindowChrome"] as? Bool != true { failures.append("libraryWindowChrome") }
            results["discoverSystemScrollers"] = verifySystemScrollers()
            if results["discoverSystemScrollers"] as? Bool != true { failures.append("discoverSystemScrollers") }
            results["inspectorSceneInteraction"] = await verifyInspectorInteraction(library: library)
            library.stop()
            results["responsiveImageThumbnailLoading"] = try await imageThumbnailLoadingCheck(in: out)
            if results["responsiveImageThumbnailLoading"] as? Bool != true { failures.append("responsiveImageThumbnailLoading") }
            let image = AmbientSceneView.thumbnail(scene: "ocean", size: NSSize(width: 640, height: 360))
            let imageURL = out.appendingPathComponent("sample.png")
            try png(image).write(to: imageURL)
            let videoURL = out.appendingPathComponent("sample.mov")
            try await Task.detached { try await makeVideo(videoURL) }.value
            let importPlaylist = library.state.playlists[0]
            library.section = "playlist:" + importPlaylist.id
            library.query = "no match"
            library.filter.source = "builtin"
            library.importMedia([imageURL, videoURL])
            let deadline = Date().addingTimeInterval(20)
            while library.importing && Date() < deadline { await pause(0.1) }
            results["importRevealsAdded"] = library.section == "all" && library.query.isEmpty && library.filter.activeCount == 0
                && library.selected?.file != nil && library.visible.contains { $0.id == library.selection }
                && library.state.playlist(importPlaylist.id)?.items == importPlaylist.items && library.importNotice != nil
            await pause(0.3)
            let thumbnailDeadline = Date().addingTimeInterval(5)
            while Date() < thumbnailDeadline,
                  (try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: library.disk.catalog))).items.contains(where: { $0.thumbnail == nil }) {
                await pause(0.05)
            }
            let thumbnailCatalog = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: library.disk.catalog))
            let thumbnailImages = thumbnailCatalog.items.compactMap { item -> Data? in
                guard let value = item.thumbnail, let url = URL(string: value), let data = try? Data(contentsOf: url),
                      NSImage(data: data) != nil else { return nil }
                return data
            }
            results["nativeCatalogThumbnails"] = thumbnailImages.count == thumbnailCatalog.items.count
                && Set(thumbnailImages).count >= 5
            if results["nativeCatalogThumbnails"] as? Bool != true { failures.append("nativeCatalogThumbnails") }
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                captureView(window, to: out.appendingPathComponent("Flua-added.png"))
            }
            let videos = library.state.wallpapers.filter { $0.kind == "video" }
            let images = library.state.wallpapers.filter { $0.kind == "image" }
            results["imageImport"] = images.count == 1
            results["videoImport"] = videos.count == 1
            if videos.count != 1 || images.count != 1 { throw LibraryError.unreadableMedia("smoke fixtures") }
            let exportedImageSource = library.disk.url(for: images[0])!
            let originalImageBytes = try Data(contentsOf: exportedImageSource)
            let imageExportDestination = out.appendingPathComponent("existing-image-export.png")
            let originalDestinationBytes = Data("previous export".utf8)
            try originalDestinationBytes.write(to: imageExportDestination)
            try ImageExport.copy(source: exportedImageSource, destination: imageExportDestination, savePanelAccepted: false)
            let cancelledExportPreservedDestination = try Data(contentsOf: imageExportDestination) == originalDestinationBytes
            try ImageExport.copy(source: exportedImageSource, destination: imageExportDestination, savePanelAccepted: true)
            results["imageExportCancellation"] = cancelledExportPreservedDestination
            results["imageExportReplacement"] = try Data(contentsOf: imageExportDestination) == originalImageBytes
            results["imageExportPreservesSource"] = try Data(contentsOf: exportedImageSource) == originalImageBytes
            for check in ["imageExportCancellation", "imageExportReplacement", "imageExportPreservesSource"] {
                if results[check] as? Bool != true { failures.append(check) }
            }
            let testWindow = NSPanel(contentRect: NSRect(x: 20, y: 20, width: 192, height: 108), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            testWindow.isReleasedWhenClosed = false
            testWindow.title = "Flua playback verification"
            configureVerificationWindow(testWindow, playback: true)
            testWindow.level = .normal
            testWindow.hidesOnDeactivate = false
            testWindow.ignoresMouseEvents = true
            let surface = MediaSurface(frame: NSRect(x: 0, y: 0, width: 192, height: 108))
            testWindow.contentView = surface
            defer { surface.cleanup(); testWindow.close() }
            let repairPreviewURL = out.appendingPathComponent("repair-preview.mov")
            let repairPreviewWallpaper = Wallpaper(id: "repair-preview", title: "Repair preview", kind: "video", file: repairPreviewURL.lastPathComponent)
            let repairPreview = SurfacePreview(wallpaper: repairPreviewWallpaper, url: repairPreviewURL, mode: .animated)
            let repairPreviewCoordinator = SurfacePreview.Coordinator()
            repairPreview.configure(surface, coordinator: repairPreviewCoordinator)
            let repairedPreviewURL = out.appendingPathComponent("repair-preview-repaired.mov")
            try FileManager.default.copyItem(at: library.disk.url(for: videos[0])!, to: repairedPreviewURL)
            var repairedPreviewWallpaper = repairPreviewWallpaper
            repairedPreviewWallpaper.file = repairedPreviewURL.lastPathComponent
            let repairedPreview = SurfacePreview(wallpaper: repairedPreviewWallpaper, url: repairedPreviewURL, mode: .animated)
            repairedPreview.configure(surface, coordinator: repairPreviewCoordinator)
            let repairedPreviewDeadline = Date().addingTimeInterval(5)
            while !surface.mediaReady && Date() < repairedPreviewDeadline { await pause(0.05) }
            results["sameIDAnimatedPreviewReloadedAfterRepair"] = surface.mediaReady
            surface.cleanup()
            try FileManager.default.removeItem(at: repairedPreviewURL)
            let stillRepairPreview = SurfacePreview(wallpaper: repairPreviewWallpaper, url: repairPreviewURL, mode: .still)
            let stillRepairCoordinator = SurfacePreview.Coordinator()
            stillRepairPreview.configure(surface, coordinator: stillRepairCoordinator)
            try FileManager.default.copyItem(at: library.disk.url(for: videos[0])!, to: repairedPreviewURL)
            let repairedStillPreview = SurfacePreview(wallpaper: repairedPreviewWallpaper, url: repairedPreviewURL, mode: .still)
            repairedStillPreview.configure(surface, coordinator: stillRepairCoordinator)
            let repairedStillDeadline = Date().addingTimeInterval(5)
            while !surface.showsStillImage && Date() < repairedStillDeadline { await pause(0.05) }
            results["sameIDStillPreviewReloadedAfterRepair"] = surface.showsStillImage
            surface.cleanup()
            surface.onError = { failures.append($0) }
            let video = videos[0]
            let copiedBytes = (try FileManager.default.attributesOfItem(atPath: library.disk.url(for: video)!.path)[.size] as? NSNumber)?.int64Value
            results["importFacts"] = video.mediaFacts?.width == 640 && video.mediaFacts?.height == 360
                && abs((video.mediaFacts?.sourceDuration ?? 0) - 1) < 0.05
                && video.mediaFacts?.bytes == copiedBytes
                && video.dateAdded != nil && video.color != "Unknown"
                && images[0].mediaFacts?.width == 640 && images[0].mediaFacts?.height == 360
                && images[0].mediaFacts?.sourceDuration == nil && images[0].dateAdded != nil
            let rotatedURL = out.appendingPathComponent("rotated.mov")
            try await Task.detached { try await makeVideo(rotatedURL, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)) }.value
            let rotated = await MediaInspection.load(url: rotatedURL, kind: "video")
            results["rotatedFacts"] = rotated.facts.width == 360 && rotated.facts.height == 640 && rotated.facts.aspect == "Portrait"
            let missing = await MediaInspection.load(url: out.appendingPathComponent("missing.mp4"), kind: "video")
            results["missingFacts"] = missing.facts.bytes == nil && !missing.facts.hasDimensions && missing.facts.sourceDuration == nil && missing.color == nil
            let legacyRoot = out.appendingPathComponent("legacy-library", isDirectory: true)
            let legacyDisk = try LibraryDisk(root: legacyRoot)
            try FileManager.default.copyItem(at: imageURL, to: legacyDisk.assets.appendingPathComponent("old.png"))
            var legacyState = LibraryState.initial
            legacyState.wallpapers.append(Wallpaper(id: "legacy-image", title: "Legacy", kind: "image", file: "old.png"))
            legacyState.wallpapers.append(Wallpaper(id: "legacy-missing", title: "Missing", kind: "video", file: "missing.mov"))
            try legacyDisk.save(legacyState)
            let legacyLibrary = try Library(root: legacyRoot)
            let backfillDeadline = Date().addingTimeInterval(10)
            while legacyLibrary.state.item("legacy-image")?.mediaFacts == nil && Date() < backfillDeadline { await pause(0.1) }
            results["legacyBackfill"] = legacyLibrary.state.item("legacy-image")?.mediaFacts?.width == 640
                && legacyLibrary.state.item("legacy-image")?.dateAdded == nil
                && legacyLibrary.state.item("legacy-image")?.color != "Unknown"
            let backfilledColor = legacyLibrary.state.item("legacy-image")?.color
            var staleDraft = legacyState.item("legacy-image")!
            staleDraft.metadata = SceneMetadata(details: "Edited before backfill finished")
            legacyLibrary.edit(staleDraft)
            results["staleEditPreservesFacts"] = legacyLibrary.state.item("legacy-image")?.mediaFacts?.width == 640
                && legacyLibrary.state.item("legacy-image")?.dateAdded == nil
                && legacyLibrary.state.item("legacy-image")?.color == backfilledColor
                && legacyLibrary.state.item("legacy-image")?.metadata?.details == staleDraft.metadata?.details
            var unknownColor = legacyLibrary.state.item("legacy-image")!
            unknownColor.metadata?.color = "Unknown"
            unknownColor.mediaFacts = nil
            legacyLibrary.state.wallpapers[legacyLibrary.state.wallpapers.firstIndex(where: { $0.id == unknownColor.id })!] = unknownColor
            legacyLibrary.backfillMetadata()
            let unknownBackfillDeadline = Date().addingTimeInterval(10)
            while legacyLibrary.state.item(unknownColor.id)?.mediaFacts == nil && Date() < unknownBackfillDeadline { await pause(0.1) }
            results["unknownColorBackfill"] = legacyLibrary.state.item(unknownColor.id)?.mediaFacts?.width == 640
                && legacyLibrary.state.item(unknownColor.id)?.color == "Unknown"
            legacyLibrary.tick?.invalidate()
            surface.configure(video, url: library.disk.url(for: video))
            testWindow.orderBack(nil)
            results["videoPreviewWindowVisible"] = await waitUntilVisible(testWindow)
            await pause(0.8)
            results["videoReady"] = surface.mediaReady
            results["previewWindowOcclusion"] = testWindow.occlusionState.rawValue
            results["previewWindowOnActiveSpace"] = testWindow.isOnActiveSpace
            results["previewAppActive"] = NSApp.isActive
            results["previewVisibleRect"] = NSStringFromRect(surface.visibleRect)
            results["videoPlaying"] = surface.playbackRate > 0
            var times: [Double] = []
            var visibility: [String] = []
            for _ in 0..<16 {
                await pause(0.15)
                times.append(surface.playbackTime)
                visibility.append("\(testWindow.occlusionState.rawValue) hidden=\(surface.isHiddenOrHasHiddenAncestor) rect=\(surface.visibleRect)")
            }
            results["videoVisibility"] = visibility
            results["videoTimes"] = times
            results["videoLooped"] = zip(times, times.dropFirst()).contains { $1 < $0 - 0.2 }
            surface.setPaused(true)
            let pausedTime = surface.playbackTime
            await pause(0.5)
            results["videoPaused"] = abs(surface.playbackTime - pausedTime) < 0.08 && surface.playbackRate == 0
            surface.setPaused(false)
            let resumeDeadline = Date().addingTimeInterval(2)
            while surface.playbackRate == 0 && Date() < resumeDeadline { await pause(0.05) }
            results["videoResumed"] = surface.playbackRate > 0
            surface.isHidden = true
            await pause(0.2)
            let hiddenVideoTime = surface.playbackTime
            await pause(0.2)
            results["hiddenVideoPreviewPaused"] = surface.playbackRate == 0 && abs(surface.playbackTime - hiddenVideoTime) < 0.08
            surface.isHidden = false
            var resumeSamples: [[String: Any]] = []
            let hiddenResumeDeadline = Date().addingTimeInterval(3)
            while Date() < hiddenResumeDeadline {
                resumeSamples.append(["rate": surface.playbackRate, "ready": surface.mediaReady,
                    "occlusion": testWindow.occlusionState.rawValue, "hidden": surface.isHiddenOrHasHiddenAncestor,
                    "visibleRect": NSStringFromRect(surface.visibleRect)])
                if surface.playbackRate > 0 { break }
                await pause(0.05)
            }
            results["hiddenVideoResumeSamples"] = resumeSamples
            results["hiddenVideoPreviewResumed"] = surface.playbackRate > 0
            for check in ["hiddenVideoPreviewPaused", "hiddenVideoPreviewResumed"] {
                if results[check] as? Bool != true { failures.append(check) }
            }
            surface.setPaused(true)
            let beforeAdjustment = surface.playbackTime
            var adjusted = video
            adjusted.speed = 1.5
            adjusted.dimming = 0.3
            surface.updateParameters(adjusted)
            results["liveAdjustmentPreservesTime"] = abs(surface.playbackTime - beforeAdjustment) < 0.03
            surface.setPaused(false)
            var adjustmentSamples: [[String: Any]] = []
            let adjustmentDeadline = Date().addingTimeInterval(3)
            while Date() < adjustmentDeadline {
                adjustmentSamples.append(["rate": surface.playbackRate, "ready": surface.mediaReady,
                    "occlusion": testWindow.occlusionState.rawValue, "hidden": surface.isHiddenOrHasHiddenAncestor,
                    "visibleRect": NSStringFromRect(surface.visibleRect)])
                if abs(surface.playbackRate - 1.5) < 0.01 { break }
                await pause(0.05)
            }
            results["liveAdjustmentSamples"] = adjustmentSamples
            results["liveAdjustmentSpeed"] = abs(surface.playbackRate - 1.5) < 0.01
            capture(testWindow, to: out.appendingPathComponent("Flua-video-playback.png"))
            let information = try await VideoInformation.load(videoURL)
            results["videoInformation"] = information.width == 640 && information.height == 360 && abs(information.duration - 1) < 0.05
            var edited = video
            edited.videoEdit = VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.5, quality: "medium")
            edited.metadata = SceneMetadata(details: "Portable test scene", category: "Abstract", creditTitle: "Flua", creditURL: "", color: "Purple", motion: "High")
            edited.tags = "test, portable"
            surface.configure(edited, url: library.disk.url(for: edited))
            await pause(0.4)
            var trimmedTimes: [Double] = []
            for _ in 0..<12 { await pause(0.1); trimmedTimes.append(surface.playbackTime) }
            results["trimmedTimes"] = trimmedTimes
            results["trimmedPlayback"] = trimmedTimes.allSatisfy { $0 >= 0.24 && $0 <= 0.77 } && zip(trimmedTimes, trimmedTimes.dropFirst()).contains { $1 < $0 - 0.1 }
            testWindow.orderBack(nil)
            results["scenePreviewWindowVisible"] = await waitUntilVisible(testWindow)
            for kind in ["image", "aurora", "cosmos", "ocean", "ember", "ink", "dunes", "contour", "opal", "pelagic", "lanterns", "rain"] {
                let w = kind == "image" ? images[0] : library.state.wallpapers.first { $0.kind == kind }!
                surface.configure(w, url: library.disk.url(for: w))
                await pause(0.15)
                results["render_" + kind] = surface.subviews.count > 0 || (surface.layer?.sublayers?.count ?? 0) > 0
                if let scene = surface.subviews.compactMap({ $0 as? AmbientSceneView }).first {
                    let frames = scene.frameCount
                    let firstPixels = await scene.frameChecksum()
                    await pause(0.2)
                    if scene.previewError != nil || scene.frameCount <= frames { failures.append("Animated preview: " + kind) }
                    if SceneDrawing.artworkScenes.contains(kind) {
                        let laterPixels = await scene.frameChecksum()
                        let moves = firstPixels != nil && laterPixels != nil && firstPixels != laterPixels
                        results["scenePixelMotion_" + kind] = moves
                        if !moves { failures.append("Rendered scene pixels must animate: " + kind) }
                        capture(testWindow, to: out.appendingPathComponent("Flua-scene-" + kind + ".png"))
                    }
                }
            }
            weak let releasedScene = surface.subviews.compactMap { $0 as? AmbientSceneView }.first
            if let scene = releasedScene {
                let frames = scene.frameCount
                let start = CACurrentMediaTime()
                let cpuStart = processCPUTime()
                await pause(0.6)
                results["scenePreviewFPS"] = Double(scene.frameCount - frames) / (CACurrentMediaTime() - start)
                results["scenePreviewCPUPercent"] = (processCPUTime() - cpuStart) / (CACurrentMediaTime() - start) * 100
                results["scenePreviewVisibility"] = "\(testWindow.occlusionState.rawValue) hidden=\(scene.isHiddenOrHasHiddenAncestor) rect=\(surface.visibleRect)"
                results["scenePreviewAnimated"] = scene.frameCount > frames + 2
                surface.setPaused(true)
                await pause(0.1)
                let paused = scene.frameCount
                await pause(0.2)
                results["scenePreviewPaused"] = scene.frameCount == paused
                surface.setPaused(false)
                scene.isHidden = true
                await pause(0.1)
                let hidden = scene.frameCount
                await pause(0.2)
                results["scenePreviewHidden"] = scene.frameCount == hidden
                scene.isHidden = false
                await pause(0.2)
                results["scenePreviewResumed"] = scene.frameCount > hidden
                testWindow.orderOut(nil)
                await pause(0.2)
                let occluded = scene.frameCount
                await pause(0.2)
                results["scenePreviewWindowHidden"] = scene.frameCount == occluded
                testWindow.orderBack(nil)
                results["scenePreviewReshownWindowVisible"] = await waitUntilVisible(testWindow)
                await pause(0.3)
                results["scenePreviewWindowResumed"] = scene.frameCount > occluded
            }
            surface.cleanup()
            await pause(0.1)
            results["scenePreviewReleased"] = releasedScene == nil
            for check in ["scenePreviewAnimated", "scenePreviewPaused", "scenePreviewHidden", "scenePreviewResumed", "scenePreviewReleased", "scenePreviewWindowHidden", "scenePreviewWindowResumed"] {
                if results[check] as? Bool != true { failures.append(check) }
            }
            let previousSelection = library.selection
            let previousSurface = library.surface
            let previousLinked = library.surfacesLinked
            library.surface = .desktop
            let previousDesktopMode = library.surfaceMode ?? .animated
            library.surface = .lockScreen
            let previousLockScreenMode = library.surfaceMode ?? .animated
            library.surface = previousSurface
            if previousLinked { library.setSurfacesLinked(false) }
            testWindow.setContentSize(NSSize(width: 380, height: 900))
            testWindow.contentView = NSHostingView(rootView: InspectorView().environmentObject(library))
            library.selection = video.id
            library.surface = .desktop
            var coverVideo = video
            coverVideo.videoEdit = VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.1)
            library.edit(coverVideo)
            library.setSurfaceMode(.still)
            results["inspectorPreviewWindowVisible"] = await waitUntilVisible(testWindow)
            func inspectorPreview() -> MediaSurface? {
                func find(_ view: NSView) -> MediaSurface? {
                    if let surface = view as? MediaSurface { return surface }
                    for child in view.subviews {
                        if let surface = find(child) { return surface }
                    }
                    return nil
                }
                return testWindow.contentView.flatMap(find)
            }
            func inspectorDiagnostics() -> [String: Any] {
                let preview = inspectorPreview()
                return ["occlusion": testWindow.occlusionState.rawValue, "windowFrame": NSStringFromRect(testWindow.frame),
                    "appActive": NSApp.isActive, "holdsStill": preview?.holdsStill ?? false,
                    "rate": preview?.playbackRate ?? -1, "visibleRect": preview.map { NSStringFromRect($0.visibleRect) } ?? "missing",
                    "hidden": preview?.isHiddenOrHasHiddenAncestor ?? true, "scenePaused": preview?.sceneIsPaused ?? true,
                    "frames": preview?.sceneFrameCount ?? -1,
                    "screenRect": preview.map { NSStringFromRect(testWindow.convertToScreen($0.convert($0.bounds, to: nil))) } ?? "missing",
                    "screenVisibleFrame": testWindow.screen.map { NSStringFromRect($0.visibleFrame) } ?? "missing"]
            }
            var previewConfiguration = coverVideo
            previewConfiguration.speed = 1.5
            previewConfiguration.dimming = 0.2
            library.editConfiguration(previewConfiguration)
            var previewDeadline = Date().addingTimeInterval(5)
            while inspectorPreview()?.showsStillImage != true && Date() < previewDeadline { await pause(0.05) }
            let videoStillPreview = inspectorPreview()
            results["inspectorVideoStillPreview"] = videoStillPreview?.holdsStill == true && videoStillPreview?.showsStillImage == true
            results["inspectorPreviewOnScreen"] = videoStillPreview.flatMap { preview in
                testWindow.screen?.visibleFrame.contains(testWindow.convertToScreen(preview.convert(preview.bounds, to: nil)))
            } == true
            results["inspectorVideoStillFrameClamped"] = stillFrameTime(edit: coverVideo.videoEdit,
                duration: coverVideo.mediaFacts?.sourceDuration) == 0.25
            capture(testWindow, to: out.appendingPathComponent("Flua-inspector-video-still.png"))
            library.surface = .desktop
            library.setSurfaceMode(.still)
            library.surface = .lockScreen
            library.setSurfaceMode(.animated)
            await pause(0.3)
            let lockScreenAnimated = inspectorPreview()?.holdsStill == false && library.surfaceMode == .animated
            library.surface = .desktop
            await pause(0.3)
            let desktopStillRemains = inspectorPreview()?.holdsStill == true && library.surfaceMode == .still
            library.surface = .lockScreen
            library.setSurfaceMode(.still)
            await pause(0.3)
            results["inspectorSurfaceModesIndependent"] = lockScreenAnimated && desktopStillRemains
                && inspectorPreview()?.holdsStill == true
            library.surface = .desktop
            library.setSurfaceMode(.still)
            library.setSurfaceMode(.animated)
            previewDeadline = Date().addingTimeInterval(3)
            while (inspectorPreview()?.playbackRate ?? 0) <= 0 && Date() < previewDeadline { await pause(0.05) }
            results["inspectorVideoPreviewResumed"] = inspectorPreview()?.holdsStill == false && (inspectorPreview()?.playbackRate ?? 0) > 0
            results["inspectorVideoResumeDiagnostics"] = inspectorDiagnostics()
            let resumedVideoTime = inspectorPreview()?.playbackTime ?? 0
            await pause(0.12)
            results["inspectorVideoTimeAdvancesAfterResume"] = (inspectorPreview()?.playbackTime ?? 0) > resumedVideoTime + 0.02
            capture(testWindow, to: out.appendingPathComponent("Flua-inspector-video-animated.png"))
            library.selection = "aurora"
            library.setSurfaceMode(.still)
            await pause(0.4)
            let sceneStillPreview = inspectorPreview()
            results["inspectorSceneStillPreview"] = sceneStillPreview?.holdsStill == true && sceneStillPreview?.showsStillImage == true
            capture(testWindow, to: out.appendingPathComponent("Flua-inspector-scene-still.png"))
            library.setSurfaceMode(.animated)
            let sceneFramesBeforeResume = sceneStillPreview?.sceneFrameCount ?? 0
            await pause(0.4)
            let sceneFramesAfterResume = sceneStillPreview?.sceneFrameCount ?? 0
            results["inspectorSceneFrameProgress"] = sceneFramesAfterResume > sceneFramesBeforeResume + 2
            results["inspectorScenePreviewResumed"] = sceneStillPreview?.holdsStill == false
                && sceneStillPreview?.sceneIsPaused == false && sceneFramesAfterResume > sceneFramesBeforeResume + 2
            results["inspectorSceneResumeDiagnostics"] = inspectorDiagnostics()
            capture(testWindow, to: out.appendingPathComponent("Flua-inspector-scene-animated.png"))
            library.selection = previousSelection
            library.edit(video)
            library.editConfiguration(video)
            library.surface = .desktop
            library.setSurfaceMode(previousDesktopMode)
            library.surface = .lockScreen
            library.setSurfaceMode(previousLockScreenMode)
            if previousLinked { library.setSurfacesLinked(true) }
            library.surface = previousSurface
            for check in ["inspectorPreviewWindowVisible", "inspectorVideoStillPreview", "inspectorVideoStillFrameClamped", "inspectorSurfaceModesIndependent", "inspectorVideoPreviewResumed", "inspectorVideoTimeAdvancesAfterResume", "inspectorSceneStillPreview", "inspectorSceneFrameProgress", "inspectorScenePreviewResumed"] {
                if results[check] as? Bool != true { failures.append(check) }
            }
            testWindow.close()
            let exported = out.appendingPathComponent("trimmed.mp4")
            let exportSession = try await VideoTools.exporter(source: videoURL, edit: edited.videoEdit!)
            try await VideoTools.export(exportSession, source: videoURL, destination: exported)
            let exportedInfo = try await VideoInformation.load(exported)
            results["trimmedExport"] = abs(exportedInfo.duration - 0.5) < 0.06 && !exportedInfo.hasAudio
            let sourceWithAudio = try await makeAudioVideo(video: videoURL, directory: out)
            let audioSourceInfo = try await VideoInformation.load(sourceWithAudio)
            let audioSourceBytes = try Data(contentsOf: sourceWithAudio)
            let silentEdit = VideoEdit(start: 0.25, end: 0.75, quality: "medium")
            let silent = out.appendingPathComponent("silent.mp4")
            try await VideoTools.export(VideoTools.exporter(source: sourceWithAudio, edit: silentEdit), source: sourceWithAudio, destination: silent)
            let silentInfo = try await VideoInformation.load(silent)
            // Exported wallpaper video carries no audio track even when the source has one.
            let preservedAudioSource = try Data(contentsOf: sourceWithAudio) == audioSourceBytes
            results["silentExport"] = audioSourceInfo.hasAudio && !silentInfo.hasAudio && abs(silentInfo.duration - 0.5) < 0.08 && preservedAudioSource
            let thumbnail = try await VideoTools.thumbnail(source: videoURL, time: 0.5)
            results["thumbnailExport"] = NSImage(data: thumbnail) != nil
            let sourceBeforeStill = try Data(contentsOf: videoURL)
            let stillTime = stillFrameTime(edit: VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.1), duration: information.duration)
            let stillFrame = try await VideoTools.thumbnail(source: videoURL, time: stillTime)
            surface.configure(video, url: videoURL, mode: .still, stillImage: NSImage(data: stillFrame))
            await pause(0.2)
            results["stillHeld"] = surface.holdsStill && surface.showsStillImage && surface.playbackRate == 0 && !surface.mediaReady
            surface.setPaused(false)
            results["stillIgnoresResume"] = surface.holdsStill && surface.playbackRate == 0
            results["stillPreservesSource"] = try Data(contentsOf: videoURL) == sourceBeforeStill
            do { _ = try VideoTools.range(VideoEdit(start: 2, end: 1), duration: 1); results["rejectInvalidTrim"] = false }
            catch { results["rejectInvalidTrim"] = true }
            do { try await VideoTools.export(exportSession, source: videoURL, destination: videoURL); results["preserveSourceOnExport"] = false }
            catch { results["preserveSourceOnExport"] = FileManager.default.fileExists(atPath: videoURL.path) }
            var attributedVideo = edited
            let longLicenseNotice = String(repeating: "a", count: WallpaperSourceAttribution.maximumModificationNoticeCount)
            let catalogItem = OnlineCatalog.items.first { $0.id == "dareful-koolau-mountains-aerial" }!
            var packageAttribution = catalogItem.attribution
            packageAttribution.modificationNotice = longLicenseNotice
            attributedVideo.sourceAttribution = packageAttribution
            _ = library.edit(attributedVideo)
            let packageURL = out.appendingPathComponent("Portable.flua", isDirectory: true)
            try await Library.exportPackage(attributedVideo, source: videoURL, destination: packageURL)
            let manifestURL = packageURL.appendingPathComponent("manifest.json")
            var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
            let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            results["packageBundleVersion"] = bundleVersion != nil && manifest["createdBy"] as? String == bundleVersion.map { "Flua \($0)" }
            var oversizedPackage = attributedVideo
            oversizedPackage.metadata?.details = String(repeating: "a", count: 1_024 * 1_024)
            let rejectedPackageURL = out.appendingPathComponent("Rejected.flua", isDirectory: true)
            let rejectedOversizedManifest: Bool
            do {
                try await Library.exportPackage(oversizedPackage, source: videoURL, destination: rejectedPackageURL)
                rejectedOversizedManifest = false
            } catch ScenePackageError.invalidExport(let detail) {
                rejectedOversizedManifest = detail.contains("manifest is larger than 1 MB")
            }
            let outputNames = try FileManager.default.contentsOfDirectory(atPath: out.path)
            results["packageRejectionCleanup"] = rejectedOversizedManifest
                && !outputNames.contains(rejectedPackageURL.lastPathComponent)
                && !outputNames.contains { $0.hasPrefix(".flua-package-") }
            let quitPackageExport = try await verifyPackageExportShutdown(wallpaper: attributedVideo, source: videoURL, output: out)
            results["quitPackageExport"] = quitPackageExport
            if !quitPackageExport { failures.append("quitPackageExport") }
            manifest["width"] = 99999
            manifest["height"] = 99999
            manifest["duration"] = 99999
            manifest["dateAdded"] = 0
            manifest["fileSize"] = 99999
            try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
            library.importMedia([packageURL])
            let packageDeadline = Date().addingTimeInterval(20)
            while library.importing && Date() < packageDeadline { await pause(0.1) }
            results["packageRoundTrip"] = library.state.wallpapers.contains {
                $0.id != video.id && $0.kind == "video" && $0.tags == edited.tags && $0.metadata == edited.metadata
                    && $0.sourceAttribution?.catalogItemID == attributedVideo.sourceAttribution?.catalogItemID
                    && $0.sourceAttribution?.creator == "Joel Holland"
                    && $0.sourceAttribution?.licenseURL == "https://creativecommons.org/licenses/by/4.0/"
                    && $0.sourceAttribution?.modificationNotice?.hasPrefix(longLicenseNotice) == true
                    && $0.sourceAttribution?.modificationNotice?.contains("exported without audio") == true
                    && $0.color == "Purple" && $0.motion == "High" && $0.dateAdded != nil
                    && $0.mediaFacts?.width == exportedInfo.width && abs(($0.mediaFacts?.sourceDuration ?? 0) - 0.5) < 0.06
            }
            results["attributedPackageVariant"] = library.state.wallpapers.filter {
                $0.sourceAttribution?.catalogItemID == attributedVideo.sourceAttribution?.catalogItemID
            }.count == 2
            results["catalogDownloadProvenance"] = try await verifyCatalogDownloadProvenance(
                item: catalogItem, packageURL: packageURL, sourceURL: videoURL, output: out)
            var unclassified = edited
            unclassified.tags = "unknown-color"
            unclassified.metadata?.color = "Unknown"
            let unknownPackageURL = out.appendingPathComponent("UnknownColor.flua", isDirectory: true)
            try await Library.exportPackage(unclassified, source: videoURL, destination: unknownPackageURL)
            library.importMedia([unknownPackageURL])
            let unknownPackageDeadline = Date().addingTimeInterval(20)
            while library.importing && Date() < unknownPackageDeadline { await pause(0.1) }
            results["unknownColorRoundTrip"] = library.state.wallpapers.contains {
                $0.tags == unclassified.tags && $0.color == "Unknown" && $0.metadata == unclassified.metadata
            }
            let beforeCancel = library.state.item(edited.id)!
            let cancelModel = VideoEditorModel(wallpaper: beforeCancel, source: library.disk.url(for: edited)!, library: library)
            while cancelModel.info == nil && cancelModel.error == nil { await pause(0.1) }
            cancelModel.draft.videoEdit?.start = 0.3
            cancelModel.close()
            results["editorCancel"] = library.state.item(edited.id)?.videoEdit == beforeCancel.videoEdit
            let saveEditorWindow = VideoEditorWindow(wallpaper: edited, source: library.disk.url(for: edited)!, library: library)
            let saveModel = saveEditorWindow.model
            while saveModel.info == nil && saveModel.error == nil { await pause(0.1) }
            saveModel.draft.videoEdit?.start = 0.4
            saveModel.draft.videoEdit?.thumbnail = 0.45
            var newer = library.state.item(edited.id)!
            newer.title = "Renamed while editing"
            newer.favorite.toggle()
            newer.tags = "editor regression"
            newer.speed = 1.5
            newer.dimming = 0.3
            newer.fit.toggle()
            library.edit(newer)
            saveModel.save()
            var expected = newer
            expected.videoEdit = saveModel.draft.videoEdit
            let persistedEditorSave = try library.disk.load().item(edited.id)
            results["editorPreservesNewerEdits"] = library.state.item(edited.id) == expected
                && persistedEditorSave == expected
            let editorSourcePreserved = try Data(contentsOf: videoURL) == Data(contentsOf: library.disk.url(for: edited)!)
            results["editorSave"] = library.state.item(edited.id)?.videoEdit?.start == 0.4 && editorSourcePreserved
            await pause(0.5)
            let editorManifestURL = library.disk.manifest
            let previousManifest = try Data(contentsOf: editorManifestURL)
            let previousThumbnail = library.thumbnails[edited.id]
            try FileManager.default.removeItem(at: editorManifestURL)
            try FileManager.default.createDirectory(at: editorManifestURL, withIntermediateDirectories: false)
            var manifestRestored = false
            defer {
                if !manifestRestored {
                    try? FileManager.default.removeItem(at: editorManifestURL)
                    try? previousManifest.write(to: editorManifestURL, options: .atomic)
                }
            }
            saveModel.draft.videoEdit?.start = 0.5
            saveModel.draft.videoEdit?.thumbnail = 0.55
            expectingEditorSaveError = true
            saveModel.save()
            expectingEditorSaveError = false
            let failedSaveKeepsDraft = saveModel.error != nil && saveModel.status.isEmpty
                && saveModel.draft.videoEdit?.start == 0.5 && saveModel.draft.videoEdit?.thumbnail == 0.55
                && library.state.item(edited.id) == expected
            saveEditorWindow.window.orderBack(nil)
            await pause(0.5)
            let editorFailureScreenshot = out.appendingPathComponent("Flua-editor-save-failure.png")
            captureView(saveEditorWindow.window, to: editorFailureScreenshot)
            results["editorSaveFailureWindowVisible"] = saveEditorWindow.window.isVisible
                && saveModel.error != nil && FileManager.default.fileExists(atPath: editorFailureScreenshot.path)
            await pause(0.5)
            let failedSaveKeepsThumbnail = library.thumbnails[edited.id] === previousThumbnail
            try FileManager.default.removeItem(at: editorManifestURL)
            try previousManifest.write(to: editorManifestURL, options: .atomic)
            manifestRestored = true
            let savedAfterCancel = library.save()
            let persistedAfterCancel = try library.disk.load().item(edited.id)
            let failedDraftWasDiscarded = savedAfterCancel && library.state.item(edited.id) == expected
                && persistedAfterCancel == expected
            saveModel.save()
            var retriedExpected = expected
            retriedExpected.videoEdit = saveModel.draft.videoEdit
            let persistedEditorRetry = try library.disk.load().item(edited.id)
            results["editorSaveFailureRetry"] = failedSaveKeepsDraft && failedSaveKeepsThumbnail && failedDraftWasDiscarded
                && saveModel.error == nil && saveModel.status == "Saved to your library. The original video is preserved."
                && library.state.item(edited.id) == retriedExpected && persistedEditorRetry == retriedExpected
            expected = retriedExpected
            saveModel.draft.videoEdit?.start = information.duration + 1
            saveModel.save()
            results["editorRejectsInvalidDraft"] = saveModel.error != nil && library.state.item(edited.id) == expected
            saveModel.draft.videoEdit = expected.videoEdit
            saveModel.draft.id = "removed-editor-wallpaper"
            saveModel.save()
            results["editorRejectsMissingWallpaper"] = saveModel.error != nil
                && library.state.item(saveModel.draft.id) == nil && library.state.item(edited.id) == expected
            saveModel.close()
            saveEditorWindow.window.close()
            library.edit(edited)
            results["editorPersistence"] = try library.disk.load().item(edited.id)?.videoEdit == edited.videoEdit
            let editorWindow = VideoEditorWindow(wallpaper: edited, source: library.disk.url(for: edited)!, library: library)
            editorWindow.window.orderBack(nil)
            await pause(0.7)
            if let window = NSApp.windows.first(where: { $0.title == "Edit — " + edited.title }), let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let destination = out.appendingPathComponent("Flua-editor.png")
                try bitmap.representation(using: .png, properties: [:])?.write(to: destination)
                capture(window, to: destination)
                results["editorWindow"] = true
                await captureAppearances(window, stem: "Flua-editor", directory: out)
                window.close()
            }
            library.selection = video.id
            await pause(0.3)
            results["inspectorVideoInteraction"] = await verifyInspectorInteraction(library: library)
            results["libraryAssignmentValidated"] = !library.state.displays.isEmpty
                && library.state.displays.values.allSatisfy { $0.desktop.wallpaperID == video.id }
                && library.error == nil
            library.updatePlaylist("ambient", shuffle: false)
            library.startPlaylist("ambient")
            await waitForNativePublication(library)
            results["playlistStart"] = library.state.displays.values.allSatisfy { $0.desktop.wallpaperID == "aurora" && $0.desktop.playlistID == "ambient" }
            library.advancePlaylists(force: true)
            await waitForNativePublication(library)
            results["playlistNext"] = library.state.displays.values.allSatisfy { $0.desktop.wallpaperID == "ocean" }
            library.stop()
            results["libraryStop"] = library.state.displays.isEmpty || library.state.nativePlayback.values.allSatisfy { !$0 }
            if let screen = library.screens.first {
                let key = displayID(screen)
                library.state.setMode(.still, display: key, surface: .desktop)
                library.selection = "aurora"
                library.applySelected()
                await waitForNativePublication(library)
                results["sceneStillMode"] = library.state.displays[key]?.desktop.mode == .still
                library.selection = video.id
                let sourceURL = library.disk.url(for: video)!
                let sourceBefore = try Data(contentsOf: sourceURL)
                library.applySelected()
                await waitForNativePublication(library)
                results["desktopStill"] = library.state.displays[key]?.desktop.mode == .still
                let assignmentsBeforePause = library.state.displays
                library.togglePlaylistPause()
                results["playlistPauseStatus"] = try library.state.paused
                    && library.activity == "Playlists paused. Wallpapers keep playing."
                    && library.state.displays == assignmentsBeforePause
                    && library.disk.load().paused
                library.togglePlaylistPause()
                results["playlistResumeStatus"] = try !library.state.paused
                    && library.activity == "Playlists resumed."
                    && library.state.displays == assignmentsBeforePause
                    && !library.disk.load().paused
                results["desktopStillSurvivesPause"] = library.state.paused == false && library.state.displays[key]?.desktop.mode == .still
                results["desktopStillPersisted"] = try library.disk.load().displays[key]?.desktop.mode == .still
                results["desktopStillPreservesSource"] = try Data(contentsOf: sourceURL) == sourceBefore
                library.stop()
                library.state.displays.removeAll()
                library.state.paused = false
                library.save()
            }
            if let screen = library.screens.first {
                let key = displayID(screen)
                library.state.assign("ember", display: key, surface: .lockScreen)
                library.state.setMode(.still, display: key, surface: .lockScreen)
                library.restoreAssignments(preferredDisplay: key)
                library.selection = video.id
                library.applySelected()
                await waitForNativePublication(library)
                results["applySelectedSurfaceOnly"] = library.state.displays[key]?.desktop.wallpaperID == video.id
                    && library.state.displays[key]?.lockScreen?.wallpaperID == "ember"
                    && library.state.displays[key]?.lockScreen?.mode == .still
                library.surface = .lockScreen
                library.applySelected()
                await waitForNativePublication(library)
                results["applyLockScreenOnly"] = library.state.displays[key]?.desktop.wallpaperID == video.id
                    && library.state.displays[key]?.lockScreen?.wallpaperID == video.id
                    && library.state.displays[key]?.lockScreen?.mode == .still
                library.surface = .desktop
                let lockScreen = library.state.displays[key]?.lockScreen
                library.updatePlaylist("ambient", shuffle: false)
                library.startPlaylist("ambient")
                await waitForNativePublication(library)
                library.advancePlaylists(force: true)
                await waitForNativePublication(library)
                results["desktopPlaylistPreservesLockScreen"] = library.state.displays.values.allSatisfy {
                    $0.desktop.wallpaperID == "ocean" && $0.lockScreen == lockScreen
                }
                library.stop()
                _ = library.restoreAssignments()
                results["desktopStopPreservesLockScreen"] = library.state.displays.values.allSatisfy { $0.desktop.wallpaperID == nil && $0.lockScreen == lockScreen }
                let persisted = try library.disk.load()
                results["surfaceAssignmentsPersisted"] = persisted.displays == library.state.displays
                library.tick?.invalidate()
                library.surface = .lockScreen
                library.startPlaylist("ambient")
                await waitForNativePublication(library)
                library.surface = .desktop
                library.startPlaylist("ambient")
                await waitForNativePublication(library)
                let previousInterval = library.state.playlists[0].interval
                library.state.playlists[0].interval = 0
                library.advancePlaylists(force: false)
                await waitForNativePublication(library)
                results["independentPlaylistTimers"] = library.state.displays.values.allSatisfy {
                    $0.desktop.wallpaperID == "ocean" && $0.lockScreen?.wallpaperID == "ocean"
                }
                for id in library.state.displays.keys { library.state.setSurfacesLinked(true, display: id) }
                library.advancePlaylists(force: false)
                await waitForNativePublication(library)
                results["linkedPlaylistAdvancesOnce"] = library.state.displays.values.allSatisfy {
                    $0.desktop.wallpaperID == "cosmos" && $0.lockScreen == $0.desktop
                }
                library.state.playlists[0].interval = previousInterval
                library.state.displays.removeAll()
                library.save()
            }
            if let screen = library.screens.first {
                let key = displayID(screen)
                library.selection = "aurora"
                library.applySelected()
                await waitForNativePublication(library)
                let saved = library.state.displays
                library.surface = .lockScreen
                library.selection = "ember"
                library.setSurfaceMode(.still)
                results["mirroredDisplayCoverage"] = Set(onlineMirrorDisplays().map(\.id)).isSubset(of: saved.keys)
                    && saved.values.allSatisfy { $0.desktop.wallpaperID == "aurora" }
                results["surfaceControlsDraftOnly"] = try library.state.displays == saved
                    && library.disk.load().displays == saved && library.surfaceMode == .still
                library.surface = .desktop
                library.applySelected()
                await waitForNativePublication(library)
                results["surfaceControlsApplyHiddenMode"] = library.state.displays[key]?.desktop.wallpaperID == "ember"
                    && library.state.displays[key]?.lockScreen?.wallpaperID == nil
                library.surface = .lockScreen
                library.setSurfacesLinked(true)
                results["surfaceControlsLinkCopiesDesktop"] = library.surfacesLinked
                    && library.targetAssignments.allSatisfy { $0.lockScreen == $0.desktop }
                results["configurePickerLinkedNormalizesToDesktop"] = library.surface == .desktop
                library.setSurfaceMode(.still)
                results["surfaceControlsLinkedMode"] = library.surfaceMode == .still
                library.setSurfacesLinked(false)
                library.surface = .lockScreen
                library.setSurfaceMode(.animated)
                results["surfaceControlsUnlinkPreservesDesktop"] = library.targetAssignments.allSatisfy {
                    $0.desktop.mode == .still && $0.lockScreen?.mode == .animated && !$0.surfacesLinked
                }
                library.applySelected()
                await waitForNativePublication(library)
                results["surfaceControlsPersisted"] = try library.disk.load().displays == library.state.displays
                library.surface = .desktop
                library.state.displays.removeAll()
                library.save()
            }
            let draftValidation = try Library(root: out.appendingPathComponent("ConfigurationDraftValidation"), systemPlaybackEnabled: false)
            draftValidation.tick?.invalidate()
            if let screen = draftValidation.screens.first {
                let key = displayID(screen)
                draftValidation.state.displayMode = "perDisplay"
                draftValidation.selectedDisplayIDs = [key]
                draftValidation.updatePlaylist("ambient", shuffle: false)
                draftValidation.startPlaylist("ambient")
                await waitForNativePublication(draftValidation)
                draftValidation.surface = .lockScreen
                draftValidation.setSurfaceMode(.still)
                draftValidation.surface = .desktop
                draftValidation.advancePlaylists(force: true)
                await waitForNativePublication(draftValidation)
                draftValidation.surface = .lockScreen
                let advanced = draftValidation.state.displays[key]?.desktop
                results["configurationDraftPreviewUsesLivePlaylist"] = draftValidation.surfaceSummary(.desktop).contains("Quiet tides")
                draftValidation.selection = "cosmos"
                draftValidation.applySelected()
                await waitForNativePublication(draftValidation)
                results["configurationDraftPreservesPlaylistProgress"] = draftValidation.state.displays[key]?.desktop == advanced
                draftValidation.setSurfaceMode(.animated)
                draftValidation.remove(draftValidation.state.item("ocean")!)
                draftValidation.selection = "ember"
                draftValidation.applySelected()
                await waitForNativePublication(draftValidation)
                results["configurationDraftPreservesRemoval"] = draftValidation.state.displays[key]?.desktop.wallpaperID == nil
                    && draftValidation.state.displays[key]?.lockScreen?.wallpaperID == "ember"
            }
            library.selection = edited.id
            library.section = "discover"
            let savedAssignments = library.state.displays, savedPlaylists = library.state.playlists
            library.blockTags(" TEST, , test ")
            let persistedBlockedTags = try library.disk.load().blockedTags
            results["blockedDiscover"] = !library.eligible.contains { $0.id == edited.id } && library.selection == nil
                && library.state.blockedTags == ["test"] && library.state.displays == savedAssignments && library.state.playlists == savedPlaylists
                && persistedBlockedTags == ["test"]
            library.unblockTag("test")
            library.filterTag("PORTABLE")
            results["tagFiltering"] = library.section == "all" && library.visible.contains { $0.id == edited.id } && library.filter.tags == ["portable"]
            library.filter.colors = ["Purple"]
            results["combinedBrowsing"] = library.visible.count == 2
            library.selection = edited.id
            await pause(0.3)
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                results["browseSystemScrollers"] = verifySystemScrollers()
                if results["browseSystemScrollers"] as? Bool != true { failures.append("browseSystemScrollers") }
                captureView(window, to: out.appendingPathComponent("Flua-filters.png"))
                await captureAppearances(window, stem: "Flua-browse", directory: out)
            }
            library.filter.colors = ["Orange"]
            await pause(0.2)
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                captureView(window, to: out.appendingPathComponent("Flua-empty-results.png"))
            }
            library.query = "no-match"
            library.blockTags("test")
            library.clearFilters()
            let blockedTagsAfterReset = try library.disk.load().blockedTags
            results["clearFiltersPreservesBlockedTags"] = library.query.isEmpty && library.filter.activeCount == 0
                && library.state.blockedTags == ["test"] && !library.visible.contains { normalizedTags($0.tags).contains("test") }
                && !library.visible.isEmpty && blockedTagsAfterReset == ["test"]
            library.unblockTag("test")
            results["clearFilters"] = library.filter.activeCount == 0 && library.query.isEmpty && library.visible.count == library.state.wallpapers.count
            library.blockTags("example")
            guard let settings = NSApp.windows.first(where: { $0.title == "Flua" }) else {
                throw NativeWallpaperError("Main window unavailable for internal Settings verification.")
            }
            library.section = "settings"
            await pause(0.3)
            let settingsChrome = windowControlsVisible(settings)
            captureView(settings, to: out.appendingPathComponent("Flua-settings.png"))
            await captureAppearances(settings, stem: "Flua-settings", directory: out)
            library.section = "all"
            await pause(0.3)
            results["libraryWindowChrome"] = results["libraryWindowChrome"] as? Bool == true
                && settingsChrome && windowControlsVisible(settings)
            captureView(settings, to: out.appendingPathComponent("Flua-library-system.png"))
            library.section = "settings"
            results["systemAccentDefault"] = library.state.accentColor == nil && library.accent == AppAccent.system.color && library.accentOverride == nil
            library.state.accentColor = AppAccent.purple.rawValue
            library.save()
            let savedAccent = try library.disk.load().accentColor
            results["accentSelection"] = savedAccent == "Purple" && library.accent == AppAccent.purple.color && library.accentOverride == AppAccent.purple.color
            await pause(0.3)
            captureView(settings, to: out.appendingPathComponent("Flua-settings-purple.png"))
            library.section = "all"
            await pause(0.3)
            captureView(settings, to: out.appendingPathComponent("Flua-library-purple.png"))
            library.section = "settings"
            let settingsFrame = settings.frame
            settings.setFrame(NSRect(x: settingsFrame.origin.x, y: settingsFrame.origin.y, width: 720, height: 440), display: true, animate: false)
            park(settings)
            await pause(0.3)
            captureView(settings, to: out.appendingPathComponent("Flua-settings-compact.png"))
            settings.setFrame(settingsFrame, display: true, animate: false)
            park(settings)
            library.state.accentColor = AppAccent.system.rawValue
            results["explicitSystemAccent"] = library.accentOverride == nil
            library.state.accentColor = "Unknown future color"
            results["unknownAccentFallback"] = library.accent == AppAccent.system.color && library.accentOverride == nil
            library.state.accentColor = nil
            library.save()
            results["systemAccentReset"] = try library.disk.load().accentColor == nil
            library.section = "all"
            library.unblockTag("example")
            library.selection = "aurora"
            library.section = "discover"
            await pause(0.5)
            if let window = NSApp.windows.first(where: { $0.title == "Flua" }) {
                results["discoverWindow"] = true
                await captureAppearances(window, stem: "Flua-discover", directory: out)
                if let primary = library.connectedDisplays.first {
                    let mode = library.playbackMode
                    let previousDisplays = library.selectedDisplayIDs
                    let mirrors = library.mirrorDisplays
                    if mirrors.isEmpty {
                        library.mirrorDisplays = [primary, ("test-monitor", "External Display"), ("test-tv", "TV (AirPlay)")]
                    }
                    library.setPlaybackMode("perDisplay")
                    library.selectedDisplayIDs = [primary.id]
                    if let other = library.mirrorDisplays.last(where: { $0.id != primary.id }) {
                        library.toggleDisplay(other.id)
                    }
                    await pause(0.3)
                    await captureAppearances(window, stem: "Flua-mirrored-displays", directory: out)
                    results["mirroredDisplayNames"] = library.mirrorDisplays.allSatisfy { !$0.name.isEmpty }
                        && library.selectedDisplayIDs.contains(primary.id) && library.targetAssignments.count == 2
                    library.mirrorDisplays = mirrors
                    library.selectedDisplayIDs = previousDisplays
                    library.setPlaybackMode(mode)
                }
                results["instantInspectorResize"] = await verifyInstantInspectorResize(window)
                let originalFrame = window.frame
                window.setFrame(NSRect(x: originalFrame.origin.x, y: originalFrame.origin.y, width: 720, height: 440), display: true, animate: false)
                park(window)
                await pause(0.3)
                await pause(1)
                results["compactWindow"] = window.minSize.width <= 720 && window.frame.width <= 720
                results["compactWindowWidth"] = window.frame.width
                results["minimumWindowWidth"] = window.minSize.width
                if let screen = window.screen {
                    results["screenWidth"] = screen.frame.width
                    results["windowNarrowerThanHalfScreen"] = window.frame.width < screen.frame.width / 2
                }
                captureView(window, to: out.appendingPathComponent("Flua-minimum-size.png"))
                library.section = "downloads"
                await pause(0.5)
                captureView(window, to: out.appendingPathComponent("Flua-downloads-compact.png"))
                results["downloadsCompactWindow"] = library.section == "downloads" && window.frame.width <= 720
                library.section = "browse"
                await pause(0.3)
                captureView(window, to: out.appendingPathComponent("Flua-minimum-browse.png"))
                library.section = "discover"
                window.setFrame(originalFrame, display: true)
                park(window)
                await pause(1)
                if let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    if let data = bitmap.representation(using: .png, properties: [:]) {
                        let destination = out.appendingPathComponent("Flua-discover.png")
                        try data.write(to: destination)
                        capture(window, to: destination)
                        results["windowSnapshot"] = (try? Data(contentsOf: destination))?.isEmpty == false
                    }
                }
            }
            results["libraryRoundTrip"] = try library.disk.load().wallpapers == library.state.wallpapers
            let reopenResults = try await verifyReopening(library: library)
            for (key, passed) in reopenResults {
                results[key] = passed
                if !passed { failures.append(key) }
            }
            let importResults = try await verifyImportFormats(library: library, image: imageURL, video: videoURL, package: packageURL, output: out)
            for (key, passed) in importResults {
                results[key] = passed
                if !passed { failures.append(key) }
            }
            results["symlinkImportIsIndependent"] = try await verifySymlinkImport(library: library, image: imageURL, output: out)
            library.blockTags("unknown-color")
            library.importMedia([unknownPackageURL])
            let blockedImportDeadline = Date().addingTimeInterval(20)
            while library.importing && Date() < blockedImportDeadline { await pause(0.1) }
            results["blockedImportRevealed"] = library.selected.map { library.state.isBlocked($0) && library.visible.contains($0) } == true
                && library.state.blockedTags == ["unknown-color"]
            library.undoImport()
            library.unblockTag("unknown-color")
            let beforeDrop = Set(library.state.wallpapers.map(\.id))
            await library.importDroppedFiles([NSItemProvider(object: imageURL as NSURL), NSItemProvider(object: videoURL as NSURL)])
            let dropDeadline = Date().addingTimeInterval(20)
            while library.importing && Date() < dropDeadline { await pause(0.1) }
            results["fileDrop"] = library.lastImportIDs.count == 2 && library.section == "all"
                && library.lastImportIDs.allSatisfy { id in library.visible.contains { $0.id == id } }
            library.undoImport()
            results["fileDropUndo"] = Set(library.state.wallpapers.map(\.id)) == beforeDrop
            let beforeUndo = Set(library.state.wallpapers.map(\.id))
            library.importMedia([imageURL], playlistID: importPlaylist.id)
            let undoDeadline = Date().addingTimeInterval(20)
            while library.importing && Date() < undoDeadline { await pause(0.1) }
            let undoItem = library.selected
            results["playlistFileImport"] = undoItem.map { library.state.playlist(importPlaylist.id)?.items.contains($0.id) == true } ?? false
            library.undoImport()
            results["importUndo"] = Set(library.state.wallpapers.map(\.id)) == beforeUndo && library.importNotice == nil
                && FileManager.default.fileExists(atPath: imageURL.path)
            library.addToPlaylist([edited.id], playlistID: importPlaylist.id)
            library.addToPlaylist([edited.id], playlistID: importPlaylist.id)
            results["playlistExistingAdd"] = library.state.playlist(importPlaylist.id)?.items.filter { $0 == edited.id }.count == 1
            results["systemWallpaperPreserved"] = library.screens.map { NSWorkspace.shared.desktopImageURL(for: $0) } == originalWallpapers
            let verificationWindows = NSApp.windows.filter { $0.styleMask.contains(.titled) }
            results["verificationWindows"] = verificationWindows.map { ["title": $0.title, "visible": $0.isVisible, "alpha": $0.alphaValue, "frame": NSStringFromRect($0.frame)] as [String: Any] }
            results["nonPlaybackWindowsHidden"] = verificationWindows.allSatisfy { window in
                !window.isVisible || window.alphaValue == 0
            }
            if results["nonPlaybackWindowsHidden"] as? Bool != true { failures.append("nonPlaybackWindowsHidden") }
            let required = [ "unfinishedWallpaperAlert", "onlineCatalogContract", "onlinePreviewFrameLayout", "attributedPackageVariant", "catalogDownloadProvenance", "libraryWindowChrome", "instantInspectorResize", "independentPlaylistTimers", "linkedPlaylistAdvancesOnce", "configurationDraftPreviewUsesLivePlaylist", "configurationDraftPreservesPlaylistProgress", "configurationDraftPreservesRemoval", "applySelectedSurfaceOnly", "applyLockScreenOnly", "surfaceControlsApplyHiddenMode", "configurePickerLinkedNormalizesToDesktop", "fileDrop", "fileDropUndo", "blockedImportRevealed", "importRevealsAdded", "editorCancel", "editorSave", "editorSaveFailureRetry", "editorSaveFailureWindowVisible", "editorPreservesNewerEdits", "editorRejectsInvalidDraft", "editorRejectsMissingWallpaper", "playlistFileImport", "importUndo", "playlistExistingAdd", "inspectorSceneInteraction", "inspectorVideoInteraction", "explicitSystemAccent", "systemAccentDefault", "accentSelection", "unknownAccentFallback", "systemAccentReset", "importFacts", "rotatedFacts", "missingFacts", "legacyBackfill", "staleEditPreservesFacts", "unknownColorBackfill", "unknownColorRoundTrip", "blockedDiscover", "tagFiltering", "combinedBrowsing", "clearFiltersPreservesBlockedTags", "clearFilters", "imageImport", "imageExportCancellation", "imageExportReplacement", "imageExportPreservesSource", "videoImport", "symlinkImportIsIndependent", "sameIDAnimatedPreviewReloadedAfterRepair", "sameIDStillPreviewReloadedAfterRepair", "videoReady", "videoPlaying", "videoLooped", "videoPaused", "videoResumed", "liveAdjustmentPreservesTime", "liveAdjustmentSpeed", "stillHeld", "stillIgnoresResume", "stillPreservesSource", "sceneStillMode", "desktopStill", "desktopStillSurvivesPause", "playlistPauseStatus", "playlistResumeStatus", "desktopStillPersisted", "desktopStillPreservesSource", "render_image", "render_aurora", "render_cosmos", "render_ocean", "render_ember", "render_ink", "render_dunes", "render_contour", "render_opal", "render_pelagic", "render_lanterns", "render_rain", "systemWallpaperPreserved", "libraryAssignmentValidated", "nativeDescriptorValidation", "nativeDescriptorValidationRejectsMissing", "nativeCatalogMismatchRejected", "backgroundLaunch", "videoPreviewWindowVisible", "inspectorPreviewOnScreen", "scenePreviewWindowVisible", "scenePreviewReshownWindowVisible", "playlistStart", "playlistNext", "libraryStop", "libraryRoundTrip", "discoverWindow", "windowSnapshot", "videoInformation", "trimmedPlayback", "trimmedExport", "thumbnailExport", "rejectInvalidTrim", "preserveSourceOnExport", "packageRoundTrip", "editorPersistence", "editorWindow", "silentExport", "desktopPlaylistPreservesLockScreen", "desktopStopPreservesLockScreen", "surfaceAssignmentsPersisted"]
            for key in required + ["compactWindow", "downloadsCompactWindow", "mirroredDisplayCoverage", "mirroredDisplayNames"] where results[key] as? Bool != true { failures.append(key) }
            for (key, value) in results where key.hasPrefix("surfaceControls") && value as? Bool != true { failures.append(key) }
        } catch { failures.append(String(reflecting: error)) }
        results["failures"] = failures
        results["passed"] = failures.isEmpty
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: out.appendingPathComponent("smoke-results.json")) }
        NSApp.terminate(nil)
    }

    @MainActor private static func previewFrameLayoutPasses() -> Bool {
        let sourceSizes: [(CGFloat, CGFloat)] = [(1080, 1920), (4096, 2304), (3000, 500)]
        return sourceSizes.allSatisfy { width, height in
            let host = NSHostingView(rootView: OnlinePreviewFrame {
                Rectangle().fill(.red).frame(width: width, height: height)
            }.frame(width: 320))
            host.layoutSubtreeIfNeeded()
            let expectedHeight = 320 / OnlinePreviewFrameLayout.aspectRatio
            return abs(host.fittingSize.width - 320) < 1
                && abs(host.fittingSize.height - expectedHeight) < 1
        }
    }
    @MainActor private static func verifySymlinkImport(library: Library, image: URL, output: URL) async throws -> Bool {
        let linked = output.appendingPathComponent("linked-source.png")
        let alias = output.appendingPathComponent("linked.png")
        let moved = output.appendingPathComponent("linked-source-moved.png")
        try FileManager.default.copyItem(at: image, to: linked)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: linked)
        let previousIDs = Set(library.state.wallpapers.map(\.id))
        library.error = nil
        library.importMedia([alias])
        let deadline = Date().addingTimeInterval(20)
        while library.importing && Date() < deadline { await pause(0.1) }
        guard !library.importing, library.error == nil,
              let wallpaper = library.state.wallpapers.first(where: { !previousIDs.contains($0.id) }),
              wallpaper.kind == "image", let copied = library.disk.url(for: wallpaper) else { return false }
        let display = "symlink-import-smoke"
        var descriptorState = library.state
        descriptorState.assign(wallpaper.id, display: display)
        func descriptorUsesCopy() throws -> Bool {
            let assignments = try NativeWallpaperStore.assignments(from: descriptorState, displays: [display], root: library.disk.root, provider: "com.example.flua.smoke")
            guard let choice = assignments[display]?.desktop,
                  let file = (choice["Files"] as? [[String: String]])?.first?["relative"] else { return false }
            return URL(string: file)?.resolvingSymlinksInPath() == copied.resolvingSymlinksInPath()
        }
        guard try descriptorUsesCopy(),
              (try? copied.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              (try? copied.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return false }
        try FileManager.default.moveItem(at: linked, to: moved)
        let brokenAlias = output.appendingPathComponent("broken-link.png")
        try FileManager.default.createSymbolicLink(at: brokenAlias, withDestinationURL: output.appendingPathComponent("missing-source.png"))
        let brokenLibrary = try Library(root: output.appendingPathComponent("BrokenSymlinkLibrary"))
        brokenLibrary.tick?.invalidate()
        let previousBrokenIDs = Set(brokenLibrary.state.wallpapers.map(\.id))
        brokenLibrary.importMedia([brokenAlias])
        let brokenDeadline = Date().addingTimeInterval(20)
        while brokenLibrary.importing && Date() < brokenDeadline { await pause(0.1) }
        let brokenRejected = !brokenLibrary.importing && brokenLibrary.error != nil
            && Set(brokenLibrary.state.wallpapers.map(\.id)) == previousBrokenIDs
        brokenLibrary.stop()
        return try descriptorUsesCopy()
            && brokenRejected
            && FileManager.default.fileExists(atPath: moved.path)
            && !FileManager.default.fileExists(atPath: alias.path)
            && NSImage(contentsOf: copied) != nil
            && (try Data(contentsOf: copied)) == (try Data(contentsOf: image))
    }

    @MainActor private static func verifyImportFormats(library: Library, image: URL, video: URL, package: URL, output: URL) async throws -> [String: Bool] {
        let zipURL = output.appendingPathComponent("ImportVideo.zip")
        let archive = Process()
        archive.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        archive.currentDirectoryURL = package
        archive.arguments = ["-q", "-X", zipURL.path, "manifest.json", "asset.mp4", "thumbnail.png"]
        try archive.run()
        archive.waitUntilExit()
        guard archive.terminationStatus == 0 else { throw LibraryError.unreadableMedia("ZIP fixture") }
        let bdpkgURL = output.appendingPathComponent("ImportVideo.bdpkg")
        try FileManager.default.copyItem(at: zipURL, to: bdpkgURL)
        let packageVideo = package.appendingPathComponent("asset.mp4")
        let fixtures: [(String, URL, URL, String)] = [
            ("fullImportPNG", image, image, "image"),
            ("fullImportMOV", video, video, "video"),
            ("fullImportMP4", packageVideo, packageVideo, "video"),
            ("fullImportFolder", package, packageVideo, "video"),
            ("fullImportJSON", package.appendingPathComponent("manifest.json"), packageVideo, "video"),
            ("fullImportZIP", zipURL, packageVideo, "video"),
            ("fullImportBDPKG", bdpkgURL, packageVideo, "video")
        ]
        var results: [String: Bool] = [:]
        for (key, input, source, kind) in fixtures {
            let sourceBytes = try Data(contentsOf: source)
            let inputBytes = input.hasDirectoryPath ? nil : try Data(contentsOf: input)
            let previousIDs = Set(library.state.wallpapers.map(\.id))
            library.error = nil
            library.importMedia([input])
            let deadline = Date().addingTimeInterval(20)
            while library.importing && Date() < deadline { await pause(0.1) }
            let added = library.state.wallpapers.filter { !previousIDs.contains($0.id) }
            guard !library.importing, library.error == nil, added.count == 1,
                  let wallpaper = added.first, wallpaper.kind == kind,
                  let copied = library.disk.url(for: wallpaper) else {
                results[key] = false
                continue
            }
            let decoded: Bool
            if kind == "video" {
                let frame = try await VideoTools.thumbnail(source: copied, time: 0)
                decoded = NSImage(data: frame) != nil
            } else { decoded = NSImage(contentsOf: copied) != nil }
            let persisted = try library.disk.load().item(wallpaper.id)
            let copiedBytes = try Data(contentsOf: copied)
            let retainedSource = try Data(contentsOf: source)
            let retainedInput = inputBytes == nil ? nil : try Data(contentsOf: input)
            results[key] = decoded && persisted == wallpaper
                && wallpaper.mediaFacts?.width == 640 && wallpaper.mediaFacts?.height == 360
                && (kind == "image" || (wallpaper.mediaFacts?.sourceDuration ?? 0) > 0)
                && copied.standardizedFileURL != source.standardizedFileURL
                && copiedBytes == sourceBytes && retainedSource == sourceBytes
                && retainedInput == inputBytes
        }
        return results
    }
    @MainActor private static func verifyInstantInspectorResize(_ window: NSWindow) async -> Bool {
        guard let root = window.contentView else { return false }
        let originalFrame = window.frame
        defer { window.setFrame(originalFrame, display: true, animate: false) }
        func inspectorFrame() -> NSRect? {
            var frame: NSRect?
            func visit(_ view: NSView) {
                if view.identifier?.rawValue == "FluaInspectorApplyTarget" {
                    var ancestor = view.superview
                    while let parent = ancestor {
                        if let scroll = parent as? NSScrollView {
                            if !scroll.isHiddenOrHasHiddenAncestor {
                                frame = root.convert(scroll.bounds, from: scroll)
                            }
                            break
                        }
                        ancestor = parent.superview
                    }
                }
                view.subviews.forEach(visit)
            }
            visit(root)
            return frame
        }
        var passed = true
        // Match shortcut tiling: jump sizes without an AppKit window animation.
        for width in [1100.0, 900, 1320, 1000, 999, 1100, 1320] {
            var frame = originalFrame
            frame.size.width = width
            window.setFrame(frame, display: true, animate: false)
            await pause(0.05)
            root.layoutSubtreeIfNeeded()
            let immediate = inspectorFrame()
            await pause(0.35)
            root.layoutSubtreeIfNeeded()
            let settled = inspectorFrame()
            let visible = width >= 1000
            let stable = immediate == settled && (settled != nil) == visible
            if !stable {
                print("Inspector resize at \(width): initial \(String(describing: immediate)), settled \(String(describing: settled))")
            }
            passed = passed && stable
        }
        return passed
    }
    @MainActor private static func verifySystemScrollers() -> Bool {
        guard let window = NSApp.windows.first(where: { $0.title == "Flua" }),
              let root = window.contentView else { return false }
        var scrollViews: [NSScrollView] = []
        var header: NSView?
        func collect(_ view: NSView) {
            if view.identifier?.rawValue == "FluaLibraryHeader" { header = view }
            if let scrollView = view as? NSScrollView, scrollView.hasVerticalScroller,
               scrollView.bounds.width > 260 {
                scrollViews.append(scrollView)
            }
            for child in view.subviews { collect(child) }
        }
        collect(root)
        guard let header else { return false }
        let headerFrame = header.convert(header.bounds, to: nil)
        return scrollViews.count == 2 && scrollViews.allSatisfy { scrollView in
            let frame = scrollView.convert(scrollView.bounds, to: nil)
            let isLibrary = frame.width > root.bounds.width / 2
            let expectedTop = isLibrary ? headerFrame.minY : window.frame.height
            guard scrollView.scrollerStyle == NSScroller.preferredScrollerStyle,
                  abs(frame.minY) < 1, abs(frame.maxY - expectedTop) < 1 else {
                print("Scroll view does not fill its pane: \(frame), expected top: \(expectedTop)")
                return false
            }
            if let scroller = scrollView.verticalScroller, !scroller.isHidden {
                let track = scroller.convert(scroller.bounds, to: nil)
                guard abs(track.minY - frame.minY) < 1, abs(track.maxY - frame.maxY) < 1 else {
                    print("Scrollbar does not fill its scroll view: \(track), scroll view: \(frame)")
                    return false
                }
            }
            if isLibrary {
                let originalOrigin = scrollView.contentView.bounds.origin
                scrollView.contentView.scroll(to: NSPoint(x: originalOrigin.x, y: originalOrigin.y + 100))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                let pinned = header.convert(header.bounds, to: nil) == headerFrame
                scrollView.contentView.scroll(to: originalOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return pinned
            }
            return true
        }
    }
    @MainActor private static func verifyInspectorInteraction(library: Library) async -> Bool {
        guard let window = NSApp.windows.first(where: { $0.title == "Flua" }),
              let root = window.contentView, let parent = root.superview,
              let selected = library.selected else { return false }
        await pause(0.3)
        var inspector: NSScrollView?
        func findInspector(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.hasVerticalScroller {
                let frame = root.convert(scroll.bounds, from: scroll)
                if frame.minX > root.bounds.midX, frame.width < root.bounds.width / 2 { inspector = scroll }
            }
            for child in view.subviews { findInspector(child) }
        }
        findInspector(root)
        guard let inspector else { return false }
        var controls: [NSControl] = []
        var applyTarget: NSView?
        func collect(_ view: NSView) {
            if let control = view as? NSControl { controls.append(control) }
            if view.identifier?.rawValue == "FluaInspectorApplyTarget" { applyTarget = view }
            for child in view.subviews { collect(child) }
        }
        collect(inspector)
        guard let button = applyTarget else { return false }
        let slider = controls.compactMap({ $0 as? NSSlider }).first
        let testControls: [NSView] = [button] + (slider != nil ? [slider!] : [])
        for control in testControls {
            control.scrollToVisible(control.bounds)
            await pause(0.1)
            let center = NSPoint(x: control.bounds.midX, y: control.bounds.midY)
            guard let hit = root.hitTest(parent.convert(center, from: control)),
                  control === button || hit === control || hit.isDescendant(of: control) else { return false }
        }
        button.scrollToVisible(button.bounds)
        await pause(0.1)
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let time = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: time,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: time + 0.01,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else { return false }
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(down)
        await pause(0.5)
        return library.error == nil && !library.state.displays.isEmpty
            && library.state.displays.values.allSatisfy { $0.desktop.wallpaperID == selected.id }
    }
    @MainActor private static func verifyReopening(library: Library) async throws -> [String: Bool] {
        var results: [String: Bool] = [:]
        func libraryWindows() -> [NSWindow] { NSApp.windows.filter { $0.title == "Flua" && $0.isVisible } }
        func reopen() throws {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                targetDescriptor: NSAppleEventDescriptor(processIdentifier: ProcessInfo.processInfo.processIdentifier),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            _ = try event.sendEvent(options: .noReply, timeout: 1)
        }
        library.selection = "aurora"
        library.applySelected()
        await waitForNativePublication(library)
        defer { library.stop() }
        let activeChoice = library.state.displays.values.first?.desktop.wallpaperID
        libraryWindows().first?.close()
        await pause(0.3)
        let libraryWasClosed = libraryWindows().isEmpty
        try reopen()
        await pause(0.5)
        results["reopenClosedLibraryWithWallpaper"] = libraryWasClosed && libraryWindows().count == 1 && activeChoice != nil
            && library.state.displays.values.first?.desktop.wallpaperID == activeChoice
        let minimizedWindow = libraryWindows().first
        minimizedWindow?.miniaturize(nil)
        await pause(0.5)
        let libraryWasMinimized = minimizedWindow?.isMiniaturized == true
        try reopen()
        await pause(0.5)
        results["reopenMinimizedLibrary"] = libraryWasMinimized && libraryWindows().count == 1 && libraryWindows().first?.isMiniaturized == false
        try reopen()
        await pause(0.3)
        results["reopenKeepsSingleLibrary"] = libraryWindows().count == 1
        return results
    }
    @MainActor private static func captureAppearances(_ window: NSWindow, stem: String, directory: URL) async {
        let original = window.appearance
        let originalContentAppearance = window.contentView?.appearance
        for (name, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: name)
            window.contentView?.appearance = NSAppearance(named: name)
            await pause(0.3)
            captureView(window, to: directory.appendingPathComponent(stem + "-" + suffix + ".png"))
        }
        window.appearance = original
        window.contentView?.appearance = originalContentAppearance
    }
    @MainActor private static func verifyPackageExportShutdown(wallpaper: Wallpaper, source: URL, output: URL) async throws -> Bool {
        let directory = output.appendingPathComponent("QuitPackageExport", isDirectory: true)
        let library = try Library(root: directory.appendingPathComponent("Library"), systemPlaybackEnabled: false)
        library.tick?.invalidate()
        let destination = directory.appendingPathComponent("Interrupted.flua")
        let originalSource = try Data(contentsOf: source)
        var resumeWriter: CheckedContinuation<Void, Never>?
        guard let transfer = library.startPackageExport(wallpaper, source: source, destination: destination, writeVideo: { session, source, asset in
            try await VideoTools.export(session, source: source, destination: asset)
            await withCheckedContinuation { resumeWriter = $0 }
        }) else { return false }
        let deadline = Date().addingTimeInterval(20)
        while resumeWriter == nil && Date() < deadline { await pause(0.01) }
        guard let resumeWriter else {
            library.beginMediaShutdown()
            await library.finishMediaTransfers()
            return false
        }

        let fm = FileManager.default
        let stagingNames = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        let staging = stagingNames.first { $0.hasPrefix(".flua-package-") }
        let copiedAssetExists = staging.map {
            fm.fileExists(atPath: directory.appendingPathComponent($0).appendingPathComponent("asset.mp4").path)
        } ?? false
        library.beginMediaShutdown()
        let rejected = library.startPackageExport(wallpaper, source: source, destination: destination) == nil
        var drainStarted = false
        var drainFinished = false
        let drain = Task {
            drainStarted = true
            await library.finishMediaTransfers()
            drainFinished = true
        }
        while !drainStarted { await Task.yield() }
        let wasWaitingForCleanup = !drainFinished && transfer.isCancelled
        resumeWriter.resume()
        await drain.value
        let remaining = try fm.contentsOfDirectory(atPath: directory.path)
        return copiedAssetExists && rejected && wasWaitingForCleanup && drainFinished
            && !remaining.contains { $0.hasPrefix(".flua-package-") || $0.hasSuffix(".flua") }
            && (try? Data(contentsOf: source)) == originalSource
    }

    private struct DownloadStatusCatalog: OnlineCatalogPageLoading {
        let item: OnlineWallpaper

        func load(_ request: OnlineCatalogPageRequest) async throws -> OnlineCatalogPage {
            OnlineCatalogPage(items: request.source == .dareful ? [item] : [], nextCursor: nil)
        }
    }

    @MainActor private static func verifyCatalogDownloadProvenance(item: OnlineWallpaper, packageURL: URL,
                                                                   sourceURL: URL, output: URL) async throws -> Bool {
        let library = try Library(root: output.appendingPathComponent("DownloadStatusLibrary"), systemPlaybackEnabled: false)
        library.tick?.invalidate()
        guard let variantImport = library.importMedia([packageURL]) else { return false }
        await variantImport.value
        guard library.state.wallpapers.contains(where: {
            $0.sourceAttribution?.catalogItemID == item.catalogItemID && $0.originalCatalogItemID == nil
        }) else { return false }

        let browser = OnlineCatalogBrowser(loader: DownloadStatusCatalog(item: item))
        let downloads = OnlineDownloadCoordinator()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 850),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: ScrollView {
            OnlineDownloadsView(browser: browser)
        }
        .background(Color.white)
        .environment(\.colorScheme, .light)
        .environmentObject(library)
        .environmentObject(downloads))
        park(window)
        window.orderBack(nil)
        browser.search(query: "", filter: .source(.dareful))
        await pause(0.5)
        guard browser.items == [item], downloads.state(for: item, library: library) == .ready else { return false }
        captureView(window, to: output.appendingPathComponent("Flua-catalog-credit-only.png"))
        guard let originalImport = library.importMedia([sourceURL], catalogDownload: item.attribution,
                                                       titleOverride: item.title) else { return false }
        await originalImport.value
        await pause(0.5)
        captureView(window, to: output.appendingPathComponent("Flua-catalog-original-downloaded.png"))
        return downloads.state(for: item, library: library) == .downloaded
    }

    @MainActor static func captureView(_ window: NSWindow, to url: URL) {
        if let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
            capture(window, to: url)
        }
    }
    static func png(_ image: NSImage) throws -> Data {
        guard let data = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) else { throw LibraryError.unreadableMedia("test image") }
        return png
    }
    @MainActor static func capture(_ window: NSWindow, to url: URL) {
        guard !(window is AccessibilityAuditWindow), window.alphaValue > 0.01, CGPreflightScreenCaptureAccess() else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try? task.run()
        task.waitUntilExit()
    }
    private static func processCPUTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    @MainActor private static weak var presentedPlaybackWindow: NSWindow?
    @discardableResult @MainActor private static func waitUntilVisible(_ window: NSWindow) async -> Bool {
        if let previous = presentedPlaybackWindow, previous !== window { previous.orderOut(nil) }
        presentedPlaybackWindow = window
        // Playback assertions need a stable exposed surface, including after inspector resizing.
        if let screen = window.screen ?? NSScreen.main {
            window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.maxY - 20))
        }
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
        window.level = .statusBar
        window.orderFrontRegardless()
        let deadline = Date().addingTimeInterval(5)
        var visibleSince = Date()
        while Date() < deadline {
            if !window.occlusionState.contains(.visible) {
                visibleSince = Date()
                window.orderFrontRegardless()
            } else if Date().timeIntervalSince(visibleSince) >= 0.2 { return true }
            await pause(0.05)
        }
        return false
    }
    @MainActor private static func waitForNativePublication(_ library: Library) async {
        let deadline = Date().addingTimeInterval(20)
        while library.nativeSetupBusy && Date() < deadline { await pause(0.01) }
        precondition(!library.nativeSetupBusy, "Native catalog publication timed out")
    }
    static func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    static func makeAudioVideo(video: URL, directory: URL) async throws -> URL {
        let audioURL = directory.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        for i in 0..<48_000 { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 440 * 2 * .pi / 48_000) * 0.05) }
        try autoreleasepool {
            let audioFile = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try audioFile.write(from: buffer)
        }
        let composition = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (audioURL, AVMediaType.audio)] {
            let asset = AVURLAsset(url: url)
            let source = try await asset.loadTracks(withMediaType: type).first!
            let destination = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try destination.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600)), of: source, at: .zero)
        }
        let output = directory.appendingPathComponent("audio-source.mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)!
        try await exporter.export(to: output, as: .mov)
        return output
    }
    static func makeVideo(_ url: URL, transform: CGAffineTransform = .identity) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        input.transform = transform
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32ARGB), size: CVImageSize(width: 640, height: 360), compatibility: [.cgBitmapContext])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<24 {
            guard let pool = receiver.pixelBufferPool else { throw LibraryError.unreadableMedia("video encoder") }
            let pixels = try pool.makeMutablePixelBuffer()
            pixels.withUnsafeBuffer { buffer in
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                if let c = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
                    c.setFillColor(CGColor(red: 0.03, green: 0.10, blue: 0.17, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
                    c.setFillColor(CGColor(red: 0.45, green: 0.8, blue: 0.68, alpha: 1)); c.fillEllipse(in: CGRect(x: 20 + frame * 20, y: 130, width: 80, height: 80))
                }
            }
            try await receiver.append(CVReadOnlyPixelBuffer(pixels), with: CMTime(value: Int64(frame), timescale: 24))
        }
        receiver.finish()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else { throw writer.error ?? LibraryError.unreadableMedia("video finalize") }
    }
}

// SwiftUI glass buttons do not expose an NSButton for pointer-based smoke verification.
struct InspectorApplyTarget: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier("FluaInspectorApplyTarget")
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct LibraryHeaderTarget: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier("FluaLibraryHeader")
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
