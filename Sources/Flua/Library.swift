import AppKit
import AVFoundation
import Combine
import CoreImage
import ServiceManagement
import UniformTypeIdentifiers

@MainActor final class Library: ObservableObject {
    @Published var state: LibraryState
    @Published private var configurationDraft = ConfigurationDraft()
    @Published private var wallpaperDrafts: [String: Wallpaper] = [:]
    @Published var selection: String? = "aurora"
    @Published var section: String = "all"
    @Published var query = ""
    @Published var filter = LibraryFilter()
    @Published var browseSort = "name"
    @Published var surface: WallpaperSurface = .desktop
    @Published var selectedDisplayIDs: Set<String> = []
    @Published var screens = NSScreen.screens
    var mirrorDisplays = onlineMirrorDisplays()
    @Published var error: String?
    @Published var importing = false
    @Published private(set) var isQuitting = false
    @Published var importNotice: String?
    private(set) var lastImportIDs: [String] = []
    @Published var nativeSetupBusy = false {
        didSet {
            // Apply, Stop and refresh can replace the provider themselves.
            if nativeSetupBusy { stopWatchingProvider() }
            else if monitoringPlayback { watchProvider() }
        }
    }
    @Published var batteryPower = BatteryPower.current
    @Published var activity = "Choose a wallpaper to preview and set on your desktop."
    @Published var thumbnails: [String: NSImage] = [:]
    let disk: LibraryDisk
    private let systemPlaybackEnabled: Bool
    var tick: Timer?
    private var screenObserver: NSObjectProtocol?
    private var presenceObserver: NSObjectProtocol?
    private var presenceRevision = 0
    private var saveBlocked = false
    private var catalogRevision = 0
    private var monitoringPlayback = false
    private var providerLookup: Task<Void, Never>?
    private(set) var providerExit: DispatchSourceProcess?
    private var providerExits: [ContinuousClock.Instant] = []
    private var nativeRefreshTask: Task<Void, Never>?
    private var nativeRefreshDebouncing = false
    private var nativeRefreshPassesRemaining = 0
    private var nativeRefreshFailure: String?
    private let imageThumbnailQueue = DispatchQueue(label: "Flua.ImageThumbnails", qos: .utility)
    private var thumbnailPublicationTask: Task<Void, Never>?
    private var automaticPlaylistPlaybackEnabled = false
    private var stoppedNativeDisplays = Set<String>()
    private var pendingNativeAssignmentDisplays = Set<String>()
    private var pendingNativeEdits: [String: UUID] = [:]
    private var importTasks = Set<UUID>()
    private var mediaTransferTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingCatalogImports = Set<String>()
    var onChange: (() -> Void)?
    var mediaInspectionLoader: @Sendable (URL, String, Double) async -> MediaInspection = {
        await MediaInspection.load(url: $0, kind: $1, thumbnail: $2)
    }

