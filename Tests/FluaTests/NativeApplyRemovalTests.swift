import AppKit
import Foundation

extension Bundle { static var module: Bundle { Bundle.main } }

@main struct NativeApplyRemovalTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flua-apply-removal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        let source = URL(fileURLWithPath: "Resources/AppIcon.png")
        guard let importTask = library.importMedia([source]) else { preconditionFailure("Could not start import") }
        await importTask.value
        let imported = library.lastImportIDs
        let notice = library.importNotice
        precondition(imported.count == 1 && notice != nil, "Import fixture failed")
        let wallpaper = library.state.item("aurora")!
        precondition(!library.screens.isEmpty, "A display is required for this test")
        let mac = "mirrored-mac"
        library.state.assign("ember", display: mac)
        library.state.assign("ocean", display: "offline")
        library.mirrorDisplays = [(displayID(library.screens[0]), "TV"), (mac, "Built-in Display")]
        precondition(library.targetAssignments.count == library.screens.count + 1)
        library.selection = wallpaper.id
        library.applySelected()
        let deadline = Date().addingTimeInterval(10)
        var started = false
        while !started && Date() < deadline {
            started = NativeWallpaper.hasStarted()
            if !started { try await Task.sleep(for: .milliseconds(5)) }
        }
        precondition(started && library.nativeSetupBusy, "Apply did not reach the delayed native boundary")
        library.remove(wallpaper)
        let retained = library.state.item(wallpaper.id) != nil
        let reported = library.error != nil
        library.undoImport()
        precondition(library.lastImportIDs == imported && library.importNotice == notice && library.state.item(imported[0]) != nil, "Undo must remain available after native work")
        NativeWallpaper.release.signal()
        await library.finishNativeWork()
        precondition(retained && reported, "Removal must be rejected while native Apply is active")
        precondition(library.state.nativePlayback.values.contains(true), "Apply did not record active playback")
        for id in library.screens.map(displayID) where library.state.nativePlayback[id] == true {
            precondition(library.state.displays[id]?.desktop.wallpaperID == wallpaper.id || library.state.nativeCleanupDisplays.contains(id), "Active playback lacks an assignment or cleanup request")
        }
        let saved = try LibraryDisk(root: root).load()
        precondition(saved.item(wallpaper.id) != nil && saved.nativePlayback == library.state.nativePlayback)
        precondition(saved.nativePlayback[mac] == true && saved.displays["offline"]?.desktop.wallpaperID == "ocean")
        var restored = saved
        _ = restored.synchronizeMirrored(displayIDs: [mac])
        precondition(restored.displays[mac]?.desktop.wallpaperID == wallpaper.id)
        let tv = displayID(library.screens[0])
        library.setPlaybackMode("perDisplay")
        library.selectedDisplayIDs = [mac]
        library.selection = "cosmos"
        NativeWallpaper.release.signal()
        library.applySelected()
        await library.finishNativeWork()
        precondition(NativeWallpaper.hasStarted())
        let independent = try LibraryDisk(root: root).load()
        precondition(independent.displayMode == "perDisplay")
        precondition(independent.displays[mac]?.desktop.wallpaperID == "cosmos")
        precondition(independent.displays[tv] == saved.displays[tv])
        let targets = independent.nativeRestorationDisplays(connected: [mac, tv])
        precondition(targets == [mac, tv])
        let choices = try NativeWallpaperStore.assignments(from: independent, displays: targets, root: root, provider: NativeWallpaper.identifier)
        guard let macChoice = choices[mac]?.desktop?["Configuration"] as? Data,
              let tvChoice = choices[tv]?.desktop?["Configuration"] as? Data else {
            preconditionFailure("Both physical displays need a desktop choice")
        }
        precondition(macChoice != tvChoice)
        precondition(!library.restoreAssignments(preferredDisplay: tv))
        print("PASS: separate physical display choices persist during macOS mirroring and survive a primary change")
        library.mirrorDisplays.append(("third", "Third display"))
        library.toggleDisplay("third")
        library.setSurfaceMode(.still)
        library.selection = "ember"
        NativeWallpaper.release.signal()
        library.applySelected()
        await library.finishNativeWork()
        let subset = try LibraryDisk(root: root).load()
        precondition(subset.displays[tv] == independent.displays[tv])
        for id in [mac, "third"] {
            precondition(subset.displays[id]?.desktop.wallpaperID == "ember")
            precondition(subset.displays[id]?.desktop.mode == .still && subset.nativePlayback[id] == true)
            library.toggleDisplay(id)
        }
        precondition(!library.hasTargets)
        library.selection = "ocean"
        library.applySelected()
        precondition(!library.nativeSetupBusy && library.state.displays == subset.displays)
        print("PASS: a noncontiguous display selection preserves other choices and empty selection does nothing")
        library.undoImport()
        precondition(library.lastImportIDs.isEmpty && library.state.item(imported[0]) == nil, "Undo did not resume after Apply")
        library.remove(wallpaper)
        precondition(library.state.item(wallpaper.id) == nil, "Removal did not resume after Apply")
        print("PASS: removal is rejected during native Apply and leaves a saved assignment")
        try await verifyPlaybackControls(root: root.appendingPathComponent("Controls"))
        try await verifyScheduledPlaylistApply(root: root.appendingPathComponent("ScheduledPlaylist"))
    }

    @MainActor static func verifyPlaybackControls(root: URL) async throws {
        NativeWallpaper.catalogURL = root.appendingPathComponent("catalog.json")
        let library = try Library(root: root)
        library.tick?.invalidate()
        library.screens = []
        library.mirrorDisplays = [("first", "First"), ("second", "Second")]
        // Let initialization finish before setting the synthetic display state.
        await library.finishNativeWork()
        library.updatePlaylist("ambient", shuffle: false)
        let displays = library.connectedDisplays.map(\.id)
        let initialDate = Date(timeIntervalSince1970: 0)
        _ = NativeWallpaper.takeCall()

        for (savedMode, shownMode, selection) in [
            ("mirrored", "perDisplay", Set<String>()),
            ("mirrored", "perDisplay", Set(["second"])),
            ("perDisplay", "mirrored", Set<String>()),
            ("perDisplay", "mirrored", Set(["second"]))
        ] {
            let mirrored = shownMode == "mirrored"
            let targets = mirrored ? displays : displays.filter(selection.contains)
            library.state.displayMode = savedMode
            for id in displays {
                library.state.assign("cosmos", display: id, playlistID: "ambient", now: initialDate)
                library.state.nativePlayback[id] = true
            }
            library.selectedDisplayIDs = selection
            library.setPlaybackMode(shownMode)
            let original = library.state.displays
            let scenario = "\(savedMode) → \(shownMode), selection \(selection)"
            precondition(library.hasTargets == !targets.isEmpty && library.hasActivePlaylist == !targets.isEmpty, scenario)

            let apply = targets.isEmpty ? nil : NativeWallpaper.Call(operation: "apply", displays: targets, mirrored: mirrored)
            for (wallpaper, action) in [
                ("aurora", { library.startPlaylist("ambient") }),
                ("ocean", { library.advancePlaylists(force: true) }),
                ("aurora", { library.advancePlaylists(force: true, backwards: true) })
            ] {
                NativeWallpaper.release.signal()
                action()
                await library.finishNativeWork()
                let call = NativeWallpaper.takeCall()
                if call == nil { NativeWallpaper.clearUnusedRelease() }
                precondition(call == apply, "Expected native Apply for \(scenario)")
                for id in displays {
                    if targets.contains(id) {
                        precondition(library.state.displays[id]?.desktop.wallpaperID == wallpaper, scenario)
                    } else {
                        precondition(library.state.displays[id] == original[id], scenario)
                    }
                }
            }

            library.stop()
            await library.finishNativeWork()
            let stop = targets.isEmpty ? nil : NativeWallpaper.Call(operation: "stop", displays: targets, mirrored: mirrored)
            precondition(NativeWallpaper.takeCall() == stop, "Expected native Stop for \(scenario)")
            for id in displays {
                precondition(library.state.nativePlayback[id] == !targets.contains(id), scenario)
            }
            precondition(library.state.displayMode == savedMode && library.playbackMode == shownMode, scenario)
            if !targets.isEmpty {
                let saved = try library.disk.load()
                precondition(saved.displayMode == savedMode && saved.displays == library.state.displays, scenario)
            }
        }
        library.state.displayMode = "perDisplay"
        library.state.displays.removeAll()
        library.state.assign("ocean", display: "second", playlistID: "ambient")
        library.state.assign("ember", display: "second", surface: .lockScreen)
        let lockScreen = library.state.displays["second"]?.lockScreen
        let perDisplayApply = NativeWallpaper.Call(operation: "apply", displays: displays, mirrored: false)
        for (wallpaper, action) in [
            ("cosmos", { library.advancePlaylists(force: true) }),
            ("aurora", { library.startPlaylist("ambient") })
        ] {
            NativeWallpaper.release.signal()
            action()
            await library.finishNativeWork()
            precondition(NativeWallpaper.takeCall() == perDisplayApply, "Different Lock Screen choices need per-display native storage")
            precondition(library.state.displays["first"]?.desktop.wallpaperID == wallpaper)
            precondition(library.state.displays["second"]?.desktop.wallpaperID == wallpaper)
            precondition(library.state.displays["first"]?.lockScreen == nil)
            precondition(library.state.displays["second"]?.lockScreen == lockScreen)
        }
        print("PASS: playback controls use displayed modes and selections at the native boundary")
    }

    @MainActor static func verifyScheduledPlaylistApply(root: URL) async throws {
        for mode in ["perDisplay", "mirrored"] {
            let testRoot = root.appendingPathComponent(mode)
            NativeWallpaper.catalogURL = testRoot.appendingPathComponent("catalog.json")
            let library = try Library(root: testRoot)
            library.tick?.invalidate()
            await library.finishNativeWork()

            let displays = ["first", "second"]
            library.screens = []
            library.mirrorDisplays = [("first", "First"), ("second", "Second")]
            library.state.displayMode = mode
            library.selectedDisplayIDs = Set(displays)
            library.state.playlists = [Playlist(id: "single", name: "Single eligible item", items: ["aurora", "ocean"], interval: 60)]
            library.state.blockedTags = ["water"]
            let expectedApply = NativeWallpaper.Call(operation: "apply", displays: displays, mirrored: mode == "mirrored")
            func run(_ action: () -> Void) async -> NativeWallpaper.Call? {
                NativeWallpaper.release.signal()
                action()
                await library.finishNativeWork()
                let call = NativeWallpaper.takeCall()
                if call == nil { NativeWallpaper.clearUnusedRelease() }
                return call
            }

            let started = await run { library.startPlaylist("single") }
            precondition(started == expectedApply)
            let start = try library.disk.load().displays["first"]!.desktop.changedAt
            for seconds in [59, 60, 119, 120] {
                let now = start.addingTimeInterval(Double(seconds))
                let call = await run { library.advancePlaylists(force: false, now: now) }
                precondition(call == nil, "Scheduled replay of the same wallpaper unexpectedly reached native Apply in \(mode)")
                let saved = try library.disk.load()
                let completedIntervals = seconds / 60
                for id in displays {
                    let desktop = saved.displays[id]?.desktop
                    precondition(desktop?.wallpaperID == "aurora")
                    precondition(desktop?.changedAt == start.addingTimeInterval(Double(completedIntervals * 60)))
                    precondition(desktop?.history ?? [] == Array(repeating: "aurora", count: completedIntervals))
                }
            }

            let manualTime = start.addingTimeInterval(121)
            let manual = await run { library.advancePlaylists(force: true, now: manualTime) }
            precondition(manual == expectedApply, "Manual replay must still reach native Apply in \(mode)")

            let nextDue = manualTime.addingTimeInterval(60)
            if mode == "mirrored" {
                library.state.setMode(.still, display: "first", surface: .desktop)
                let modeChange = await run { library.advancePlaylists(force: false, now: nextDue) }
                precondition(modeChange == expectedApply, "A rendering mode change must apply to the mirrored group")
                precondition(library.state.displays["second"]?.desktop.mode == .still)
            } else {
                library.state.playlists.append(Playlist(id: "fixed", name: "Fixed", items: ["aurora"], interval: 60))
                library.state.assign("aurora", display: "first", playlistID: "fixed", now: manualTime)
                library.state.blockedTags = []
                let wallpaperChange = await run { library.advancePlaylists(force: false, now: nextDue) }
                precondition(wallpaperChange == NativeWallpaper.Call(operation: "apply", displays: ["second"], mirrored: false))
                precondition(library.state.displays["second"]?.desktop.wallpaperID == "ocean")
            }

            library.selectedDisplayIDs = ["second"]
            library.selection = library.state.displays["second"]?.desktop.wallpaperID
            let explicitApply = await run { library.applySelected() }
            let explicitTargets = mode == "mirrored" ? displays : ["second"]
            precondition(explicitApply == NativeWallpaper.Call(operation: "apply", displays: explicitTargets, mirrored: mode == "mirrored"))
        }
        print("PASS: scheduling a single eligible wallpaper saves its timer and skips native replay")
    }
}
