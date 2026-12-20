import AppKit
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
            let expected = NativeWallpaper.ApplyCall(displays: targets,
                assignedDisplays: mirrored ? [unrelated] : [], mirrored: mirrored, clearingUnassigned: true)
            let calls = NativeWallpaper.takeApplyCalls()
            precondition(calls == [expected], "Unexpected refresh in \(testRoot.lastPathComponent): \(calls), error \(String(describing: library.error))")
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
}