    init(root: URL, systemPlaybackEnabled: Bool = true) throws {
        self.systemPlaybackEnabled = systemPlaybackEnabled
        disk = try LibraryDisk(root: root)
        do { state = try disk.load() }
        catch { state = .initial; saveBlocked = true; self.error = error.localizedDescription }
        stoppedNativeDisplays = Set(state.nativePlayback.filter { !$0.value }.keys)
        selection = state.wallpapers.first(where: { !state.isBlocked($0) })?.id
        selectedDisplayIDs = Set(connectedIDs.prefix(1))
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let previousDisplays = self.connectedIDs
                let wasMirroring = !self.mirrorDisplays.isEmpty
                self.mirrorDisplays = onlineMirrorDisplays()
                self.screens = NSScreen.screens
                // “Optimize for” can change the effective screen without changing mirror membership.
                let checkMirrors = wasMirroring || !self.mirrorDisplays.isEmpty
                let restore = self.state.nativeRestorationDisplays(connected: self.connectedIDs,
                    previouslyConnected: checkMirrors ? [] : previousDisplays)
                self.selectedDisplayIDs.formIntersection(self.connectedIDs)
                let source = previousDisplays.first { self.state.nativePlayback[$0] == true }
                if self.restoreAssignments(preferredDisplay: source) { self.save() }
                if !restore.isEmpty {
                    Task { @MainActor [weak self] in self?.restoreNativeAssignments(displays: restore) }
                }
            }
        }
        tick = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshBatteryPower()
                self.advancePlaylists(force: false)
            }
        }
        RunLoop.main.add(tick!, forMode: .common)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.restoreAssignments() { self.save() }
            self.makeThumbnails()
            self.backfillMetadata()
        }
    }
    var selected: Wallpaper? { selection.flatMap { previewWallpaper($0) } }
    func previewWallpaper(_ id: String) -> Wallpaper? {
        guard var value = state.item(id) else { return nil }
        if let draft = wallpaperDrafts[id] {
            value.fit = draft.fit
            value.speed = draft.speed
            value.dimming = draft.dimming
        }
        return value
    }
    func editConfiguration(_ value: Wallpaper) {
        wallpaperDrafts[value.id] = value
    }
    private var configuredState: LibraryState { configurationDraft.applying(to: state) }
    var visible: [Wallpaper] {
        var collection = state
        if importNotice != nil, section == "all" {
            collection.wallpapers = state.wallpapers.filter { !state.isBlocked($0) || lastImportIDs.contains($0.id) }
            collection.blockedTags = []
        }
        return collection.browsing(section: section, query: query, filter: filter, sort: browseSort)
    }
    var eligible: [Wallpaper] { state.browsing(section: "all", query: query, filter: filter) }
    func filterTag(_ tag: String) {
        importNotice = nil
        filter.tags.formUnion(normalizedTags(tag))
        section = "all"
    }
    func clearFilters() { filter = LibraryFilter(); query = ""; browseSort = "name" }
    @discardableResult func blockTags(_ text: String) -> Bool {
        guard commitStateMutation({ state in
            state.blockedTags = normalizedTags((state.blockedTags + normalizedTags(text)).joined(separator: ","))
        }) else { return false }
        importNotice = nil
        clearBlockedSelection()
        return true
    }
    func unblockTag(_ tag: String) {
        commitStateMutation { $0.blockedTags.removeAll { normalizedTags($0) == normalizedTags(tag) } }
    }
    private func clearBlockedSelection() {
        if let w = selected, state.isBlocked(w) { selection = nil }
    }
    var sectionTitle: String {
        switch section {
        case "downloads": return "Discover Wallpapers"
        case "discover": return "Wallpapers"
        case "browse": return "Wallpapers"
        case "favorites": return "Favorites"
        case "imports": return "Wallpapers"
        case "all": return "Wallpapers"
        default:
            if section.hasPrefix("playlist:") { return state.playlist(String(section.dropFirst(9)))?.name ?? "Playlist" }
            return "Library"
        }
    }
    var playbackMode: String { resolvedDisplayMode(configuredState.displayMode) }
    var connectedDisplays: [(id: String, name: String)] {
        let visible = screens.map { (id: displayID($0), name: $0.localizedName) }
        return visible + mirrorDisplays.filter { mirror in !visible.contains { $0.id == mirror.id } }
    }
    private var connectedIDs: [String] { connectedDisplays.map(\.id) }
    private func targetIDs(mode: String) -> [String] {
        mode == "mirrored" ? connectedIDs : connectedIDs.filter(selectedDisplayIDs.contains)
    }
    var hasTargets: Bool { !targetIDs(mode: playbackMode).isEmpty }
    func toggleDisplay(_ id: String) {
        selectedDisplayIDs.formSymmetricDifference([id])
        if surfacesLinked { surface = .desktop }
    }
    var hasActivePlaylist: Bool {
        !nativeSetupBusy && targetIDs(mode: playbackMode).contains { id in
            return state.nativePlayback[id] != false
                && state.playlist(state.displays[id]?.selection(for: surface)?.playlistID) != nil
        }
    }
    func setPlaybackMode(_ mode: String) {
        let ids = connectedIDs
        configurationDraft.changes.append(.displayMode(mode, displays: ids, preferredSource: ids.first(where: selectedDisplayIDs.contains)))
    }
    var targetAssignments: [DisplayAssignment] {
        targetIDs(mode: playbackMode).map { configuredState.displays[$0] ?? DisplayAssignment() }
    }
    var surfacesLinked: Bool { !targetAssignments.isEmpty && targetAssignments.allSatisfy(\.surfacesLinked) }
    var surfaceMode: WallpaperMode? {
        let modes = targetAssignments.map { $0.selection(for: surface)?.mode ?? .animated }
        guard let first = modes.first, modes.allSatisfy({ $0 == first }) else { return nil }
        return first
    }
    func surfaceSummary(_ surface: WallpaperSurface) -> String {
        let summaries = targetAssignments.map { assignment in
            let selection = assignment.selection(for: surface) ?? SurfaceAssignment()
            let title = state.item(selection.wallpaperID)?.title ?? "Unassigned"
            return "\(title) · \(selection.mode == .still ? "Still" : "Animated")"
        }
        guard let first = summaries.first else { return "No display" }
        return summaries.allSatisfy { $0 == first } ? first : "Mixed assignments"
    }
    func setSurfaceMode(_ mode: WallpaperMode) {
        configurationDraft.changes.append(.surfaceMode(mode, displays: targetIDs(mode: playbackMode), surface: surface))
    }
    func setSurfacesLinked(_ linked: Bool) {
        configurationDraft.changes.append(.surfacesLinked(linked, displays: targetIDs(mode: playbackMode)))
        // Linked surfaces have no independent Lock Screen target.
        if linked && surface == .lockScreen { surface = .desktop }
    }
    @discardableResult func save() -> Bool { save(nil) }
    private func save(_ updated: LibraryState?) -> Bool {
        guard !saveBlocked else { error = LibraryError.invalidLibrary.localizedDescription; return false }
        do {
            try disk.saveManifest(updated ?? state)
            if let updated { state = updated }
            publishCatalog()
        } catch {
            self.error = error.localizedDescription
            onChange?()
            return false
        }
        onChange?()
        return true
    }
    @discardableResult private func commitStateMutation(_ mutation: (inout LibraryState) -> Void) -> Bool {
        var updated = state
        mutation(&updated)
        return save(updated)
    }
    private func publishCatalog() {
        catalogRevision += 1
        let revision = catalogRevision
        let report: @MainActor @Sendable (Error?) -> Void = { [weak self] catalogError in
            guard let self, revision == self.catalogRevision, let catalogError else { return }
            self.error = "Library saved, but wallpaper catalog could not be updated. A later save will retry: \(catalogError.localizedDescription)"
        }
        disk.publishCatalog(state) { catalogError in
            DispatchQueue.main.async { report(catalogError) }
        }
    }
    @MainActor func finishCatalogWrites() async {
        while true {
            if thumbnailPublicationTask != nil {
                thumbnailPublicationTask?.cancel()
                thumbnailPublicationTask = nil
                if !saveBlocked { publishCatalog() }
            }
            let revision = catalogRevision
            await disk.finishCatalogWrites()
            // Worker completions dispatch warnings before this main-queue barrier.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            if revision == catalogRevision && thumbnailPublicationTask == nil { return }
        }
    }
    func setPreference<Value>(_ key: WritableKeyPath<LibraryState, Value>, to value: Value) {
        commitStateMutation { $0[keyPath: key] = value }
    }
    var showsBatteryPauseTip: Bool {
        batteryPower.hasInternalBattery && state.batteryPauseTip == .offered && !state.pauseOnBattery && !state.pauseOnLowBattery
    }
    func dismissBatteryPauseTip() {
        commitStateMutation { $0.batteryPauseTip = .dismissed }
    }
    func setBatteryPause(_ setting: WritableKeyPath<LibraryState, Bool>, enabled: Bool) {
        commitStateMutation { state in
            state[keyPath: setting] = enabled
            if enabled { state.batteryPauseTip = .dismissed }
        }
    }
    private var hasAppliedAnimatedWallpaper: Bool {
        screens.contains { screen in
            let id = displayID(screen)
            return state.nativePlayback[id] == true && WallpaperSurface.allCases.contains {
                state.hasAnimatedWallpaper(on: id, surface: $0)
            }
        }
    }
    var batteryPauseStatus: String? {
        guard let reason = batteryPower.pauseReason(for: state.playbackPolicy), hasAppliedAnimatedWallpaper else { return nil }
        return "Wallpaper paused · \(reason.detail)"
    }
    private func refreshBatteryPower() {
        guard (state.pauseOnBattery || state.pauseOnLowPower == true || state.pauseOnLowBattery), hasAppliedAnimatedWallpaper else { return }
        let power = BatteryPower.current
        if power != batteryPower { batteryPower = power }
    }
    private func offerBatteryPauseTip(after assignments: [String: NativeWallpaperStore.Assignment], surface: WallpaperSurface?) {
        guard state.batteryPauseTip == nil, !state.pauseOnBattery, !state.pauseOnLowBattery,
              batteryPower.hasInternalBattery, let surface,
              assignments.keys.contains(where: { state.hasAnimatedWallpaper(on: $0, surface: surface) }) else { return }
        commitStateMutation { $0.batteryPauseTip = .offered }
    }
    @MainActor func applySelected() {
        guard !nativeSetupBusy, hasTargets, let w = selected else { return }
        var updated = configuredState
        if !wallpaperDrafts.isEmpty {
            for index in updated.wallpapers.indices {
                guard let draft = wallpaperDrafts[updated.wallpapers[index].id] else { continue }
                updated.wallpapers[index].fit = draft.fit
                updated.wallpapers[index].speed = draft.speed
                updated.wallpapers[index].dimming = draft.dimming
            }
        }
        let ids = targetIDs(mode: resolvedDisplayMode(updated.displayMode))
        let now = Date()
        for id in ids { updated.assign(w.id, display: id, surface: surface, now: now) }
        guard save(updated) else { return }
        configurationDraft = ConfigurationDraft()
        wallpaperDrafts.removeAll()
        applySavedNativeAssignments(displays: ids, surface: surface)
    }
    @MainActor func startPlaylist(_ id: String) {
        let mode = playbackMode
        let ids = targetIDs(mode: mode)
        guard !nativeSetupBusy, !ids.isEmpty else { return }
        guard let p = state.playlist(id) else { error = "This playlist is unavailable."; return }
        guard let w = state.playableItems(in: p).first else { error = "This playlist has no playable wallpapers. Unblock a wallpaper or add another one."; return }
        let now = Date()
        let previousState = state
        for id in ids { state.assign(w.id, display: id, surface: surface, playlistID: p.id, now: now) }
        guard save() else { state = previousState; return }
        activity = "Playlist: \(p.name)"
        applySavedNativeAssignments(displays: ids, surface: surface, playlistMirroring: mode == "mirrored")
    }
    @discardableResult func restoreAssignments(preferredDisplay: String? = nil) -> Bool {
        let previousDisplays = state.displays
        if resolvedDisplayMode(state.displayMode) == "mirrored" {
            _ = state.synchronizeMirrored(displayIDs: connectedIDs, preferredSource: preferredDisplay)
        }
        return state.displays != previousDisplays
    }
    @MainActor func advancePlaylists(force: Bool, backwards: Bool = false, allDisplays: Bool = false, now: Date = Date()) {
        guard !nativeSetupBusy, force || automaticPlaylistPlaybackEnabled, !state.paused || force else { return }
        let displayIDs = connectedIDs
        let usesDisplaySelection = force && !allDisplays
        let mode = usesDisplaySelection ? playbackMode : resolvedDisplayMode(state.displayMode)
        let mirrored = mode == "mirrored"
        let targets = usesDisplaySelection ? targetIDs(mode: mode) : displayIDs
        let surfaces = force ? [surface] : WallpaperSurface.allCases
        for key in targets {
            if !force && stoppedNativeDisplays.contains(key) { continue }
            for targetSurface in surfaces {
                guard targetSurface != .lockScreen || !surfaces.contains(.desktop) || state.displays[key]?.surfacesLinked != true,
                      let assignment = state.displays[key]?.selection(for: targetSurface),
                      let playlist = state.playlist(assignment.playlistID),
                      force || now.timeIntervalSince(assignment.changedAt) >= (playlist.interval ?? state.interval) else { continue }
                guard state.playableItems(in: playlist).isEmpty else { continue }
                error = "A playlist has no playable wallpapers. Unblock a wallpaper or add another one."
            }
        }
        var next = state
        let changed = next.advancePlaylists(displayIDs: displayIDs, targetDisplayIDs: targets,
            stoppedDisplayIDs: stoppedNativeDisplays, surfaces: surfaces,
            mirrored: mirrored, now: now, force: force, backwards: backwards)
        guard !changed.isEmpty else { return }
        let previousState = state
        state = next
        guard save() else { state = previousState; return }

        let advancedDisplays = displayIDs.filter { changed[$0] != nil }
        let nativeChanges = force ? advancedDisplays : next.nativeAssignmentChanges(from: previousState.displays, displays: advancedDisplays)
        guard !nativeChanges.isEmpty else { return }
        // Keep the mirrored group together when any of its choices changes.
        let applyDisplays = mirrored ? advancedDisplays : nativeChanges
        applySavedNativeAssignments(displays: usesDisplaySelection && mirrored ? targets : applyDisplays,
            surface: usesDisplaySelection ? surface : nil, playlistMirroring: usesDisplaySelection ? mirrored : nil)
    }
    func stop() {
        let mode = playbackMode
        let ids = targetIDs(mode: mode)
        guard !nativeSetupBusy, !ids.isEmpty else { return }
        if systemPlaybackEnabled {
            guard NativeWallpaper.available else { error = NativeWallpaper.explanation; return }
            guard NativeWallpaper.catalogURL.resolvingSymlinksInPath() == disk.catalog.resolvingSymlinksInPath() else {
                error = "This build uses a different library. Rebuild it with FLUA_CATALOG_PATH set to this library’s catalog.json."
                return
            }
        }
        let now = Date()
        if nativeRoutingAvailable {
            let mirrored = mode == "mirrored"
            let root = disk.root
            nativeSetupBusy = true
            Task { @MainActor in
                defer { nativeSetupBusy = false }
                do {
                    let nativeStopped = try await Task.detached { try NativeWallpaper.stop(displays: ids, mirrored: mirrored, root: root) }.value
                    pendingNativeAssignmentDisplays.subtract(ids)
                    state.nativeCleanupDisplays.subtract(ids)
                    for id in ids {
                        if !nativeStopped && !stoppedNativeDisplays.contains(id) {
                            if state.nativePlayback[id] != nil {
                                state.nativePlayback[id] = false
                                stoppedNativeDisplays.insert(id)
                            } else { state.stop(display: id, now: now) }
                        }
                    }
                    if nativeStopped {
                        stoppedNativeDisplays.formUnion(ids)
                        for id in ids { state.nativePlayback[id] = false }
                        save()
                        activity = "Wallpapers stopped. Previous system wallpapers restored; saved choices retained."
                    } else {
                        activity = "Wallpaper stopped. Your system wallpaper is visible."
                        save()
                    }
                } catch { self.error = error.localizedDescription }
            }
            return
        }
        for id in ids {
            if state.nativePlayback[id] != nil {
                state.nativePlayback[id] = false
                stoppedNativeDisplays.insert(id)
            } else { state.stop(display: id, now: now) }
        }
        activity = "Wallpaper stopped. Your system wallpaper is visible."
        save()
    }
    func togglePlaylistPause() {
        guard commitStateMutation({ $0.paused.toggle() }) else { return }
        activity = state.paused ? "Playlists paused. Wallpapers keep playing." : "Playlists resumed."
    }
    private var nativeRoutingAvailable: Bool {
        systemPlaybackEnabled && NativeWallpaper.available && NativeWallpaper.catalogURL.resolvingSymlinksInPath() == disk.catalog.resolvingSymlinksInPath()
    }
    func recoverNativeWallpaperOnLaunch() {
        guard !saveBlocked, nativeRoutingAvailable else { return }
        monitoringPlayback = true
        recoverNativeWallpaper()
    }
    private func stopWatchingProvider() {
        providerLookup?.cancel()
        providerExit?.cancel()
        providerExit = nil
    }
    private func watchProvider() {
        guard state.nativePlayback.isEmpty || state.nativePlayback.values.contains(true) else { return }
        providerLookup = Task { [weak self] in
            do {
                let pid = try await Task.detached { try NativeWallpaper.providerPID() }.value
                guard !Task.isCancelled, let self, let pid else { return }
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                source.setEventHandler { [weak self] in
                    guard let self, self.providerExit?.handle == UInt(pid) else { return }
                    self.stopWatchingProvider()
                    let now = ContinuousClock.now
                    self.providerExits.removeAll { $0.duration(to: now) >= .seconds(60) }
                    guard self.providerExits.count < 3 else {
                        self.error = "The wallpaper extension keeps exiting. Set your wallpaper again to retry."
                        return
                    }
                    self.providerExits.append(now)
                    self.recoverNativeWallpaper()
                }
                providerExit = source
                source.activate()
            } catch {
                if !Task.isCancelled { self?.error = error.localizedDescription }
            }
        }
    }
    private func recoverNativeWallpaper() {
        guard !saveBlocked, nativeRoutingAvailable, !nativeSetupBusy else { return }
        let root = disk.root
        nativeSetupBusy = true
        Task { @MainActor in
            defer { nativeSetupBusy = false }
            do { try await Task.detached { try NativeWallpaper.recoverPlayback(root: root) }.value }
            catch { self.error = error.localizedDescription }
        }
    }
    @MainActor private func restoreNativeAssignments(displays: [String]? = nil) {
        guard !saveBlocked, nativeRoutingAvailable else { return }
        let ids = state.nativeRestorationDisplays(connected: connectedIDs).filter { displays?.contains($0) ?? true }
        guard !ids.isEmpty else { return }
        if nativeSetupBusy {
            Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                self?.restoreNativeAssignments(displays: ids)
            }
            return
        }
        let cleanup = ids.filter { state.nativeCleanupDisplays.contains($0) }
        if !cleanup.isEmpty {
            applySavedNativeAssignments(displays: cleanup, reloadUnchanged: false, clearingUnassigned: true)
            let remaining = ids.filter { !cleanup.contains($0) }
            if !remaining.isEmpty { restoreNativeAssignments(displays: remaining) }
        } else {
            applySavedNativeAssignments(displays: ids, reloadUnchanged: false)
        }
    }
    @MainActor func applySavedNativeAssignments() {
        let connected = connectedIDs
        let targets = targetIDs(mode: resolvedDisplayMode(state.displayMode))
        let displays = state.nativeApplicationDisplays(targeted: targets, connected: connected)
        applySavedNativeAssignments(displays: displays)
    }
    @MainActor private func applySavedNativeAssignments(displays: [String], reloadUnchanged: Bool = true, surface: WallpaperSurface? = nil, clearingUnassigned: Bool = false, playlistMirroring: Bool? = nil) {
        guard !nativeSetupBusy else { return }
        guard !saveBlocked else { error = LibraryError.invalidLibrary.localizedDescription; return }
        if systemPlaybackEnabled {
            guard NativeWallpaper.available else { error = NativeWallpaper.explanation; return }
            guard NativeWallpaper.catalogURL.resolvingSymlinksInPath() == disk.catalog.resolvingSymlinksInPath() else {
                error = "This build uses a different library. Rebuild it with FLUA_CATALOG_PATH set to this library’s catalog.json."
                return
            }
        }
        do { try disk.saveManifest(state) }
        catch { self.error = error.localizedDescription; return }
        nativeSetupBusy = true
        Task { @MainActor in
            defer { nativeSetupBusy = false }
            do { try await publishCurrentCatalog() }
            catch { self.error = error.localizedDescription; return }
            let assignments: [String: NativeWallpaperStore.Assignment]
            do { assignments = try savedNativeAssignments(for: displays, surface: surface) }
            catch { self.error = error.localizedDescription; return }
            guard !assignments.isEmpty || displays.contains(where: { state.nativePlayback[$0] == true }) else {
                error = "Save a wallpaper choice for the targeted displays first."
                return
            }
            // Isolated smoke runs validate real descriptors without touching the system wallpaper store.
            guard systemPlaybackEnabled else {
                automaticPlaylistPlaybackEnabled = true
                offerBatteryPauseTip(after: assignments, surface: surface)
                activity = "Validated saved wallpaper choices. System playback is disabled for verification."
                return
            }
            // Mirrored playlist choices can still have different independent surfaces.
            let mirrored = playlistMirroring.map { $0 && NativeWallpaperStore.canMirror(assignments) }
                ?? (resolvedDisplayMode(state.displayMode) == "mirrored" && Set(displays) == Set(connectedIDs))
            let root = disk.root
            do {
                let snapshot = try NativeWallpaperStore.AssignmentSnapshot(assignments)
                try await Task.detached { try NativeWallpaper.apply(snapshot.assignments(), targeting: displays, mirrored: mirrored, root: root, reloadUnchanged: reloadUnchanged, clearingUnassigned: clearingUnassigned) }.value
                providerExits.removeAll()
                let saved = rememberNativeAssignments(assignments, displays: displays, clearingUnassigned: clearingUnassigned)
                if clearingUnassigned && saved { pendingNativeAssignmentDisplays.subtract(displays) }
                refreshBatteryPower()
                offerBatteryPauseTip(after: assignments, surface: surface)
                activity = assignments.isEmpty
                    ? "Previous system wallpapers restored; no saved native choices remain for the targeted displays."
                    : "Applied saved wallpaper choices to \(assignments.count) display(s). Native playback continues after Flua quits."
            } catch { self.error = error.localizedDescription }
        }
    }
    @MainActor private func publishCurrentCatalog() async throws {
        while true {
            let revision = catalogRevision
            if let catalogError = await disk.publishCatalog(state) { throw catalogError }
            try Task.checkCancellation()
            if revision == catalogRevision { return }
        }
    }
    private func savedNativeAssignments(for displays: [String], surface: WallpaperSurface? = nil) throws -> [String: NativeWallpaperStore.Assignment] {
        let hasSavedChoice = displays.contains { id in
            guard let assignment = state.displays[id] else { return false }
            return assignment.desktop.wallpaperID != nil || assignment.lockScreen?.wallpaperID != nil
        }
        guard hasSavedChoice else { return [:] }
        return try NativeWallpaperStore.assignments(from: state, displays: displays, root: disk.root, provider: NativeWallpaper.identifier, surface: surface)
    }
    private func rememberNativeAssignments(_ assignments: [String: NativeWallpaperStore.Assignment], displays: [String], clearingUnassigned: Bool) -> Bool {
        let previousState = clearingUnassigned ? state : nil
        let previousStoppedDisplays = stoppedNativeDisplays
        if clearingUnassigned { state.nativeCleanupDisplays.subtract(displays) }
        automaticPlaylistPlaybackEnabled = true
        for id in displays {
            let active = assignments[id] != nil
            state.nativePlayback[id] = active
            if active { stoppedNativeDisplays.remove(id) } else { stoppedNativeDisplays.insert(id) }
        }
        guard save() else {
            if let previousState {
                state = previousState
                stoppedNativeDisplays = previousStoppedDisplays
            }
            return false
        }
        return true
    }
    @MainActor func removeNativeProvider() {
        guard systemPlaybackEnabled else { return }
        guard !nativeSetupBusy else { return }
        guard !saveBlocked else { error = LibraryError.invalidLibrary.localizedDescription; return }
        guard NativeWallpaper.catalogURL.resolvingSymlinksInPath() == disk.catalog.resolvingSymlinksInPath() else {
            error = "This build uses a different library. Open the library used to set up native playback."
            return
        }
        nativeSetupBusy = true
        let root = disk.root
        Task {
            defer { nativeSetupBusy = false }
            do {
                try await Task.detached { try NativeWallpaper.remove(root: root) }.value
                nativeRefreshTask?.cancel()
                nativeRefreshTask = nil
                nativeRefreshDebouncing = false
                pendingNativeAssignmentDisplays.removeAll()
                pendingNativeEdits.removeAll()
                state.nativeCleanupDisplays.removeAll()
                for id in state.nativePlayback.keys {
                    state.nativePlayback[id] = false
                    stoppedNativeDisplays.insert(id)
                }
                save()
                activity = "Native provider removed. Previous system wallpapers restored; your library is preserved."
            } catch { self.error = error.localizedDescription }
        }
    }
    @discardableResult func edit(_ value: Wallpaper) -> Bool {
        guard let i = state.wallpapers.firstIndex(where: { $0.id == value.id }) else { return false }
        let previousState = state
        let previousSelection = selection
        let previous = providerCatalog(from: state).items.first { $0.id == value.id }
        var updated = value
        updated.mediaFacts = state.wallpapers[i].mediaFacts
        updated.dateAdded = state.wallpapers[i].dateAdded
        updated.originalCatalogItemID = state.wallpapers[i].originalCatalogItemID
        if updated.sourceAttribution == nil { updated.sourceAttribution = state.wallpapers[i].sourceAttribution }
        if updated.metadata == nil { updated.metadata = state.wallpapers[i].metadata }
        if updated.metadata?.color == nil { updated.metadata?.color = state.wallpapers[i].metadata?.color }
        if updated.metadata?.motion == nil { updated.metadata?.motion = state.wallpapers[i].metadata?.motion }
        state.wallpapers[i] = updated
        error = nil
        guard save() else {
            state = previousState
            selection = previousSelection
            return false
        }
        clearBlockedSelection()
        let current = providerCatalog(from: state).items.first { $0.id == value.id }
        if systemPlaybackEnabled, let previous, let current,
           previous.fit != current.fit || previous.speed != current.speed || previous.dimming != current.dimming ||
           previous.trimStart != current.trimStart || previous.trimEnd != current.trimEnd || previous.still != current.still {
            pendingNativeEdits[value.id] = UUID()
            requestNativeRefresh()
        }
        return true
    }
    private func scheduleNativeAssignmentRefresh(for displays: [String]) {
        guard nativeRoutingAvailable else { return }
        let connected = connectedIDs
        let refreshDisplays = state.nativeAssignmentRefreshDisplays(changed: displays, connected: connected, mirrored: resolvedDisplayMode(state.displayMode) == "mirrored")
        guard !refreshDisplays.isEmpty else { return }
        pendingNativeAssignmentDisplays.formUnion(refreshDisplays)
        requestNativeRefresh()
    }
    private var unfinishedNativeRefresh: String? {
        guard !pendingNativeAssignmentDisplays.isEmpty || !pendingNativeEdits.isEmpty else { return nil }
        let targets = pendingNativeAssignmentDisplays.count
        let edits = pendingNativeEdits.count
        let displayWork = "\(targets) display \(targets == 1 ? "update" : "updates")"
        let editWork = "\(edits) wallpaper \(edits == 1 ? "edit" : "edits")"
        let details = nativeRefreshFailure ?? "An affected display or wallpaper was unavailable."
        return "Your library changes are saved. The wallpaper refresh has \(displayWork) and \(editWork) pending. \(details)"
    }
    @discardableResult @MainActor func finishNativeWork() async -> String? {
        monitoringPlayback = false
        stopWatchingProvider()
        while true {
            while nativeSetupBusy { try? await Task.sleep(for: .milliseconds(10)) }
            if nativeRefreshDebouncing {
                scheduleNativeRefresh(delay: false)
            }
            await nativeRefreshTask?.value
            await finishCatalogWrites()
            if !nativeSetupBusy && nativeRefreshTask == nil { return unfinishedNativeRefresh }
        }
    }
    private func requestNativeRefresh() {
        nativeRefreshPassesRemaining = 3
        if nativeRefreshTask == nil || nativeRefreshDebouncing {
            scheduleNativeRefresh()
        }
    }
    private func scheduleNativeRefresh(delay: Bool = true) {
        nativeRefreshTask?.cancel()
        nativeRefreshDebouncing = delay
        nativeRefreshTask = Task { @MainActor [weak self] in
            if delay {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            }
            guard let self else { return }
            self.nativeRefreshDebouncing = false
            guard self.unfinishedNativeRefresh != nil else { self.nativeRefreshTask = nil; return }
            if self.nativeSetupBusy { self.scheduleNativeRefresh(); return }
            self.nativeSetupBusy = true
            self.nativeRefreshPassesRemaining -= 1
            defer {
                self.nativeSetupBusy = false
                self.nativeRefreshTask = nil
                if let warning = self.unfinishedNativeRefresh {
                    if self.nativeRefreshPassesRemaining > 0 { self.scheduleNativeRefresh() }
                    else { self.error = warning }
                }
            }
            await self.refreshPendingNativeWork()
        }
    }
    private func refreshPendingNativeWork() async {
        nativeRefreshFailure = nil
        guard !saveBlocked, nativeRoutingAvailable else {
            nativeRefreshFailure = "Native wallpaper playback is unavailable."
            return
        }
        do { try await publishCurrentCatalog() }
        catch {
            nativeRefreshFailure = "Could not publish the wallpaper catalog. \(error.localizedDescription)"
            return
        }

        let connected = connectedIDs
        let candidates = connected.filter { pendingNativeAssignmentDisplays.contains($0) }
        let mirroredMode = resolvedDisplayMode(state.displayMode) == "mirrored"
        let displays = state.nativeAssignmentRefreshDisplays(changed: candidates, connected: candidates, mirrored: mirroredMode)
        let groups = mirroredMode ? [displays].filter { !$0.isEmpty } : displays.map { [$0] }
        let edits = pendingNativeEdits
        let items = providerCatalog(from: state).items.filter { edits[$0.id] != nil }
        let root = disk.root

        for group in groups {
            do {
                let activeDisplays = state.nativeRestorationDisplays(connected: group)
                let assignments = try savedNativeAssignments(for: activeDisplays)
                let mirrored = mirroredMode && Set(group) == Set(connected)
                let snapshot = try NativeWallpaperStore.AssignmentSnapshot(assignments)
                try await Task.detached { try NativeWallpaper.apply(snapshot.assignments(), targeting: group, mirrored: mirrored, root: root, clearingUnassigned: true) }.value
                if rememberNativeAssignments(assignments, displays: group, clearingUnassigned: true) {
                    pendingNativeAssignmentDisplays.subtract(group)
                } else if nativeRefreshFailure == nil {
                    nativeRefreshFailure = error ?? "Could not save the updated display assignments."
                }
            } catch {
                if nativeRefreshFailure == nil { nativeRefreshFailure = error.localizedDescription }
            }
        }
        for item in items where pendingNativeEdits[item.id] == edits[item.id] {
            do {
                try await Task.detached { try NativeWallpaper.refresh(item, root: root) }.value
                if pendingNativeEdits[item.id] == edits[item.id] {
                    pendingNativeEdits.removeValue(forKey: item.id)
                }
            } catch {
                if nativeRefreshFailure == nil { nativeRefreshFailure = error.localizedDescription }
            }
        }
    }
    func favorite(_ w: Wallpaper) { var value = w; value.favorite.toggle(); edit(value) }
    func createPlaylist(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let p = Playlist(name: trimmed)
        guard commitStateMutation({ $0.playlists.append(p) }) else { return }
        section = "playlist:" + p.id
    }
    func updatePlaylist(_ id: String, interval: Double? = nil, shuffle: Bool? = nil) {
        guard let i = state.playlists.firstIndex(where: { $0.id == id }) else { return }
        commitStateMutation { state in
            if let interval { state.playlists[i].interval = interval }
            if let shuffle { state.playlists[i].shuffle = shuffle }
        }
    }
    func duplicatePlaylist(_ id: String) {
        guard let source = state.playlist(id) else { return }
        let copy = Playlist(name: source.name + " Copy", items: source.items,
                            interval: source.interval, shuffle: source.shuffle)
        guard commitStateMutation({ $0.playlists.append(copy) }) else { return }
        section = "playlist:" + copy.id
    }
    func toggleInPlaylist(_ wallpaper: String, _ playlist: String) {
        guard let i = state.playlists.firstIndex(where: { $0.id == playlist }) else { return }
        commitStateMutation { state in
            if state.playlists[i].items.contains(wallpaper) { state.playlists[i].items.removeAll { $0 == wallpaper } }
            else { state.playlists[i].items.append(wallpaper) }
        }
    }
    func moveInPlaylist(_ wallpaper: String, playlist: String, delta: Int) {
        guard let p = state.playlists.firstIndex(where: { $0.id == playlist }), let index = state.playlists[p].items.firstIndex(of: wallpaper) else { return }
        let destination = index + delta
        guard state.playlists[p].items.indices.contains(destination) else { return }
        commitStateMutation { $0.playlists[p].items.swapAt(index, destination) }
    }
    func deletePlaylist(_ id: String) {
        guard commitStateMutation({ $0.removePlaylist(id) }) else { return }
        section = "all"
    }
    func remove(_ w: Wallpaper) {
        _ = removeWallpapers([w.id])
    }
    private func removeWallpapers(_ ids: [String]) -> Bool {
        guard !nativeSetupBusy else { error = "Wait for the wallpaper operation to finish before removing wallpapers."; return false }
        guard !ids.isEmpty else { return true }
        let previousAssignments = state.displays
        var changed: [String] = []
        guard commitStateMutation({ state in
            for id in ids { state.remove(id) }
            let displayIDs = Set(previousAssignments.keys).union(state.displays.keys)
            changed = state.nativeAssignmentChanges(from: previousAssignments, displays: Array(displayIDs))
            state.nativeCleanupDisplays.formUnion(changed.filter { state.nativePlayback[$0] == true })
        }) else { return false }
        scheduleNativeAssignmentRefresh(for: changed)
        // Retain the imported file so accidental removal never destroys the user's media.
        for id in ids {
            pendingNativeEdits.removeValue(forKey: id)
            thumbnails.removeValue(forKey: id)
            disk.thumbnails.removeValue(forKey: id)
        }
        selection = state.wallpapers.first(where: { !state.isBlocked($0) })?.id
        return true
    }
    private weak var activeOpenPanel: NSOpenPanel?

    func chooseMedia(playlistID: String? = nil) {
        guard !isQuitting else { return }
        if let existing = activeOpenPanel, existing.isVisible {
            existing.orderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        activeOpenPanel = panel
        panel.allowedContentTypes = [.movie, .image, .json, .folder, .zip] + (UTType(filenameExtension: "bdpkg").map { [$0] } ?? [])
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.title = "Import"
        panel.prompt = "Import"
        panel.message = """
            Choose images such as JPEG, PNG, or HEIC, or videos such as MP4 or MOV.
            For wallpaper packages, choose a .flua folder, ZIP archive, or JSON manifest.
            Flua keeps the originals.
            """
        panel.begin { [weak self] response in
            if self?.activeOpenPanel === panel { self?.activeOpenPanel = nil }
            if response == .OK { self?.importMedia(panel.urls, playlistID: playlistID) }
        }
    }
    @MainActor func importDroppedFiles(_ providers: [NSItemProvider]) async {
        var urls: [URL] = []
        for provider in providers {
            guard !isQuitting else { return }
            let url: URL? = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
            }
            if let url { urls.append(url) }
        }
        if !urls.isEmpty { importMedia(urls) }
    }
    @discardableResult
    func startMediaTransfer(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isQuitting else { return nil }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.mediaTransferTasks.removeValue(forKey: id) }
            await operation()
        }
        mediaTransferTasks[id] = task
        return task
    }

    func beginMediaShutdown() {
        isQuitting = true
        activeOpenPanel?.cancel(nil)
        for task in mediaTransferTasks.values { task.cancel() }
    }

    func finishMediaTransfers() async {
        for task in mediaTransferTasks.values { await task.value }
    }

    private func removeUncommittedCopies(_ files: [URL]) {
        let referencedFiles = Set(state.wallpapers.compactMap(\.file))
        for file in files where !referencedFiles.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func hasCatalogDownload(_ itemID: String) -> Bool {
        state.wallpapers.contains { wallpaper in
            guard wallpaper.originalCatalogItemID == itemID, let file = disk.url(for: wallpaper) else { return false }
            return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    @discardableResult
    func importMedia(_ urls: [URL], playlistID: String? = nil,
                     catalogDownload: WallpaperSourceAttribution? = nil, titleOverride: String? = nil,
                     completion: (([String], String?) -> Void)? = nil) -> Task<Void, Never>? {
        guard !isQuitting else { completion?([], "Flua is quitting."); return nil }
        guard !saveBlocked else { error = LibraryError.invalidLibrary.localizedDescription; completion?([], error); return nil }
        let originalCatalogItemID = catalogDownload?.catalogItemID
        if let originalCatalogItemID, hasCatalogDownload(originalCatalogItemID) {
            completion?([], "This wallpaper is already in your library.")
            return nil
        }
        let taskID = UUID()
        let task = startMediaTransfer { [weak self] in
            guard let self else { return }
            var failures: [String] = []
            var addedIDs: [String] = []
            var newIDs = Set<String>()
            var pendingWallpapers: [Wallpaper] = []
            var pendingRepairs: [String: Wallpaper] = [:]
            var createdFiles: [URL] = []
            var reservedCatalogIDs = Set<String>()
            defer {
                for id in reservedCatalogIDs { self.pendingCatalogImports.remove(id) }
            }
            for url in urls {
                guard !Task.isCancelled else { break }
                var stagedFile: URL?
                do {
                    let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    let isPackage = isDirectory || ["zip", "json", "bdpkg"].contains(url.pathExtension.lowercased())
                    guard !isPackage || catalogDownload == nil else { throw LibraryError.unreadableMedia(url.lastPathComponent) }
                    let package: ScenePackageContents?
                    if isPackage {
                        package = try await Task.detached(priority: .userInitiated) { try ScenePackage.inspect(url) }.value
                    } else { package = nil }
                    defer { package?.cleanup() }
                    guard !Task.isCancelled else { break }
                    let attribution = catalogDownload ?? package?.sourceAttribution
                    if let originalCatalogItemID {
                        guard self.pendingCatalogImports.insert(originalCatalogItemID).inserted else {
                            failures.append("\(url.lastPathComponent): This wallpaper is already being added.")
                            continue
                        }
                        reservedCatalogIDs.insert(originalCatalogItemID)
                    }
                    let mediaURL = package?.assetURL ?? url.resolvingSymlinksInPath()
                    guard (try? mediaURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                        throw LibraryError.unreadableMedia(url.lastPathComponent)
                    }
                    let type = UTType(filenameExtension: mediaURL.pathExtension)
                    let kind: String
                    if type?.conforms(to: .image) == true {
                        // Match the native wallpaper renderer rather than AppKit's broader image support.
                        guard CIImage(contentsOf: mediaURL, options: [.applyOrientationProperty: true]) != nil else {
                            throw LibraryError.unreadableMedia(url.lastPathComponent)
                        }
                        kind = "image"
                    } else {
                        let asset = AVURLAsset(url: mediaURL, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
                        let tracks = try await asset.loadTracks(withMediaType: .video)
                        guard !tracks.isEmpty else { throw LibraryError.unreadableMedia(url.lastPathComponent) }
                        for track in tracks where !(try await track.load(.isSelfContained)) {
                            throw LibraryError.unreadableMedia(url.lastPathComponent)
                        }
                        kind = "video"
                    }
                    guard !Task.isCancelled else { break }
                    if let originalCatalogItemID, self.hasCatalogDownload(originalCatalogItemID) {
                        failures.append("\(url.lastPathComponent): This wallpaper is already in your library.")
                        continue
                    }
                    let existingWallpaper = originalCatalogItemID.flatMap { itemID in
                        self.state.wallpapers.first { $0.originalCatalogItemID == itemID }
                    }
                    let id = existingWallpaper?.id ?? UUID().uuidString
                    let file = (existingWallpaper == nil ? id : UUID().uuidString)
                        + "." + mediaURL.pathExtension.lowercased()
                    let dest = self.disk.assets.appendingPathComponent(file)
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: mediaURL, to: dest) }.value
                    stagedFile = dest
                    guard !Task.isCancelled else { try? FileManager.default.removeItem(at: dest); stagedFile = nil; break }
                    let existingVideoEdit = existingWallpaper.flatMap { original in
                        self.state.item(original.id)?.videoEdit ?? original.videoEdit
                    }
                    let packageThumbnail = (package?.manifest["thumbnailTimestamp"] as? Double).flatMap {
                        $0.isFinite && $0 >= 0 ? $0 : nil
                    }
                    let thumbnail = packageThumbnail ?? existingVideoEdit?.thumbnail ?? 0
                    let inspectMedia = self.mediaInspectionLoader
                    let inspection = await Task.detached(priority: .utility) {
                        await inspectMedia(dest, kind, thumbnail)
                    }.value
                    guard !Task.isCancelled else { try? FileManager.default.removeItem(at: dest); stagedFile = nil; break }
                    let currentIndex: Int?
                    if let existingWallpaper {
                        currentIndex = self.state.wallpapers.firstIndex(where: { $0.id == existingWallpaper.id })
                        guard currentIndex != nil else {
                            try? FileManager.default.removeItem(at: dest)
                            stagedFile = nil
                            failures.append("\(url.lastPathComponent): The wallpaper was removed before its repair completed.")
                            continue
                        }
                    } else {
                        currentIndex = nil
                    }
                    var w = currentIndex.map { self.state.wallpapers[$0] } ?? Wallpaper(id: id,
                        title: titleOverride ?? package?.title ?? url.deletingPathExtension().lastPathComponent,
                        kind: kind, file: file, sourceAttribution: attribution)
                    if let package {
                        w.tags = package.tags
                        let manifest = package.manifest
                        w.metadata = SceneMetadata(details: manifest["details"] as? String ?? "",
                                                   category: manifest["categoryIdentifier"] as? String ?? "",
                                                   creditTitle: manifest["linkTitle"] as? String ?? "",
                                                   creditURL: manifest["linkURL"] as? String ?? "",
                                                   color: manifest["color"] as? String,
                                                   motion: manifest["motionIntensity"] as? String)
                        if let packageThumbnail { w.videoEdit = VideoEdit(thumbnail: packageThumbnail) }
                    }
                    w.mediaFacts = inspection.facts
                    if currentIndex == nil { w.dateAdded = Date() }
                    if w.metadata == nil { w.metadata = SceneMetadata() }
                    if w.metadata?.color == nil { w.metadata?.color = inspection.color }
                    guard !Task.isCancelled else { try? FileManager.default.removeItem(at: dest); stagedFile = nil; break }
                    createdFiles.append(dest)
                    w.kind = kind
                    w.file = file
                    w.sourceAttribution = attribution
                    w.originalCatalogItemID = originalCatalogItemID
                    if currentIndex != nil {
                        pendingRepairs[id] = w
                    } else {
                        pendingWallpapers.append(w)
                        newIDs.insert(id)
                    }
                    addedIDs.append(id)
                    stagedFile = nil
                } catch {
                    if let stagedFile { try? FileManager.default.removeItem(at: stagedFile) }
                    if !Task.isCancelled { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                }
            }
            self.importTasks.remove(taskID)
            self.importing = !self.importTasks.isEmpty
            if Task.isCancelled {
                self.removeUncommittedCopies(createdFiles)
                completion?([], nil)
                return
            }
            let previousState = self.state
            for (id, staged) in Array(pendingRepairs) {
                guard let index = self.state.wallpapers.firstIndex(where: { $0.id == id }) else {
                    failures.append("\(staged.title): The wallpaper was removed before its repair could be saved.")
                    pendingRepairs.removeValue(forKey: id)
                    addedIDs.removeAll { $0 == id }
                    let referencedFiles = Set(self.state.wallpapers.compactMap(\.file))
                    if let file = self.disk.url(for: staged) {
                        if !referencedFiles.contains(file.lastPathComponent) {
                            try? FileManager.default.removeItem(at: file)
                            createdFiles.removeAll { $0 == file }
                        }
                    }
                    continue
                }
                var merged = self.state.wallpapers[index]
                merged.kind = staged.kind
                merged.file = staged.file
                merged.sourceAttribution = staged.sourceAttribution
                merged.mediaFacts = staged.mediaFacts
                if merged.metadata == nil { merged.metadata = SceneMetadata() }
                if merged.metadata?.color == nil { merged.metadata?.color = staged.metadata?.color }
                self.state.wallpapers[index] = merged
            }
            self.state.wallpapers.append(contentsOf: pendingWallpapers)
            if let playlistID, let index = self.state.playlists.firstIndex(where: { $0.id == playlistID }) {
                self.state.playlists[index].items.append(contentsOf: pendingWallpapers.map(\.id))
            }
            let persisted = self.save()
            if persisted {
                if !addedIDs.isEmpty {
                    self.lastImportIDs = addedIDs.filter { newIDs.contains($0) }
                    self.clearFilters()
                    self.section = "all"
                    self.browseSort = "recent"
                    self.selection = addedIDs.last
                    self.importNotice = self.lastImportIDs.isEmpty ? nil : "Added \(self.lastImportIDs.count) wallpaper(s)."
                }
                self.activity = pendingRepairs.isEmpty
                    ? "Added \(self.lastImportIDs.count) wallpaper(s)."
                    : (self.lastImportIDs.isEmpty ? "Updated \(pendingRepairs.count) wallpaper(s)."
                                                  : "Added \(self.lastImportIDs.count) and updated \(pendingRepairs.count) wallpaper(s).")
                for id in addedIDs {
                    if let wallpaper = self.state.item(id) { self.generateThumbnail(wallpaper) }
                }
            } else {
                self.state = previousState
                self.removeUncommittedCopies(createdFiles)
                self.lastImportIDs = []
                self.importNotice = nil
                self.onChange?()
                addedIDs.removeAll()
            }
            if !failures.isEmpty { self.error = failures.joined(separator: "\n") }
            for id in reservedCatalogIDs { self.pendingCatalogImports.remove(id) }
            reservedCatalogIDs.removeAll()
            completion?(addedIDs, persisted ? failures.first : (self.error ?? "The wallpaper could not be saved to the library."))
        }
        if task != nil {
            importTasks.insert(taskID)
            importing = true
        }
        return task
    }
    func undoImport() {
        guard removeWallpapers(lastImportIDs.filter({ state.item($0) != nil })) else { return }
        lastImportIDs = []
        importNotice = nil
    }
    func addToPlaylist(_ ids: Set<String>, playlistID: String) {
        guard let index = state.playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        commitStateMutation { state in
            for wallpaper in state.wallpapers where ids.contains(wallpaper.id) && !state.playlists[index].items.contains(wallpaper.id) {
                state.playlists[index].items.append(wallpaper.id)
            }
        }
    }
    func backfillMetadata() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for wallpaper in self.state.wallpapers {
                if wallpaper.file == nil {
                    if let curated = LibraryState.initial.item(wallpaper.id), curated.kind == wallpaper.kind,
                       let i = self.state.wallpapers.firstIndex(where: { $0.id == wallpaper.id }) {
                        var metadata = self.state.wallpapers[i].metadata ?? SceneMetadata()
                        if metadata.category.isEmpty { metadata.category = curated.category }
                        if metadata.color == nil { metadata.color = curated.color }
                        if metadata.motion == nil { metadata.motion = curated.motion }
                        if self.state.wallpapers[i].metadata != metadata { self.state.wallpapers[i].metadata = metadata; self.save() }
                    }
                    continue
                }
                let facts = wallpaper.mediaFacts
                guard facts?.bytes == nil || facts?.hasDimensions != true || (wallpaper.kind == "video" && facts?.sourceDuration == nil) else { continue }
                guard let url = self.disk.url(for: wallpaper) else { continue }
                let inspection = await Task.detached(priority: .utility) {
                    await MediaInspection.load(url: url, kind: wallpaper.kind, thumbnail: wallpaper.videoEdit?.thumbnail ?? 0)
                }.value
                guard let i = self.state.wallpapers.firstIndex(where: { $0.id == wallpaper.id }) else { continue }
                var measured = inspection.facts
                let previous = self.state.wallpapers[i].mediaFacts
                measured.width = measured.width ?? previous?.width
                measured.height = measured.height ?? previous?.height
                measured.bytes = measured.bytes ?? previous?.bytes
                measured.sourceDuration = measured.sourceDuration ?? previous?.sourceDuration
                guard measured != MediaFacts() else { continue }
                self.state.wallpapers[i].mediaFacts = measured
                if self.state.wallpapers[i].metadata == nil { self.state.wallpapers[i].metadata = SceneMetadata() }
                if self.state.wallpapers[i].metadata?.color == nil { self.state.wallpapers[i].metadata?.color = inspection.color }
                self.save()
            }
        }
    }
    func makeThumbnails() { for w in state.wallpapers { generateThumbnail(w) } }
    private func publishThumbnail(_ image: NSImage, for wallpaper: Wallpaper) {
        guard let current = state.item(wallpaper.id), current.file == wallpaper.file,
              current.kind == wallpaper.kind, current.videoEdit == wallpaper.videoEdit else { return }
        thumbnails[wallpaper.id] = image
        guard !saveBlocked, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        disk.thumbnails[wallpaper.id] = "data:image/jpeg;base64," + data.base64EncodedString()
        thumbnailPublicationTask?.cancel()
        thumbnailPublicationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.publishCatalog()
            self.thumbnailPublicationTask = nil
        }
    }
    func generateThumbnail(_ w: Wallpaper) {
        if w.file == nil { publishThumbnail(AmbientSceneView.thumbnail(scene: w.kind, size: NSSize(width: 480, height: 270)), for: w); return }
        guard let url = disk.url(for: w) else { return }
        Task { @MainActor [weak self] in
            if w.kind == "image" {
                guard let queue = self?.imageThumbnailQueue else { return }
                let image = await withCheckedContinuation { continuation in
                    queue.async { continuation.resume(returning: ImageThumbnail.create(url: url)) }
                }
                if let image { self?.publishThumbnail(NSImage(cgImage: image, size: .zero), for: w) }
            } else {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 480, height: 270)
                let timestamp = CMTime(seconds: w.videoEdit?.thumbnail ?? 0, preferredTimescale: 600)
                if let result = try? await generator.image(at: timestamp) { self?.publishThumbnail(NSImage(cgImage: result.image, size: .zero), for: w) }
            }
        }
    }
    func setShowsMenuBar(_ shown: Bool) {
        guard shown != state.showsMenuBar,
              commitStateMutation({ $0.setShowsMenuBar(shown) }) else { return }
        applyPresence()
    }
    func setHidesDockIcon(_ hidden: Bool) {
        guard state.showsMenuBar, hidden != state.hidesDockIcon,
              commitStateMutation({ $0.setHidesDockIcon(hidden) }) else { return }
        applyPresence()
    }
    func applyPresence() {
        let policy: NSApplication.ActivationPolicy = state.hidesDockIcon ? .accessory : .regular
        guard NSApp.activationPolicy() != policy else { return }
        // Accessory removes the Dock icon; the menu bar icon is what keeps Flua reachable.
        let wasActive = NSRunningApplication.current.isActive
        let keyWindow = NSApp.keyWindow
        let mainWindow = NSApp.mainWindow
        let windows = NSApp.windows.filter { $0.isVisible && $0.level == .normal && !$0.ignoresMouseEvents }
        presenceRevision += 1
        let revision = presenceRevision
        clearPresenceObserver()
        if wasActive {
            // Changing activation policy causes macOS to asynchronously deactivate the application.
            // Reactivate on didResignActive so the active window remains in front.
            presenceObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.presenceRevision == revision else { return }
                    self.clearPresenceObserver()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.presenceRevision == revision else { return }
                        NSApp.activate(ignoringOtherApps: true)
                        for window in windows { window.orderFrontRegardless() }
                        (keyWindow ?? mainWindow)?.makeKeyAndOrderFront(nil)
                    }
                }
            }
        }
        NSApp.setActivationPolicy(policy)
        if wasActive {
            NSApp.activate(ignoringOtherApps: true)
            for window in windows { window.orderFrontRegardless() }
            (keyWindow ?? mainWindow)?.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.presenceRevision == revision else { return }
                self.clearPresenceObserver()
            }
        }
    }
    private func clearPresenceObserver() {
        if let presenceObserver { NotificationCenter.default.removeObserver(presenceObserver) }
        presenceObserver = nil
    }
    func loginEnabled() -> Bool { SMAppService.mainApp.status == .enabled }
    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            objectWillChange.send()
        } catch { self.error = "Login item: \(error.localizedDescription)" }
    }
    isolated deinit { stopWatchingProvider(); clearPresenceObserver(); tick?.invalidate(); if let o = screenObserver { NotificationCenter.default.removeObserver(o) } }
}
