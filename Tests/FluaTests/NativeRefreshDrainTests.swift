import AppKit
import Combine
import Foundation

extension Bundle { static var module: Bundle { Bundle.main } }

@main struct NativeRefreshDrainTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flua-refresh-drain-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        await library.finishCatalogWrites()
        func launchProvider() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            NativeWallpaper.pid = process.processIdentifier
            return process
        }
        func waitForMonitor(_ process: Process, checks: Int) async throws {
            let deadline = Date().addingTimeInterval(5)
            let pid = UInt(process.processIdentifier)
            while library.providerExit?.handle != pid && Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(library.providerExit?.handle == pid && NativeWallpaper.recoveryChecks == checks)
        }
        let first = try launchProvider()
        library.recoverNativeWallpaperOnLaunch()
        try await waitForMonitor(first, checks: 1)
        let replacement = try launchProvider()
        first.terminate()
        try await waitForMonitor(replacement, checks: 2)
        let third = try launchProvider()
        replacement.terminate()
        try await waitForMonitor(third, checks: 3)
        let fourth = try launchProvider()
        third.terminate()
        try await waitForMonitor(fourth, checks: 4)
        fourth.terminate()
        let limit = Date().addingTimeInterval(5)
        while library.providerExit != nil && Date() < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(library.providerExit == nil && NativeWallpaper.recoveryChecks == 4 && library.error != nil)
        library.error = nil
        let last = try launchProvider()
        library.recoverNativeWallpaperOnLaunch()
        try await waitForMonitor(last, checks: 5)
        await library.finishNativeWork()
        precondition(library.providerExit == nil)
        last.terminate()
        print("PASS: provider exit follows replacement PIDs, bounds repeated recovery and stops monitoring on quit")
        var wallpaper = Wallpaper(id: "video", title: "Video", kind: "video", file: "fixture.mov")
        wallpaper.videoEdit = VideoEdit(start: 1, end: 5, thumbnail: 2)
        library.state.wallpapers.append(wallpaper)
        precondition(library.save())
        await library.finishCatalogWrites()

        wallpaper.videoEdit = VideoEdit(start: 2, end: 4, thumbnail: 3)
        NativeWallpaper.pauseNextRefresh()
        precondition(library.edit(wallpaper))
        var exited = false
        let shutdown = Task { @MainActor in
            await library.finishNativeWork()
            exited = true
        }
        let deadline = Date().addingTimeInterval(10)
        while !NativeWallpaper.hasStarted() && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        precondition(NativeWallpaper.item != nil, "shutdown did not flush the queued edit")
        let refreshed = NativeWallpaper.item!
        precondition(refreshed.trimStart == 2 && refreshed.trimEnd == 4 && refreshed.still == 3)
        precondition(!exited, "shutdown returned before the native refresh completed")
        NativeWallpaper.release.signal()
        await shutdown.value
        precondition(NativeWallpaper.completed && exited, "shutdown failed to wait for the native refresh")
        let saved = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: library.disk.catalog))
        let item = saved.items.first { $0.id == wallpaper.id }!
        precondition(item.trimStart == 2 && item.trimEnd == 4 && item.still == 3)
        print("PASS: quit drains queued video trim and cover refresh before exit")
        try await verifyRemovalRefresh(root: root.appendingPathComponent("Removal"))
        try await verifyApplyKeepsCleanup(root: root.appendingPathComponent("IndependentSurfaces"))
        _ = NativeWallpaper.takeRefreshCalls()
        try await verifyRefreshRetries(root: root.appendingPathComponent("Retries"))
        try await verifyCatalogRecovery(root: root.appendingPathComponent("CatalogRetry"))
        try await verifyBoundedRetries(root: root.appendingPathComponent("RetryLimit"))
        try await verifyAssignmentSaveFailure(root: root.appendingPathComponent("ManifestRetry"))

        let isolated = try Library(root: root.appendingPathComponent("Isolated"), systemPlaybackEnabled: false)
        isolated.tick?.invalidate()
        editDimming("ocean", to: 0.2, in: isolated)
        let isolatedWarning = await isolated.finishNativeWork()
        precondition(isolatedWarning == nil && NativeWallpaper.takeRefreshCalls().isEmpty)
        print("PASS: isolated playback edits save without queuing native work or warning at Quit")
    }

    @MainActor static func verifyRemovalRefresh(root: URL) async throws {
        for (mode, missingMedia, affectsActive) in [
            ("perDisplay", false, true),
            ("perDisplay", true, true),
            ("perDisplay", false, false),
            ("mirrored", false, true)
        ] {
            let mirrored = mode == "mirrored"
            let testRoot = root.appendingPathComponent("\(mode)-\(missingMedia)-\(affectsActive)")
            NativeWallpaper.catalogURL = testRoot.appendingPathComponent("catalog.json")
            let library = try Library(root: testRoot)
            library.tick?.invalidate()
            await library.finishNativeWork()

            let affected = "removal-display"
            let unrelated = "unrelated-display"
            let pending = "cleanup-only"
            library.screens = []
            library.mirrorDisplays = [(affected, "Affected"), (unrelated, "Unrelated")]
            library.state.displayMode = mode
            library.state.nativePlayback = [affected: true, unrelated: true]
            library.state.assign(affectsActive ? "aurora" : "ocean", display: affected)
            library.state.assign("ocean", display: unrelated)
            if !mirrored {
                library.mirrorDisplays.append((pending, "Cleanup"))
                library.state.nativeCleanupDisplays = [pending, "offline-cleanup"]
                library.state.nativePlayback[pending] = false
                library.state.assign("cosmos", display: pending)
            }
            let missing = Wallpaper(id: "missing", title: "Missing", kind: "video", file: "Media/missing.mov")
            library.state.wallpapers.append(missing)
            library.state.assign(missingMedia ? missing.id : "ember", display: unrelated)
            let unrelatedChoice = library.state.displays[unrelated]
            library.remove(library.state.item("aurora")!)
            await library.finishNativeWork()

            let targets = (affectsActive ? [affected] : []) + [mirrored ? unrelated : pending]
            let groups = mirrored ? [targets] : targets.map { [$0] }
            let expected = groups.map {
                NativeWallpaper.ApplyCall(displays: $0, desktopDisplays: mirrored ? [unrelated] : [],
                                          lockScreenDisplays: [], mirrored: mirrored, clearingUnassigned: true)
            }
            let calls = NativeWallpaper.takeApplyCalls()
            precondition(calls == expected, "Unexpected refresh in \(testRoot.lastPathComponent): \(calls), error \(String(describing: library.error))")
            precondition(library.error == nil)
            let saved = try library.disk.load()
            precondition(saved.nativePlayback[affected] == !affectsActive && saved.nativePlayback[unrelated] == true)
            precondition(saved.nativeCleanupDisplays == (mirrored ? [] : ["offline-cleanup"]))
            precondition(saved.displays[unrelated] == unrelatedChoice)
            if !mirrored {
                precondition(saved.nativePlayback[pending] == false && saved.displays[pending]?.desktop.wallpaperID == "cosmos")
            }
        }
        print("PASS: removal refreshes affected and pending displays, ignores unrelated changes or missing media, and preserves the mirrored group")
    }

    @MainActor static func verifyApplyKeepsCleanup(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        await library.finishNativeWork()

        let display = "independent-surfaces"
        library.screens = []
        library.mirrorDisplays = [(display, "Independent surfaces")]
        library.selectedDisplayIDs = [display]
        library.state.displayMode = "perDisplay"
        library.state.nativePlayback[display] = true
        library.state.assign("ocean", display: display, surface: .desktop)
        library.state.assign("aurora", display: display, surface: .lockScreen)
        precondition(library.state.displays[display]?.surfacesLinked == false)

        let release = NativeWallpaper.pauseNextCleanup()
        library.remove(library.state.item("aurora")!)
        library.surface = .desktop
        library.selection = "ember"
        library.applySelected()

        let deadline = Date().addingTimeInterval(5)
        var calls: [NativeWallpaper.ApplyCall] = []
        while calls.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            calls += NativeWallpaper.takeApplyCalls()
        }
        let expected = [false, true].map { clearing in
            NativeWallpaper.ApplyCall(displays: [display], desktopDisplays: [display], lockScreenDisplays: [],
                                      mirrored: false, clearingUnassigned: clearing)
        }
        precondition(calls == expected, "Expected Desktop Apply followed by Lock Screen cleanup, got \(calls)")
        let beforeCleanup = try library.disk.load()
        precondition(library.state.nativeCleanupDisplays == [display] && beforeCleanup.nativeCleanupDisplays == [display],
                     "The cleanup marker must survive Desktop Apply and remain set while cleanup is in flight")
        precondition(beforeCleanup.displays[display]?.desktop.wallpaperID == "ember")

        release.signal()
        await library.finishNativeWork()
        let afterCleanup = try library.disk.load()
        precondition(library.error == nil && afterCleanup.nativeCleanupDisplays.isEmpty)
        precondition(afterCleanup.nativePlayback[display] == true)
        precondition(afterCleanup.displays[display]?.desktop.wallpaperID == "ember")
        precondition(afterCleanup.displays[display]?.lockScreen?.wallpaperID == nil)
        print("PASS: Desktop Apply retains pending Lock Screen cleanup until cleanup succeeds")
    }

    @MainActor static func verifyRefreshRetries(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        await library.finishNativeWork()
        library.screens = []
        library.mirrorDisplays = [("failing-display", "First"), ("other-display", "Second")]
        library.state.displayMode = "perDisplay"
        for id in library.connectedDisplays.map(\.id) {
            library.state.assign("aurora", display: id)
            library.state.nativePlayback[id] = true
        }
        NativeWallpaper.injectFailures(applying: ["failing-display": 1], refreshing: ["ocean": 1])
        library.remove(library.state.item("aurora")!)
        editDimming("ocean", to: 0.2, in: library)
        editDimming("ember", to: 0.3, in: library)
        let warning = await library.finishNativeWork()
        precondition(warning == nil)
        let targets = NativeWallpaper.takeApplyCalls().map(\.displays)
        let refreshed = NativeWallpaper.takeRefreshCalls().map(\.id)
        precondition(targets == [["failing-display"], ["other-display"], ["failing-display"]], "Unexpected assignment attempts: \(targets)")
        precondition(refreshed == ["ocean", "ember", "ocean"], "Unexpected edit attempts: \(refreshed)")
        precondition(library.state.nativeCleanupDisplays.isEmpty)
        print("PASS: one transient assignment or edit failure retries without losing or replaying other work")
    }

    @MainActor static func verifyCatalogRecovery(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        precondition(library.save())
        await library.finishCatalogWrites()

        let catalog = library.disk.catalog
        try FileManager.default.removeItem(at: catalog)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
        try Data("block replacement".utf8).write(to: catalog.appendingPathComponent("blocker"))
        var repairedCatalog = false
        let recovery = library.$nativeSetupBusy.dropFirst().filter { !$0 }.first().sink { _ in
            precondition(NativeWallpaper.takeApplyCalls().isEmpty && NativeWallpaper.takeRefreshCalls().isEmpty,
                         "An unpublished catalog must block native updates")
            repairedCatalog = (try? FileManager.default.removeItem(at: catalog)) != nil
        }
        editDimming("ocean", to: 0.4, in: library)
        editDimming("ember", to: 0.4, in: library)
        let warning = await library.finishNativeWork()
        withExtendedLifetime(recovery) {}
        precondition(repairedCatalog && warning == nil)
        precondition(NativeWallpaper.takeRefreshCalls().map(\.id) == ["ocean", "ember"])
        let published = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: catalog))
        precondition(published.items.first { $0.id == "ocean" }?.dimming == 0.4)
        print("PASS: catalog failure retries publication before performing native updates")
    }

    @MainActor static func verifyBoundedRetries(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        await library.finishNativeWork()
        let display = "cleanup"
        library.screens = []
        library.mirrorDisplays = [(display, "Cleanup display")]
        library.state.displayMode = "perDisplay"
        library.state.assign("cosmos", display: display)
        library.state.nativePlayback[display] = true
        NativeWallpaper.injectFailures(applying: [display: 10], refreshing: ["ocean": 10])
        library.remove(library.state.item("cosmos")!)
        editDimming("ocean", to: 0.2, in: library)
        let warning = await library.finishNativeWork()
        precondition(warning?.contains("1 display update and 1 wallpaper edit pending") == true)
        precondition(NativeWallpaper.takeApplyCalls().count == 3)
        precondition(NativeWallpaper.takeRefreshCalls().count == 3)
        let saved = try library.disk.load()
        precondition(saved.nativeCleanupDisplays == [display])
        let repeatedWarning = await library.finishNativeWork()
        precondition(repeatedWarning == warning)
        precondition(NativeWallpaper.takeApplyCalls().isEmpty && NativeWallpaper.takeRefreshCalls().isEmpty,
                     "Quit must not restart exhausted retries")

        NativeWallpaper.injectFailures()
        NativeWallpaper.pauseNextRefresh()
        editDimming("ocean", to: 0.3, in: library)
        let drain = Task { @MainActor in await library.finishNativeWork() }
        let deadline = Date().addingTimeInterval(5)
        while !NativeWallpaper.hasStarted() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(NativeWallpaper.item?.id == "ocean" && NativeWallpaper.item?.dimming == 0.3)
        editDimming("ocean", to: 0.5, in: library)
        NativeWallpaper.release.signal()
        let recovered = await drain.value
        precondition(recovered == nil)
        precondition(NativeWallpaper.takeApplyCalls().map(\.displays) == [[display]])
        precondition(NativeWallpaper.takeRefreshCalls().map(\.dimming) == [0.3, 0.5])
        let final = try library.disk.load()
        precondition(final.nativeCleanupDisplays.isEmpty && final.item("ocean")?.dimming == 0.5)
        print("PASS: Quit reports exhausted retries and a later pass preserves an edit queued during refresh")
    }

    @MainActor static func verifyAssignmentSaveFailure(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        await library.finishNativeWork()
        let display = "manifest-cleanup"
        library.screens = []
        library.mirrorDisplays = [(display, "Cleanup display")]
        library.state.displayMode = "perDisplay"
        library.state.assign("aurora", display: display)
        library.state.nativePlayback[display] = true
        let release = NativeWallpaper.pauseNextCleanup()
        library.remove(library.state.item("aurora")!)
        let drain = Task { @MainActor in await library.finishNativeWork() }
        let deadline = Date().addingTimeInterval(5)
        var calls: [NativeWallpaper.ApplyCall] = []
        while calls.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            calls = NativeWallpaper.takeApplyCalls()
        }
        precondition(calls.map(\.displays) == [[display]])
        let manifest = library.disk.manifest
        let backup = root.appendingPathComponent("original-library.json")
        try FileManager.default.moveItem(at: manifest, to: backup)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data("block replacement".utf8).write(to: manifest.appendingPathComponent("blocker"))
        release.signal()
        let failure = await drain.value
        precondition(failure?.contains("1 display update") == true)
        precondition(NativeWallpaper.takeApplyCalls().map(\.displays) == [[display], [display]])
        precondition(library.state.nativeCleanupDisplays == [display] && library.state.nativePlayback[display] == true)

        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.moveItem(at: backup, to: manifest)
        editDimming("ocean", to: 0.3, in: library)
        let recovered = await library.finishNativeWork()
        precondition(recovered == nil && NativeWallpaper.takeApplyCalls().map(\.displays) == [[display]])
        precondition(NativeWallpaper.takeRefreshCalls().map(\.id) == ["ocean"])
        let saved = try library.disk.load()
        precondition(saved.nativeCleanupDisplays.isEmpty && saved.nativePlayback[display] == false)
        print("PASS: a failed assignment acknowledgment stays pending and retries after manifest writes recover")
    }

    @MainActor static func editDimming(_ id: String, to dimming: Double, in library: Library) {
        var wallpaper = library.state.item(id)!
        wallpaper.dimming = dimming
        precondition(library.edit(wallpaper))
    }
}
