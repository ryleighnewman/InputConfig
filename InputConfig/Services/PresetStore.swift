import Foundation
import Combine
import SwiftUI
import AppKit

/// What the Previous versions list needs from a kept version: that it is
/// a preset file (an id and a name, the two fields a preset must have)
/// and how many rows its groups hold. The rows are counted, not read: a
/// row from a newer version, which a full read keeps aside, counts too.
private struct VersionRows: Decodable {
    var count = 0

    private enum Keys: String, CodingKey { case id, name, joysticks }

    private struct Group: Decodable {
        var rows = 0
        private enum Keys: String, CodingKey { case bindings }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            if let list = try? c.nestedUnkeyedContainer(forKey: .bindings) { rows = list.count ?? 0 }
        }
    }

    /// Reads past a group that is not an object, as the full read does.
    private struct Skipped: Decodable {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        _ = try c.decode(UUID.self, forKey: .id)
        _ = try c.decode(String.self, forKey: .name)
        guard var list = try? c.nestedUnkeyedContainer(forKey: .joysticks) else { return }
        while !list.isAtEnd {
            if let group = try? list.decode(Group.self) {
                count += group.rows
            } else if (try? list.decode(Skipped.self)) == nil {
                break
            }
        }
    }
}

/// Manages loading, saving, and organizing presets
@MainActor
class PresetStore: ObservableObject {
    @Published var presets: [Preset] = [] {
        // Siri's "Start <preset> in InputConfig" knows the names only once
        // told; every save, rename, delete and put back lands here.
        didSet {
            // The values shown are dropped on every set; the order behind
            // them only when something it is sorted or filtered by changed.
            // A save, a start or a stop wrote one element and refiltered and
            // resorted every folder on the next render.
            presetsInValues.removeAll(keepingCapacity: true)
            favoriteValues = nil
            let keys = Self.sidebarKeys(presets, sort: sidebarSort)
            if keys != sidebarKeys {
                // Only what Siri shows: a start or stop changes no name, and
                // re-donating every preset a second later on each app switch
                // was wasted work. The shown name is the name's translation,
                // so the names stand in for it.
                if !sidebarKeys.elementsEqual(keys, by: { $0.id == $1.id && $0.name == $1.name && $0.groupID == $1.groupID }) {
                    AppShortcutsRefresh.schedule()
                }
                sidebarKeys = keys
                presetsInOrder.removeAll(keepingCapacity: true)
                favoriteOrder = nil
            }
        }
    }

    // MARK: - Sidebar caches

    /// `presets(in:)` and `subgroups(of:)` (nil: the top level) are asked
    /// once per folder per sidebar render, each filtering and sorting the
    /// whole list; the answers are kept until anything they read changes.
    /// A folder's order is kept as indices into `presets`, valid while
    /// `sidebarKeys` (every preset's id, folder, place, name and the date
    /// the sort reads, in array order) stays the same; the values are
    /// taken from `presets` again after every set. Folders depend on
    /// `groups` and `sidebarSort` only. All of it is dropped whenever
    /// `groups` or `sidebarSort` is set; the keys follow `presets` and
    /// `sidebarSort`.
    private var presetsInOrder: [UUID?: [Int]] = [:]
    private var presetsInValues: [UUID?: [Preset]] = [:]
    private var subgroupsCache: [UUID?: [PresetGroup]] = [:]
    /// The starred presets by name, as indices into `presets`, and their values.
    private var favoriteOrder: [Int]?
    private var favoriteValues: [Preset]?
    private var sidebarKeys: [SidebarKey] = []

    /// What a preset's place in the sidebar depends on.
    struct SidebarKey: Equatable {
        let id: UUID
        let groupID: UUID?
        let sortOrder: Int?
        let name: String
        /// The date the sort reads: modified when sorted by it or not yet
        /// placed by hand, created when sorted by it, else none.
        let date: Date?
    }

    static func sidebarKeys(_ list: [Preset], sort: SidebarSort) -> [SidebarKey] {
        list.map { p in
            let date: Date?
            switch sort {
            case .recentlyEdited: date = p.modifiedAt
            case .recentlyCreated: date = p.createdAt
            case .manual: date = p.sortOrder == nil ? p.modifiedAt : nil
            case .nameAscending, .nameDescending: date = nil
            }
            return SidebarKey(id: p.id, groupID: p.groupID, sortOrder: p.sortOrder, name: p.name, date: date)
        }
    }

    private func invalidateSidebarCaches() {
        presetsInOrder.removeAll(keepingCapacity: true)
        presetsInValues.removeAll(keepingCapacity: true)
        subgroupsCache.removeAll(keepingCapacity: true)
        favoriteOrder = nil
        favoriteValues = nil
    }
    @Published var activePresetId: UUID?

    /// The most recently activated preset, persisted across launches so the
    /// global hotkey can re-activate "the last preset" even after a relaunch.
    /// Updated by `activatePreset`.
    var lastActivatedPresetId: UUID? {
        get {
            guard let s = UserDefaults.standard.string(forKey: "InputConfig.lastActivatedPresetId")
            else { return nil }
            return UUID(uuidString: s)
        }
        set {
            UserDefaults.standard.set(newValue?.uuidString,
                                      forKey: "InputConfig.lastActivatedPresetId")
        }
    }

    /// The presets started most recently, newest first, for the menu bar.
    static let recentKey = "InputConfig.recentPresetIDs"
    @Published private(set) var recentPresetIDs: [UUID] = {
        let saved = (UserDefaults.standard.stringArray(forKey: PresetStore.recentKey) ?? []).compactMap(UUID.init)
        // Before the list existed, the last preset started is the one entry.
        if saved.isEmpty, let last = UserDefaults.standard.string(forKey: "InputConfig.lastActivatedPresetId").flatMap(UUID.init) {
            return [last]
        }
        return saved
    }()

    private func noteRecent(_ id: UUID) {
        recentPresetIDs.removeAll { $0 == id }
        recentPresetIDs.insert(id, at: 0)
        if recentPresetIDs.count > 12 { recentPresetIDs.removeLast(recentPresetIDs.count - 12) }
        UserDefaults.standard.set(recentPresetIDs.map(\.uuidString), forKey: Self.recentKey)
    }

    /// Recently started presets that still exist and are not hidden.
    var recentPresets: [Preset] {
        recentPresetIDs.compactMap { id in presets.first { $0.id == id } }.filter { !isHiddenBuiltIn($0) }
    }

    /// Every preset whose name, tag or folder holds each typed word, in the
    /// sidebar's order; hidden built-ins are left out.
    func search(_ query: String) -> [Preset] {
        func fold(_ t: String) -> String { t.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let folderNames = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, ShippedText.t($0.name)) })
        let hits = presets.filter { p in
            if isHiddenBuiltIn(p) { return false }
            let text = fold([p.shownName, ShippedText.t(p.tag), p.groupID.flatMap { folderNames[$0] } ?? ""]
                .joined(separator: " "))
            return words.allSatisfy { text.contains($0) }
        }
        return inSidebarOrder(hits)
    }

    /// User-defined groups for organizing the sidebar. Stored in a single
    /// `groups.json` file next to the presets. Presets reference a group
    /// by `groupID`; a preset whose `groupID` is nil or unknown shows in
    /// the default "Ungrouped" section.
    @Published var groups: [PresetGroup] = [] {
        didSet { invalidateSidebarCaches() }
    }

    // MARK: - Favorites

    static let favoritesKey = "InputConfig.favoritePresets"
    static let favoritesOnlyKey = "InputConfig.favoritesOnly"
    static let hideBuiltInKey = "InputConfig.hideBuiltInPresets"

    /// Starred presets, by id. Kept in the app's preferences rather than in
    /// the preset files, so exporting or sharing a preset never carries
    /// someone's favorites into another library.
    @Published private(set) var favoriteIDs: Set<UUID> = Set(
        (UserDefaults.standard.stringArray(forKey: PresetStore.favoritesKey) ?? []).compactMap(UUID.init)
    ) {
        didSet { favoriteOrder = nil; favoriteValues = nil }
    }

    /// Show only the starred presets, in the sidebar and the menu bar list.
    @Published var showFavoritesOnly: Bool = UserDefaults.standard.bool(forKey: PresetStore.favoritesOnlyKey) {
        didSet { UserDefaults.standard.set(showFavoritesOnly, forKey: Self.favoritesOnlyKey) }
    }

    func isFavorite(_ preset: Preset) -> Bool { favoriteIDs.contains(preset.id) }

    /// Leave the Built-in Presets folders out of the sidebar, its search,
    /// the menu bar list and preset cycling. Nothing is deleted: turning it
    /// off shows them again, and a starred one stays under Favorites.
    @Published var hideBuiltInPresets: Bool = UserDefaults.standard.bool(forKey: PresetStore.hideBuiltInKey) {
        didSet {
            UserDefaults.standard.set(hideBuiltInPresets, forKey: Self.hideBuiltInKey)
            // Siri's preset names leave them out while they are hidden.
            AppShortcutsRefresh.schedule()
        }
    }

    /// Every folder as its path ("Games / Favorites"), sorted, leaving out
    /// built-in folders while they are hidden.
    func folderPathChoices() -> [(id: UUID, path: String)] {
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        func path(_ g: PresetGroup) -> String {
            var parts = [ShippedText.t(g.name)]
            var cursor = g.parentID
            var hops = 0
            while let pid = cursor, let parent = byID[pid], hops < 8 {
                parts.insert(ShippedText.t(parent.name), at: 0)
                cursor = parent.parentID
                hops += 1
            }
            return parts.joined(separator: " / ")
        }
        return groups
            .filter { !(hideBuiltInPresets && isInBuiltInFolder($0.id)) }
            .map { ($0.id, path($0)) }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    /// Whether a folder is one of the shipped ones or inside one.
    func isInBuiltInFolder(_ groupID: UUID?) -> Bool {
        // The root of the chain decides, as the sidebar shows it: a built-in
        // folder moved into a user folder is the user's, and stayed in the
        // sidebar while search, Siri and the menu bar dropped it.
        var id = groupID
        var seen: Set<UUID> = []
        var root: PresetGroup?
        while let current = id, seen.insert(current).inserted,
              let group = groups.first(where: { $0.id == current }) {
            root = group
            id = group.parentID
        }
        return root?.isBuiltIn ?? false
    }

    /// A built-in preset the user has chosen not to see.
    func isHiddenBuiltIn(_ preset: Preset) -> Bool {
        hideBuiltInPresets && isInBuiltInFolder(preset.groupID)
    }

    /// How the sidebar lists presets, and folders: by name (the default),
    /// by when they were last edited or made, or in the order dragged.
    enum SidebarSort: String, CaseIterable, Identifiable {
        case nameAscending, nameDescending, recentlyEdited, recentlyCreated, manual
        var id: String { rawValue }
        var title: String {
            switch self {
            case .nameAscending: return String(localized: "Name, A to Z")
            case .nameDescending: return String(localized: "Name, Z to A")
            case .recentlyEdited: return String(localized: "Recently Edited")
            case .recentlyCreated: return String(localized: "Recently Created")
            case .manual: return String(localized: "Manual")
            }
        }
    }
    static let sidebarSortKey = "InputConfig.sidebarSort.v1"

    /// A to Z for a new library. A library from before the sort existed
    /// keeps the order its owner arranged by hand: the built-in presets were
    /// already seeded here, which only an earlier launch does.
    static var defaultSidebarSort: SidebarSort {
        let d = UserDefaults.standard
        let existing = d.string(forKey: "InputConfig.lastExampleSeedBuild") != nil
            || d.bool(forKey: "InputConfig.seededExamples.v1")
            || d.stringArray(forKey: "InputConfig.seededExampleNames.v1") != nil
        return existing ? .manual : .nameAscending
    }
    @Published var sidebarSort: SidebarSort =
        SidebarSort(rawValue: UserDefaults.standard.string(forKey: PresetStore.sidebarSortKey) ?? "") ?? PresetStore.defaultSidebarSort {
        didSet {
            invalidateSidebarCaches()
            // The dates in the keys are the ones the new sort reads.
            sidebarKeys = Self.sidebarKeys(presets, sort: sidebarSort)
            UserDefaults.standard.set(sidebarSort.rawValue, forKey: Self.sidebarSortKey)
        }
    }

    /// Presets in the sidebar's order.
    func inSidebarOrder(_ list: [Preset]) -> [Preset] {
        list.sorted(by: sidebarPrecedes)
    }

    /// Whether `a` comes before `b` in the sidebar's order. One comparison
    /// for every sort, so a list of presets and a list of their indices
    /// sort the same way.
    private func sidebarPrecedes(_ a: Preset, _ b: Preset) -> Bool {
        func byName(_ a: Preset, _ b: Preset) -> Bool { a.shownName.localizedStandardCompare(b.shownName) == .orderedAscending }
        switch sidebarSort {
        case .manual: return Self.displayPrecedes(a, b)
        case .nameAscending: return byName(a, b)
        case .nameDescending: return byName(b, a)
        case .recentlyEdited: return a.modifiedAt != b.modifiedAt ? a.modifiedAt > b.modifiedAt : byName(a, b)
        case .recentlyCreated: return a.createdAt != b.createdAt ? a.createdAt > b.createdAt : byName(a, b)
        }
    }

    /// Folders in the sidebar's order: by name when presets are, else as
    /// they were placed (folders keep no dates).
    func inSidebarOrder(_ list: [PresetGroup]) -> [PresetGroup] {
        let placed = list.sorted { $0.sortOrder < $1.sortOrder }
        func byName(_ a: PresetGroup, _ b: PresetGroup) -> Bool {
            ShippedText.t(a.name).localizedStandardCompare(ShippedText.t(b.name)) == .orderedAscending
        }
        switch sidebarSort {
        case .nameAscending: return placed.sorted(by: byName)
        case .nameDescending: return placed.sorted { byName($1, $0) }
        default: return placed
        }
    }

    /// The list a preset is shown in: its folder, or nil (the folderless
    /// list) when it has none or its folder no longer exists, as
    /// `presets(in:)` lists it.
    func container(of groupID: UUID?) -> UUID? {
        guard let groupID, groups.contains(where: { $0.id == groupID }) else { return nil }
        return groupID
    }

    /// Presets by the list each is shown in (see `container(of:)`).
    nonisolated static func shownContainers(_ presets: [Preset], folders: Set<UUID>) -> [UUID?: [Preset]] {
        Dictionary(grouping: presets, by: { p -> UUID? in p.groupID.flatMap { folders.contains($0) ? $0 : nil } })
    }

    /// A drag or a Move Up in a sorted list: what is on screen becomes the
    /// manual order, then the move is made in it, so nothing jumps.
    private func switchToManualKeepingOrder() {
        guard sidebarSort != .manual else { return }
        // By the list each preset is shown in: one whose folder is gone is
        // listed with the folderless ones, and was numbered apart from them.
        let shownPresets: [UUID?: [Preset]] = Self.shownContainers(presets, folders: Set(groups.map(\.id)))
            .mapValues { inSidebarOrder($0) }
        let shownTop = inSidebarOrder(groups.filter { $0.parentID == nil })
        let shownSubs = Dictionary(grouping: groups.filter { $0.parentID != nil }, by: { $0.parentID! })
            .mapValues { inSidebarOrder($0) }
        sidebarSort = .manual
        // Changed as a local copy and published once below: each element
        // write published the whole list.
        var reordered = presets
        for list in shownPresets.values {
            for (i, p) in list.enumerated() {
                guard let idx = reordered.firstIndex(where: { $0.id == p.id }), reordered[idx].sortOrder != i else { continue }
                reordered[idx].sortOrder = i
                savePresetToDisk(reordered[idx])
            }
        }
        for list in [shownTop] + Array(shownSubs.values) {
            for (i, g) in list.enumerated() {
                if let idx = groups.firstIndex(where: { $0.id == g.id }) { groups[idx].sortOrder = i }
            }
        }
        presets = Self.inDisplayOrder(reordered)
        saveGroups()
    }

    /// Re-read the stars and the favorites filter from preferences, after a
    /// restore wrote them there; otherwise the next star click would write
    /// the old in-memory set over the restored one.
    func reloadFavoritesFromDefaults() {
        let d = UserDefaults.standard
        favoriteIDs = Set((d.stringArray(forKey: Self.favoritesKey) ?? []).compactMap(UUID.init))
        showFavoritesOnly = d.bool(forKey: Self.favoritesOnlyKey) && !favoriteIDs.isEmpty
        recentPresetIDs = (d.stringArray(forKey: Self.recentKey) ?? []).compactMap(UUID.init)
        hideBuiltInPresets = d.bool(forKey: Self.hideBuiltInKey)
        sidebarSort = SidebarSort(rawValue: d.string(forKey: Self.sidebarSortKey) ?? "") ?? Self.defaultSidebarSort
    }

    /// Stars of presets deleted for good.
    private func forgetStars(_ ids: [UUID]) {
        let live = Set(presets.map(\.id))
        let gone = Set(ids).subtracting(live)
        guard !favoriteIDs.isDisjoint(with: gone) else { return }
        favoriteIDs.subtract(gone)
        UserDefaults.standard.set(favoriteIDs.map(\.uuidString).sorted(), forKey: Self.favoritesKey)
        if favoriteIDs.isEmpty { showFavoritesOnly = false }
    }

    /// Per-preset records in UserDefaults (imports not yet reviewed, pointer
    /// warnings seen, rows as they were before 1.6) of presets deleted for
    /// good; they piled up forever otherwise. Call once the library and
    /// the trash no longer hold the preset.
    /// Ids read from preset files that did not load this launch.
    private var unreadableIDs: Set<String> = []

    private func pruneDefaultsRecords() {
        let keep = Set(presets.map(\.id.uuidString))
            .union(unreadableIDs)
            .union(recentlyDeleted.map(\.preset.id.uuidString))
            .union(deletedFolders.flatMap { $0.presets.map(\.id.uuidString) })
        let d = UserDefaults.standard
        // Also the backup marks a Put Back reads, and the presets still to
        // offer when a Switch or 8BitDo pad connects.
        let listKeys = [Self.unreviewedKey, Self.trashBefore16Key, Self.trashFrom16Key,
                        Self.trashBefore17Key, Self.trashFrom17Key]
            + LegacyRowCheck.Kind.allCases.map(\.pendingKey) + LegacyRowCheck.Kind.allCases.map(\.offeredKey)
        for key in listKeys {
            guard let ids = d.stringArray(forKey: key) else { continue }
            let kept = ids.filter { keep.contains($0) }
            if kept.count != ids.count { d.set(kept, forKey: key) }
        }
        for key in [Self.restrictionWarningKey, LegacyRowCheck.rowsKey] {
            guard let records = d.dictionary(forKey: key) else { continue }
            let kept = records.filter { keep.contains($0.key) }
            if kept.count != records.count { d.set(kept, forKey: key) }
        }
    }

    func toggleFavorite(_ preset: Preset) {
        if favoriteIDs.contains(preset.id) { favoriteIDs.remove(preset.id) } else { favoriteIDs.insert(preset.id) }
        UserDefaults.standard.set(favoriteIDs.map(\.uuidString).sorted(), forKey: Self.favoritesKey)
        // With the filter on and the last star removed, the list would be
        // empty with no way back to the rest; turn the filter off.
        if favoriteIDs.isEmpty { showFavoritesOnly = false }
    }

    /// The starred presets that still exist, by name. Kept: the sidebar
    /// asks for it several times per render, and it filtered and sorted
    /// the whole list each time.
    var favoritePresets: [Preset] {
        if let values = favoriteValues { return values }
        let order = favoriteOrder ?? presets.indices.filter { favoriteIDs.contains(presets[$0].id) }
            .sorted { presets[$0].shownName.localizedStandardCompare(presets[$1].shownName) == .orderedAscending }
        favoriteOrder = order
        let values = order.map { presets[$0] }
        favoriteValues = values
        return values
    }

    private let presetsDirectory: URL
    private let groupsFile: URL

    /// Goes up on every change the store publishes, whatever it is. The
    /// sidebar's rows are rebuilt only when this or their own key moves
    /// (SidebarRows), so a change to anything here still reaches them
    /// without the rows observing the store themselves. Not published.
    /// Counted from a nonisolated closure on a nonisolated count, so the
    /// counter can never trap whichever thread a change came from.
    nonisolated(unsafe) private(set) var publishCount = 0
    private var publishCounter: AnyCancellable?

    init() {
        // The default is settled once and kept: a new library's first launch
        // seeds the built-ins, after which it would read as an old library.
        if UserDefaults.standard.string(forKey: Self.sidebarSortKey) == nil {
            UserDefaults.standard.set(Self.defaultSidebarSort.rawValue, forKey: Self.sidebarSortKey)
        }
        // App presets directory
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = appSupport.appendingPathComponent("InputConfig", isDirectory: true)
        self.presetsDirectory = appDir.appendingPathComponent("presets", isDirectory: true)
        self.groupsFile = appDir.appendingPathComponent("groups.json")

        // Ensure directory exists
        try? FileManager.default.createDirectory(at: presetsDirectory, withIntermediateDirectories: true)

        LaunchSignpost.measure("PresetStore.load") {
            loadPresets()
            loadGroups()
            loadTrash()
        }
        publishCounter = objectWillChange.sink { @Sendable [weak self] _ in self?.publishCount &+= 1 }
    }

    // MARK: - Groups

    /// The folders file was missing or unreadable at launch (not the user
    /// deleting every folder, which leaves an empty file).
    private var groupsFileLost = false

    private func loadGroups() {
        guard let data = try? Data(contentsOf: groupsFile) else {
            groupsFileLost = true
            return
        }
        var loaded: [PresetGroup]
        if let all = try? JSONDecoder().decode([PresetGroup].self, from: data) {
            loaded = all
        } else {
            // Unreadable as a whole: keep every folder that still reads, and
            // move the file aside before anything writes over it. Before, the
            // next save replaced it and every folder was gone.
            loaded = []
            if let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                for item in list {
                    if let itemData = try? JSONSerialization.data(withJSONObject: item),
                       let group = try? JSONDecoder().decode(PresetGroup.self, from: itemData) {
                        loaded.append(group)
                    }
                }
            }
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = groupsFile.deletingLastPathComponent().appendingPathComponent("groups.unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: groupsFile, to: aside)
            ActivityLog.shared.error("Presets", "The folders file could not be read. \(loaded.count) folder\(loaded.count == 1 ? "" : "s") recovered; the original is kept as \(aside.lastPathComponent)")
            if !loaded.isEmpty {
                groups = loaded.sorted { $0.sortOrder < $1.sortOrder }
                saveGroups()
            } else {
                groupsFileLost = true
            }
        }
        groups = loaded.sorted { $0.sortOrder < $1.sortOrder }
        if repairGroups() { saveGroups() }
        // One-time: installs from before the flag existed mark the shipped
        // folders by their original names. A folder the user has since
        // renamed simply stays under My Presets, which is where they put it.
        let flaggedKey = "InputConfig.groups.builtInFlagged"
        if !UserDefaults.standard.bool(forKey: flaggedKey) {
            let shipped = Set(ExamplePresets.groupOrder)
            for i in groups.indices where shipped.contains(groups[i].name) {
                groups[i].isBuiltIn = true
            }
            UserDefaults.standard.set(true, forKey: flaggedKey)
            saveGroups()
        }
    }

    /// Folders the sidebar can always reach: one entry per id (a repeated
    /// id crashed the sidebar's list), and a folder whose parent is missing
    /// or whose parents loop is moved to the top level. Before, such a
    /// folder and every preset in it were on disk and nowhere on screen.
    /// Returns whether anything changed.
    @discardableResult
    private func repairGroups() -> Bool {
        var changed = false
        var seen = Set<UUID>()
        let unique = groups.filter { seen.insert($0.id).inserted }
        if unique.count != groups.count { groups = unique; changed = true }
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        for i in groups.indices {
            var visited: Set<UUID> = [groups[i].id]
            var parent = groups[i].parentID
            var broken = false
            while let p = parent {
                guard let next = byID[p], visited.insert(p).inserted else { broken = true; break }
                parent = next.parentID
            }
            if broken {
                groups[i].parentID = nil
                changed = true
            }
        }
        if changed {
            ActivityLog.shared.info("Presets", "Folders with a missing or looping parent were moved to the top level")
        }
        return changed
    }

    private func saveGroups() {
        // groups.json is tiny, so write it synchronously: a deferred write was
        // getting lost when folders were created during first-launch seeding
        // and the app was relaunched before the async write flushed, leaving
        // the seed flag set but no groups file (a permanent "no folders"
        // desync). Also make sure the parent directory exists so the write
        // can't silently fail on a brand-new install.
        try? FileManager.default.createDirectory(
            at: groupsFile.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        Self.write(try? JSONEncoder().encode(groups), to: groupsFile, what: String(localized: "your folders"))
    }

    /// Write a file and say so in the activity log when it fails. A failed
    /// write used to be silent: the app showed the edit saved and it was
    /// gone on the next launch.
    nonisolated private static func write(_ data: Data?, to url: URL, what: String) {
        do {
            guard let data else { throw CocoaError(.fileWriteUnknown) }
            // Written and cleared under the lock the retry holds, so an
            // older pending copy cannot land over this one.
            failedLock.lock()
            defer { failedLock.unlock() }
            try data.write(to: url, options: .atomic)
            failedWrites[url] = nil
        } catch {
            let message = "Could not save \(what): \(error.localizedDescription)"
            DispatchQueue.main.async { ActivityLog.shared.error("Presets", message) }
            // Kept and tried again, newest data first: a write that failed
            // on a full disk looked saved and was gone at the next launch.
            guard let data else { return }
            failedLock.lock()
            let first = !retryScheduled
            failedWrites[url] = (data, what)
            retryScheduled = true
            failedLock.unlock()
            if first { scheduleRetry() }
            // Through the run loop, not the main queue: a modal alert run
            // inside a main-queue block holds the queue, so the Emergency
            // Stop shortcut and timed key and click releases wait behind it
            // (the same fix as the quit and crash-restore alerts).
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { warnSaveFailed(what) } }
        }
    }

    nonisolated(unsafe) private static var failedWrites: [URL: (data: Data, what: String)] = [:]
    /// A retry pass is waiting or running; read and set under failedLock.
    nonisolated(unsafe) private static var retryScheduled = false
    nonisolated private static let failedLock = NSLock()
    @MainActor private static var warnedSaveFailed = false

    /// Tries the failed writes again every 30 seconds until they all land.
    nonisolated private static func scheduleRetry() {
        ioQueue.asyncAfter(deadline: .now() + 30) {
            failedLock.lock()
            let pending = failedWrites
            if pending.isEmpty { retryScheduled = false }
            failedLock.unlock()
            guard !pending.isEmpty else { return }
            var stillFailing = false
            for (url, entry) in pending {
                // Only while this is still the newest data for the file: a
                // later save that landed, or a delete, drops the entry, and
                // writing it then put back older data or a deleted preset.
                // Checked and written under the lock so neither can slip in.
                failedLock.lock()
                // Newer data replaced it: tried again on the next pass.
                guard failedWrites[url]?.data == entry.data else {
                    if failedWrites[url] != nil { stillFailing = true }
                    failedLock.unlock(); continue
                }
                let landed = (try? entry.data.write(to: url, options: .atomic)) != nil
                if landed { failedWrites[url] = nil }
                failedLock.unlock()
                if landed {
                    DispatchQueue.main.async { ActivityLog.shared.info("Presets", "Saved \(entry.what) on a later try") }
                } else {
                    stillFailing = true
                }
            }
            failedLock.lock()
            let again = stillFailing || !failedWrites.isEmpty
            retryScheduled = again
            failedLock.unlock()
            if again { scheduleRetry() }
        }
    }

    /// Once a session: the Mac could not save, the app keeps trying.
    @MainActor private static func warnSaveFailed(_ what: String) {
        guard !warnedSaveFailed else { return }
        // Not over another alert: stacked on the quit's own Could Not Save it
        // said the same thing twice, and the restart countdown was left
        // waiting under it. Said when that one is answered, if it still holds.
        if NSApp.modalWindow != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated { if unwrittenCount > 0 { warnSaveFailed(what) } }
                }
            }
            return
        }
        warnedSaveFailed = true
        let alert = NSAlert()
        alert.messageText = String(localized: "InputConfig Could Not Save")
        alert.informativeText = String(localized: "\(what.prefix(1).uppercased() + what.dropFirst()) could not be saved, usually because the disk is full. InputConfig keeps your changes and tries again every 30 seconds; free some space and they are saved by themselves.")
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate(ignoringOtherApps: true)  // in front, so the keyboard and VoiceOver reach it
        alert.runModal()
    }

    /// Create a new group with the given name and optional initial members.
    /// New groups go to the *top* of the list (lowest sortOrder), matching
    /// the "most recently added is most relevant" pattern users expect from
    /// Finder folders. Returns the new group's UUID so callers can act on
    /// it and play the highlight animation in the sidebar.
    @discardableResult
    func createGroup(named name: String, includingPresets ids: [UUID] = [],
                     parentID: UUID? = nil) -> UUID {
        // New folder sorts to the top of its own sibling set. sortOrder only
        // ever orders siblings (every query filters by parent first), so a
        // sibling-relative min-1 is safe and avoids renumbering the rest.
        let minOrder = groups.filter { $0.parentID == parentID }.map(\.sortOrder).min() ?? 1
        let group = PresetGroup(name: name, sortOrder: max(Preset.sortOrderRange.lowerBound, minOrder - 1), parentID: parentID)
        groups.append(group)
        saveGroups()

        // Move the specified presets into the new group
        for id in ids {
            if let index = presets.firstIndex(where: { $0.id == id }) {
                presets[index].groupID = group.id
                savePresetToDisk(presets[index])
            }
        }
        return group.id
    }

    /// Re-insert a group from a backup envelope, preserving its UUID so
    /// presets that reference `groupID` keep working after restore. Used
    /// by Settings > Restore Backup; differs from `createGroup` (which
    /// always mints a fresh UUID). If the same UUID already exists
    /// locally we skip rather than overwriting - the user's current
    /// name / color / order wins, since they're the one looking at
    /// this Mac right now.
    func upsertGroup(_ group: PresetGroup) {
        if groups.contains(where: { $0.id == group.id }) { return }
        // Into sortOrder order first (stable), so renumbering from array
        // position keeps the order the sidebar shows: a folder made this
        // session sorts first but sat last in the array, and jumped to the
        // bottom when a backup restore added a folder.
        groups = groups.enumerated()
            .sorted { ($0.element.sortOrder, $0.offset) < ($1.element.sortOrder, $1.offset) }
            .map(\.element)
        groups.append(group)
        normalizeGroupOrder()
        saveGroups()
    }

    /// Rewrite `sortOrder` to match the current in-memory order, 0...N-1.
    /// Called after any reorder so future loads come back in the right order.
    private func normalizeGroupOrder() {
        for i in groups.indices {
            groups[i].sortOrder = i
        }
    }

    func renameGroup(_ groupID: UUID, to newName: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[index].name = newName
        saveGroups()
    }

    /// The folder and every folder nested in it.
    private func groupSubtree(_ root: PresetGroup) -> [PresetGroup] {
        var subtree = [root]
        var queue = [root.id]
        // A parent loop on disk (repairGroups clears one at load, but not
        // one made since) would otherwise walk forever.
        var visited: Set<UUID> = [root.id]
        while let parent = queue.popLast() {
            for child in groups where child.parentID == parent && visited.insert(child.id).inserted {
                subtree.append(child)
                queue.append(child.id)
            }
        }
        return subtree
    }

    /// True when the running preset sits in this folder or one inside it,
    /// so deleting the folder has to stop the engine first.
    func folderHoldsActivePreset(_ groupID: UUID) -> Bool {
        guard let root = groups.first(where: { $0.id == groupID }), let active = activePresetId else { return false }
        let ids = Set(groupSubtree(root).map(\.id))
        return presets.contains { $0.id == active && ($0.groupID.map(ids.contains) ?? false) }
    }

    /// Delete a folder into the trash: the folder, every folder inside it,
    /// and every preset in any of them go together as one trash entry, so
    /// Put Back restores the whole thing where it was.
    func deleteGroup(_ groupID: UUID) {
        guard let root = groups.first(where: { $0.id == groupID }) else { return }
        let subtree = groupSubtree(root)
        let ids = Set(subtree.map(\.id))
        // Stored as not running (see deletePreset).
        let inside = presets.filter { $0.groupID.map(ids.contains) ?? false }
            .map { preset -> Preset in var p = preset; p.isActive = false; return p }
        if inside.contains(where: { $0.id == activePresetId }) {
            deactivateAll()
        }
        // The trash copy is written and confirmed on disk BEFORE any preset
        // file is removed. The old order deleted first and wrote the undo
        // envelope after, with the write itself allowed to fail quietly, so
        // a full disk or a bad encode meant every preset in the folder was
        // gone with nothing to put back. If the copy cannot be written the
        // folder stays where it is and the user is told.
        // Its own id, not the folder's: a folder a backup restore brought
        // back while its Trash copy stayed, deleted again, overwrote that
        // copy and made two entries with one id.
        let entry = DeletedFolder(id: UUID(), name: root.name, deletedAt: Date(),
                                  groups: subtree, presets: inside)
        guard writeDeletedFolder(entry) else {
            ActivityLog.shared.error("Presets", "Could not move folder \(root.name) to the trash: the trash copy could not be written, so nothing was deleted")
            return
        }
        for preset in inside {
            presets.removeAll { $0.id == preset.id }
            let file = presetsDirectory.appendingPathComponent(preset.filename)
            // After any queued write for it, which the bump turns into a no-op.
            cancelPendingWrites(for: preset.id, file: file)
            Self.ioQueue.async { try? FileManager.default.removeItem(at: file) }
        }
        groups.removeAll { ids.contains($0.id) }
        saveGroups()
        // Same rule as deleting one preset: stars stay for Put Back, but
        // with none left in the library the filter turns off.
        if !presets.contains(where: { favoriteIDs.contains($0.id) }) { showFavoritesOnly = false }
        deletedFolders.insert(entry, at: 0)
        ActivityLog.shared.post(.event, "Presets", "Folder \(root.name) moved to the trash with \(inside.count) preset\(inside.count == 1 ? "" : "s")")
    }

    /// A folder in the trash: its subtree of folders and the presets that
    /// were inside, kept whole so it can be put back as it was.
    struct DeletedFolder: Identifiable, Codable {
        let id: UUID
        let name: String
        let deletedAt: Date
        let groups: [PresetGroup]
        let presets: [Preset]
    }

    /// Folders the user has deleted, newest first. Each is one file under
    /// `trash/folders/`.
    @Published var deletedFolders: [DeletedFolder] = []

    /// Made once; the three trash and version folders used to be created
    /// again on every access.
    private lazy var trashFoldersDirectory: URL = {
        let dir = trashDirectory.appendingPathComponent("folders", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private func deletedFolderFile(_ entry: DeletedFolder) -> URL {
        trashFoldersDirectory.appendingPathComponent("\(entry.id.uuidString).json")
    }

    /// Returns false if the trash copy did not make it to disk, so the
    /// caller can refuse to delete anything.
    @discardableResult
    private func writeDeletedFolder(_ entry: DeletedFolder) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(entry)
            let url = deletedFolderFile(entry)
            try data.write(to: url, options: .atomic)
            return FileManager.default.fileExists(atPath: url.path)
        } catch {
            NSLog("PresetStore.writeDeletedFolder: \(error)")
            return false
        }
    }

    private func loadDeletedFolders() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: trashFoldersDirectory, includingPropertiesForKeys: nil) else { return }
        var loaded: [DeletedFolder] = []
        let jsonFiles = files.filter { $0.pathExtension == "json" }
        let decoded = Self.decodeFiles(jsonFiles) { try $0.decode(DeletedFolder.self, from: $1) }
        for (url, read) in zip(jsonFiles, decoded) {
            do {
                loaded.append(try read.result.get())
            } catch {
                NSLog("PresetStore.loadDeletedFolders: skipping \(url.lastPathComponent): \(error)")
            }
        }
        deletedFolders = loaded.sorted { $0.deletedAt > $1.deletedAt }
    }

    /// Put a trashed folder back: its folders where they were (top level if
    /// the parent is gone), then its presets.
    func restoreDeletedFolder(_ entry: DeletedFolder) {
        guard deletedFolders.contains(where: { $0.id == entry.id }) else { return }
        deletedFolders.removeAll { $0.id == entry.id }
        try? FileManager.default.removeItem(at: deletedFolderFile(entry))

        // A built-in folder Restore Built-in Presets made again while this
        // one was in the Trash takes this one's presets: two folders of the
        // name showed, one always empty.
        var merged: [UUID: UUID] = [:]
        // Parents first, so a subfolder is matched under the folder its
        // parent merged into (two of each built-in subfolder showed).
        let ids = Set(entry.groups.map(\.id))
        func depth(_ g: PresetGroup) -> Int {
            var d = 0, p = g.parentID
            while let id = p, ids.contains(id), d < 16 { d += 1; p = entry.groups.first { $0.id == id }?.parentID }
            return d
        }
        for group in entry.groups.sorted(by: { depth($0) < depth($1) }) where !groups.contains(where: { $0.id == group.id }) {
            let parent = group.parentID.map { merged[$0] ?? $0 }
            if group.isBuiltIn, let same = groups.first(where: { $0.isBuiltIn && $0.name == group.name && $0.parentID == parent }) {
                merged[group.id] = same.id
                continue
            }
            groups.append(group)
        }
        for index in groups.indices {
            if let parent = groups[index].parentID, let into = merged[parent] { groups[index].parentID = into }
        }
        let known = Set(groups.map(\.id))
        for index in groups.indices {
            if let parent = groups[index].parentID, !known.contains(parent) {
                groups[index].parentID = nil
            }
        }
        groups.sort { $0.sortOrder < $1.sortOrder }
        saveGroups()

        for preset in entry.presets where !presets.contains(where: { $0.id == preset.id }) {
            // Not running, and a shortcut another preset took meanwhile
            // stays with that one, as with a single preset put back.
            var back = preset
            if let folder = back.groupID, let into = merged[folder] { back.groupID = into }
            if takeDeletedBefore16(entry.deletedAt, id: back.id) { back = upgradedFromBefore16(back) }
            // Deleted before 1.7 ran, it missed the one-shot cursor change.
            if takeDeletedBefore17(entry.deletedAt, id: back.id) { _ = Self.stopGameCursorGuards(&back) }
            back.isActive = false
            clearConflictingHotKey(&back)
            savePreset(back, skipSnapshot: true)
        }
        ActivityLog.shared.post(.event, "Presets", "Folder \(entry.name) put back")
    }

    /// Permanently delete a trashed folder and everything that was in it.
    func permanentlyDeleteFolder(_ entry: DeletedFolder) {
        deletedFolders.removeAll { $0.id == entry.id }
        forgetStars(entry.presets.map(\.id))
        try? FileManager.default.removeItem(at: deletedFolderFile(entry))
        // Its presets' version history goes with it, unless one is live.
        let live = Set(presets.map(\.id))
        let ids = entry.presets.map(\.id).filter { !live.contains($0) }
        Self.ioQueue.async { for id in ids { self.removeVersions(of: id) } }
        pruneDefaultsRecords()
        noteIfEmptiedOnPurpose()
    }

    func toggleGroupExpanded(_ groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[index].isExpanded.toggle()
        saveGroups()
    }

    /// Set a folder's expanded state explicitly (unlike toggle). Used when
    /// adding a subfolder or moving a folder so the destination opens to
    /// reveal the change.
    func setGroupExpanded(_ groupID: UUID, _ expanded: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        if groups[index].isExpanded != expanded {
            groups[index].isExpanded = expanded
            saveGroups()
        }
    }

    /// Every folder at once, for Expand All and Collapse All: the list is
    /// changed in a copy and handed over once, so the folders file is
    /// written once and the sidebar hears of one change. One call per
    /// folder wrote the file and published once for each.
    func setAllGroupsExpanded(_ expanded: Bool) {
        guard let all = Self.groups(groups, allExpanded: expanded) else { return }
        groups = all
        saveGroups()
    }

    /// The list with every folder expanded or collapsed, nil when it is
    /// that way already (nothing to write, nothing to publish).
    nonisolated static func groups(_ groups: [PresetGroup], allExpanded expanded: Bool) -> [PresetGroup]? {
        guard groups.contains(where: { $0.isExpanded != expanded }) else { return nil }
        var all = groups
        for i in all.indices { all[i].isExpanded = expanded }
        return all
    }

    /// Set the user-pickable tint for a folder. Pass nil to clear the
    /// tint (renders as neutral). The string must be a name from
    /// `PresetGroup.colorOptions` so the lookup in the sidebar stays
    /// stable across app launches.
    func setGroupColor(_ groupID: UUID, color: String?) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[index].color = color
        saveGroups()
    }

    /// Apply the ship-default tint to this folder (looked up by name in
    /// `ExamplePresets.groupDefaultColors`). No-op for user-created
    /// folders whose name doesn't match a built-in group.
    func applyDefaultGroupColor(_ groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let defaultColor = ExamplePresets.groupDefaultColors[groups[index].name]
        groups[index].color = defaultColor
        saveGroups()
    }

    // MARK: - Nested folders

    /// Top-level folders (no parent), in display order.
    var topLevelGroups: [PresetGroup] {
        orderedGroups(under: nil)
    }

    /// Child folders of `parentID` (nil: the top level), in display order,
    /// from the cache when it already holds them.
    private func orderedGroups(under parentID: UUID?) -> [PresetGroup] {
        if let cached = subgroupsCache[parentID] { return cached }
        let ordered = inSidebarOrder(groups.filter { $0.parentID == parentID })
        subgroupsCache[parentID] = ordered
        return ordered
    }

    /// The user's own top-level folders, listed under My Presets.
    var userTopLevelGroups: [PresetGroup] { topLevelGroups.filter { !$0.isBuiltIn } }
    /// The shipped top-level folders, listed under Built-in Presets.
    var builtInTopLevelGroups: [PresetGroup] { topLevelGroups.filter { $0.isBuiltIn } }

    /// Reorder within one of the two sidebar lists. The moved folders take
    /// the sort slots that list already occupies, in the new order, so the
    /// other list is untouched.
    func moveTopLevelGroups(builtIn: Bool, fromOffsets source: IndexSet, toOffset destination: Int) {
        // Checked before the switch to Manual: a refused move (offsets from
        // another list) left the sidebar on Manual with every row renumbered.
        // The switch keeps the order on screen, so the count holds after it.
        let shown = (builtIn ? builtInTopLevelGroups : userTopLevelGroups).count
        let valid = IndexSet(source.filter { $0 >= 0 && $0 < shown })
        guard !valid.isEmpty else { return }
        switchToManualKeepingOrder()
        var subset = builtIn ? builtInTopLevelGroups : userTopLevelGroups
        // Two folders on one number (a folder put back from the Trash onto a
        // number a new folder took): the move swapped equal numbers and said
        // it moved. Dense numbers first, in the order shown.
        var slots = subset.map(\.sortOrder).sorted()
        if Set(slots).count != slots.count { slots = Array(slots[0]..<(slots[0] + slots.count)) }
        subset.move(fromOffsets: valid, toOffset: min(max(destination, 0), subset.count))
        for (i, g) in subset.enumerated() {
            if let idx = groups.firstIndex(where: { $0.id == g.id }) {
                groups[idx].sortOrder = slots[i]
            }
        }
        saveGroups()
    }

    /// Every preset in the order the sidebar lists them: presets outside any
    /// folder, then the user's folders, then the built-in ones, each folder
    /// with its subfolders before its own presets, as the sidebar draws
    /// them. `presets` is sorted by each
    /// preset's place inside its own folder, mixed across folders, so it is
    /// not "higher in the sidebar".
    var presetsInSidebarOrder: [Preset] {
        func walk(_ group: PresetGroup) -> [Preset] {
            subgroups(of: group.id).flatMap(walk) + presets(in: group.id)
        }
        return presets(in: nil) + userTopLevelGroups.flatMap(walk)
            + (hideBuiltInPresets ? [] : builtInTopLevelGroups.flatMap(walk))
    }

    /// Direct child folders of the given folder, in display order.
    func subgroups(of parentID: UUID) -> [PresetGroup] {
        orderedGroups(under: parentID)
    }

    /// True if `candidate` is `ancestor` itself or nested anywhere beneath it.
    /// Used to block moves that would create a cycle.
    func isGroup(_ candidate: UUID, descendantOfOrEqualTo ancestor: UUID) -> Bool {
        var cursor: UUID? = candidate
        var hops = 0
        while let c = cursor, hops < 256 {
            if c == ancestor { return true }
            cursor = groups.first(where: { $0.id == c })?.parentID
            hops += 1
        }
        return false
    }

    /// Re-parent a folder (nil = make it top-level). No-ops if it would create
    /// a cycle (moving a folder into itself or one of its own descendants).
    func setGroupParent(_ groupID: UUID, parentID: UUID?) {
        if let parentID {
            if parentID == groupID { return }
            if isGroup(parentID, descendantOfOrEqualTo: groupID) { return }
        }
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        // Moved where it already is: nothing to do (it jumped in the order).
        guard groups[index].parentID != parentID else { return }
        groups[index].parentID = parentID
        // Drop it at the top of its new sibling set.
        let minOrder = groups.filter { $0.parentID == parentID && $0.id != groupID }
            .map(\.sortOrder).min() ?? 1
        groups[index].sortOrder = max(Preset.sortOrderRange.lowerBound, minOrder - 1)
        saveGroups()
    }

    /// Drag-reorder for the top-level folder list. Reassigns sortOrder only for
    /// top-level folders; nested folders keep their own ordering.
    func moveTopLevelGroups(fromOffsets source: IndexSet, toOffset destination: Int) {
        var top = topLevelGroups
        // Each element of the sidebar's ForEach renders as a DisclosureGroup,
        // so when folders are expanded SwiftUI reports ROW offsets rather than
        // element offsets (see OutlineListCoordinator.moveCells(fromRows:to:)).
        // Those can point past the end of this array, and
        // MutableCollection.move traps rather than failing softly, which
        // crashed the app on any drag with a folder open.
        let valid = IndexSet(source.filter { $0 >= 0 && $0 < top.count })
        guard !valid.isEmpty else { return }
        let target = min(max(destination, 0), top.count)
        top.move(fromOffsets: valid, toOffset: target)
        for (i, g) in top.enumerated() {
            if let idx = groups.firstIndex(where: { $0.id == g.id }) {
                groups[idx].sortOrder = i
            }
        }
        saveGroups()
    }

    /// Drop one preset onto another: put `presetID` at `targetID`'s position.
    ///
    /// This is the single gesture behind both reordering inside a folder and
    /// moving between folders, which is why it takes a target ROW rather than
    /// an index: the drop tells us exactly where the user aimed. If the two
    /// live in different containers the dragged preset adopts the target's
    /// folder on the way. Both affected containers are renumbered so their
    /// `sortOrder` values stay dense.
    func movePreset(_ presetID: UUID, toPositionOf targetID: UUID) {
        guard presetID != targetID,
              presets.contains(where: { $0.id == presetID }),
              presets.contains(where: { $0.id == targetID }) else { return }

        // A drop in a sorted list makes what is on screen the manual order
        // first, as Move Up does; otherwise the row snapped back by name.
        // The indices are taken after it: the switch re-sorts the array.
        switchToManualKeepingOrder()
        guard let dragIdx = presets.firstIndex(where: { $0.id == presetID }),
              let target = presets.first(where: { $0.id == targetID }) else { return }
        // The lists the two are shown in: a folder that is gone handed the
        // dragged preset its dead id and numbered it apart from its list.
        let sourceGroup = container(of: presets[dragIdx].groupID)
        let destGroup = container(of: target.groupID)

        // Moving down within one folder lands after the target, moving up
        // or from another folder lands before it: always "before" meant a
        // drop on the row just below did nothing and nothing could go last.
        let current = presets(in: destGroup)
        let movingDown = sourceGroup == destGroup
            && (current.firstIndex(where: { $0.id == presetID }) ?? 0) < (current.firstIndex(where: { $0.id == targetID }) ?? 0)
        var destList = current.filter { $0.id != presetID }
        let targetAt = destList.firstIndex(where: { $0.id == targetID }) ?? destList.count
        let insertAt = movingDown ? min(targetAt + 1, destList.count) : targetAt
        // Changed as a local copy and published once below: each element
        // write published the whole list and dropped the sidebar caches.
        var list = presets
        list[dragIdx].groupID = destGroup
        destList.insert(list[dragIdx], at: insertAt)

        renumber(destList, in: &list)
        if sourceGroup != destGroup {
            // The source folder as `presets(in:)` lists it, from the copy.
            let source = inSidebarOrder(list.indices.filter(isMember(of: sourceGroup, in: list)).map { list[$0] })
            renumber(source.filter { $0.id != presetID }, in: &list)
            // Its new folder is saved even when its number stayed the same,
            // which renumber skips: the move was lost on relaunch.
            if let idx = list.firstIndex(where: { $0.id == presetID }) {
                savePresetToDisk(list[idx])
            }
        }
        presets = Self.inDisplayOrder(list)
    }

    /// Write 0..n-1 into the given presets' sortOrder and persist the ones
    /// that actually changed. Never goes through `savePreset`, which would
    /// stamp modifiedAt and make a drag look like an edit.
    private func renumber(_ ordered: [Preset], in list: inout [Preset]) {
        for (i, m) in ordered.enumerated() {
            guard let idx = list.firstIndex(where: { $0.id == m.id }) else { continue }
            if list[idx].sortOrder != i || list[idx].groupID != m.groupID {
                list[idx].sortOrder = i
                savePresetToDisk(list[idx])
            }
        }
    }

    /// Move a preset into a group (or remove from group if nil).
    func setPresetGroup(_ presetID: UUID, groupID: UUID?) {
        guard let index = presets.firstIndex(where: { $0.id == presetID }) else { return }
        presets[index].groupID = groupID
        savePresetToDisk(presets[index])
    }

    /// Returns the list of presets that belong to the given group (or
    /// ungrouped presets if groupID is nil). Maintains the sort order of
    /// `presets` so the sidebar stays stable when groups change.
    func presets(in groupID: UUID?) -> [Preset] {
        if let cached = presetsInValues[groupID] { return cached }
        let order = presetsInOrder[groupID] ?? presets.indices.filter(isMember(of: groupID))
            .sorted { sidebarPrecedes(presets[$0], presets[$1]) }
        presetsInOrder[groupID] = order
        let values = order.map { presets[$0] }
        presetsInValues[groupID] = values
        return values
    }

    /// Whether the preset at an index of `presets` is listed in that folder
    /// (nil: ungrouped, or in a folder that no longer exists).
    private func isMember(of groupID: UUID?, in list: [Preset]? = nil) -> (Int) -> Bool {
        let list = list ?? presets
        if let groupID {
            return { list[$0].groupID == groupID }
        }
        let validIDs = Set(groups.map(\.id))
        return { list[$0].groupID.map { !validIDs.contains($0) } ?? true }
    }

    /// `presets(in:)` worked out again, for the Test Bench to hold the
    /// cached answer against.
    func presetsUncached(in groupID: UUID?) -> [Preset] {
        inSidebarOrder(presets.indices.filter(isMember(of: groupID)).map { presets[$0] })
    }

    /// Reorder presets WITHIN one container: a folder, or the ungrouped list
    /// when `groupID` is nil.
    ///
    /// The offsets SwiftUI hands us index the visible rows of that one
    /// container, which is why this works on `presets(in:)` rather than the
    /// global array. Previously there was no preset-level `.onMove` at all, so
    /// dragging a preset landed on the FOLDER list's handler with row-based
    /// offsets and rows appeared to vanish. Positions are written back to each
    /// preset's `sortOrder` so the arrangement survives relaunch.
    func movePresets(in groupID: UUID?, fromOffsets source: IndexSet, toOffset destination: Int) {
        // Checked before the switch to Manual, as moveTopLevelGroups does.
        let shown = presets(in: groupID).count
        let valid = IndexSet(source.filter { $0 >= 0 && $0 < shown })
        guard !valid.isEmpty else { return }
        switchToManualKeepingOrder()
        var visible = presets(in: groupID)
        visible.move(fromOffsets: valid, toOffset: min(max(destination, 0), visible.count))

        // A local copy, published once (see movePreset).
        var list = presets
        for (i, m) in visible.enumerated() {
            guard let idx = list.firstIndex(where: { $0.id == m.id }) else { continue }
            guard list[idx].sortOrder != i else { continue }
            list[idx].sortOrder = i
            // Deliberately NOT savePreset(): that stamps modifiedAt, which
            // would make "I dragged a row" look like "I edited the preset".
            savePresetToDisk(list[idx])
        }
        presets = Self.inDisplayOrder(list)
    }

    // MARK: - Loading

    /// Reads and decodes every file at once, a file per thread, and hands
    /// the results back in the files' order, so what is done with them
    /// after (on main) sees them as the one-at-a-time read did. `decode`
    /// touches no store state, and the rows a file drops or keeps raw are
    /// counted in that file's own RowDecodeCounts, never in the statics.
    nonisolated static func decodeFiles<T>(_ urls: [URL],
                                           _ decode: @escaping @Sendable (JSONDecoder, Data) throws -> T) -> [PresetFileDecode<T>] {
        let slots = PresetDecodeSlots<T>(count: urls.count)
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            let counts = RowDecodeCounts()
            let data = try? Data(contentsOf: urls[i])
            let result = Result<T, Error> {
                // Read again when the first read failed, for its error.
                let bytes = try data ?? Data(contentsOf: urls[i])
                // Refused before the decode: see `JSONValue.nestsTooDeep`.
                if JSONValue.nestsTooDeep(bytes) { throw JSONValue.nestingError }
                let decoder = JSONDecoder()
                decoder.userInfo[RowDecodeCounts.key] = counts
                return try decode(decoder, bytes)
            }
            slots.lock.lock()
            slots.items[i] = PresetFileDecode(data: data, result: result, counts: counts)
            slots.lock.unlock()
        }
        // concurrentPerform returns once every iteration has: each slot is set.
        return slots.items.map { $0! }
    }

    func loadPresets() {
        var loaded: [Preset] = []

        // Load native format presets
        JoystickMapping.droppedRowsDuringDecode = 0
        var unreadable: [String] = []
        var lossy: [String] = []
        var kept = 0
        var fileOf: [UUID: [URL]] = [:]
        var droppedRows = 0
        if let listed = try? FileManager.default.contentsOfDirectory(at: presetsDirectory, includingPropertiesForKeys: nil) {
            let files = listed.filter { $0.pathExtension == "json" }
            // Read and decoded on every core while main waits, then taken in
            // the listed order exactly as before: one file at a time on main
            // was most of launch before the window.
            let decoded = Self.decodeFiles(files) { try $0.decode(Preset.self, from: $1) }
            for (file, read) in zip(files, decoded) {
                // A file that failed partway still counted its rows, as the
                // shared counter did.
                droppedRows += read.counts.dropped
                do {
                    var preset = try read.result.get()
                    // The file's real name, not the one written inside it:
                    // a stale inner name pointed saves and deletes at a
                    // different file, and a deleted preset came back.
                    preset.filename = file.lastPathComponent
                    kept += read.counts.kept
                    if read.counts.dropped > 0 {
                        // Rows even raw JSON could not hold: keep the file as
                        // it is before any save here rewrites it.
                        let backup = file.appendingPathExtension("bak")
                        if !FileManager.default.fileExists(atPath: backup.path) {
                            try? FileManager.default.copyItem(at: file, to: backup)
                        }
                        lossy.append(preset.name)
                    }
                    fileOf[preset.id, default: []].append(file)
                    loaded.append(preset)
                } catch {
                    // Log instead of silently swallowing so a corrupt or
                    // schema-mismatched file is diagnosable rather than vanishing.
                    NSLog("PresetStore.loadPresets: skipping \(file.lastPathComponent): \(error)")
                    unreadable.append(file.lastPathComponent)
                    // Its id, if that much reads: the preset's records (an
                    // import not yet reviewed) are kept for when it reads again.
                    struct IDOnly: Decodable { let id: UUID }
                    if let data = read.data, let only = try? JSONDecoder().decode(IDOnly.self, from: data) {
                        unreadableIDs.insert(only.id.uuidString)
                    }
                }
            }
        }
        // Say so where the user can see it. A preset that quietly disappears
        // from the sidebar reads as data loss; a line in the activity log
        // with the file name reads as something that can be fixed.
        if !unreadable.isEmpty {
            ActivityLog.shared.error("Presets", "\(unreadable.count) preset file\(unreadable.count == 1 ? "" : "s") could not be read and \(unreadable.count == 1 ? "was" : "were") left in place: \(unreadable.joined(separator: ", "))")
        }
        let dropped = droppedRows
        if dropped > 0 {
            ActivityLog.shared.warning("Presets", "\(dropped) binding row\(dropped == 1 ? "" : "s") could not be read in \(lossy.joined(separator: ", ")); the original file\(lossy.count == 1 ? " is" : "s are") kept beside it with .bak added")
            JoystickMapping.droppedRowsDuringDecode = 0
        }
        if kept > 0 {
            ActivityLog.shared.info("Presets", "\(kept) row\(kept == 1 ? "" : "s") could not be read (made by a newer version of InputConfig, or edited by hand), will not work in this version, and \(kept == 1 ? "is" : "are") kept unchanged in the preset file")
        }
        JoystickMapping.keptRowsDuringDecode = 0

        // A group whose rows are all screen regions but which was pinned to
        // the Touchpad template (there was no Screen template before 1.5)
        // is moved to Screen, once, and written back.
        for i in loaded.indices {
            var changed = false
            for g in loaded[i].joysticks.indices {
                let group = loaded[i].joysticks[g]
                if group.inputKind == .touchpad, !group.bindings.isEmpty,
                   group.bindings.allSatisfy({ $0.input.type == .cursorRegion }) {
                    loaded[i].joysticks[g].inputKind = .screen
                    changed = true
                }
            }
            if changed { savePresetToDisk(loaded[i]) }
        }

        // De-duplicate by preset id. Two on-disk files can end up sharing an
        // internal id (e.g. importing a preset whose id collides with an
        // existing one: import keeps the decoded id but writes a new filename).
        // Without this the sidebar shows two rows for one identity and id-keyed
        // mutations touch only one of them, diverging memory from disk. Keep the
        // most recently modified copy.
        if !loaded.isEmpty {
            var byID: [UUID: Preset] = [:]
            // A hand edit leaves modifiedAt alone, so a tie goes to the file
            // changed last on disk, not to whichever was listed first.
            func fileDate(_ p: Preset) -> Date {
                let url = presetsDirectory.appendingPathComponent(p.filename)
                return (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            }
            for p in loaded {
                if let existing = byID[p.id] {
                    if existing.modifiedAt > p.modifiedAt { continue }
                    if existing.modifiedAt == p.modifiedAt, fileDate(existing) >= fileDate(p) { continue }
                }
                byID[p.id] = p
            }
            if byID.count != loaded.count {
                NSLog("PresetStore.loadPresets: collapsed \(loaded.count - byID.count) duplicate-id preset(s)")
                // Move the losing copies out of the presets folder, or they
                // are read again on every launch and one can come back.
                let aside = presetsDirectory.deletingLastPathComponent()
                    .appendingPathComponent("duplicates", isDirectory: true)
                try? FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
                for (id, files) in fileOf where files.count > 1 {
                    let winner = byID[id]?.filename
                    for file in files where file.lastPathComponent != winner {
                        try? FileManager.default.moveItem(at: file, to: aside.appendingPathComponent(file.lastPathComponent))
                        // Said where it went, so a missing copy can be found.
                        let name = file.lastPathComponent
                        DispatchQueue.main.async {
                            ActivityLog.shared.warning("Presets", "\(name) has the same id as another preset file; it was moved to the duplicates folder beside the presets folder")
                        }
                    }
                }
                loaded = Array(byID.values)
            }
        }

        // First-launch example seeding is handled by `reseedExamplePresets`
        // (called from ContentView.onAppear), not here. Doing it here too
        // wrote example presets without group IDs because the group-seed
        // step hadn't run yet, which caused everything to land Ungrouped.

        // Always start with nothing active
        for i in loaded.indices {
            loaded[i].isActive = false
        }
        // Order by the user's explicit arrangement. Files written before
        // sortOrder existed have nil and fall back to newest-modified-first,
        // which is exactly how the sidebar used to look, so an upgrade does
        // not visibly reshuffle anyone's library. Those nils are then filled
        // in and written back once, and after that the order is stable: it no
        // longer moves just because a preset was edited.
        presets = Self.inDisplayOrder(loaded)
        migrateMissingSortOrderIfNeeded()
    }

    /// Sort by explicit position, then by recency for anything not yet placed.
    /// Ties break on name so the result is deterministic.
    static func inDisplayOrder(_ list: [Preset]) -> [Preset] {
        list.sorted(by: displayPrecedes)
    }

    static func displayPrecedes(_ a: Preset, _ b: Preset) -> Bool {
        switch (a.sortOrder, b.sortOrder) {
        case let (x?, y?):
            if x != y { return x < y }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        case (nil, _?):  return false      // unplaced sinks below placed
        case (_?, nil):  return true
        default:
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// One-time fill of sortOrder for presets written before it existed.
    /// Runs per container so numbering is dense inside each folder.
    private func migrateMissingSortOrderIfNeeded() {
        guard presets.contains(where: { $0.sortOrder == nil }) else { return }
        var containers: [UUID?: [Preset]] = [:]
        for p in presets { containers[p.groupID, default: []].append(p) }
        var changed: [Preset] = []
        for (_, members) in containers {
            for (i, m) in Self.inDisplayOrder(members).enumerated() {
                guard let idx = presets.firstIndex(where: { $0.id == m.id }) else { continue }
                if presets[idx].sortOrder != i {
                    presets[idx].sortOrder = i
                    changed.append(presets[idx])
                }
            }
        }
        presets = Self.inDisplayOrder(presets)
        for p in changed { savePresetToDisk(p) }
    }

    /// Re-seed example presets and (on first install only) the default
    /// groups. Presets are matched by name; groups are seeded behind a
    /// one-shot UserDefaults flag so an App Store update never overwrites a
    /// user's renamed or deleted groups.
    /// Puts back every built-in preset that is missing from the library
    /// (deleted, or lost with the presets folder), with its folder if that
    /// is gone too. A built-in still in the library, edited or not, is left
    /// alone. Returns how many came back. Before, a name once seeded was
    /// never seeded again, so a lost presets folder left no built-ins.
    @discardableResult
    func restoreBuiltInPresets() -> Int {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: Self.emptiedOnPurposeKey)
        // One in the Trash is put back from there, as Help says the button
        // does (a fresh copy beside it would have left two after Put Back).
        let builtIn = Set(ExamplePresets.all.map(\.name))
        var putBack = 0
        // Folders first: a single built-in put back while its trashed folder
        // was still away lost its folder and landed in My Presets.
        for folder in deletedFolders where folder.presets.contains(where: { trashed in builtIn.contains(trashed.name) && !presets.contains(where: { $0.name == trashed.name }) }) {
            putBack += folder.presets.filter { builtIn.contains($0.name) }.count
            restoreDeletedFolder(folder)
        }
        for entry in recentlyDeleted where builtIn.contains(entry.preset.name) && !presets.contains(where: { $0.name == entry.preset.name }) {
            if restoreDeleted(entry) { putBack += 1 }
        }
        let have = Set(presets.map(\.name))
        let missing = ExamplePresets.all.map(\.name).filter { !have.contains($0) }
        guard !missing.isEmpty else {
            if putBack > 0 { ActivityLog.shared.info("Presets", "Put back \(putBack) built-in preset\(putBack == 1 ? "" : "s") from the Trash") }
            return putBack
        }
        let ledgerKey = "InputConfig.seededExampleNames.v1"
        var ledger = Set(defaults.stringArray(forKey: ledgerKey) ?? [])
        ledger.subtract(missing)
        defaults.set(Array(ledger).sorted(), forKey: ledgerKey)
        // An empty ledger with the seeded flag set reads as an old install
        // and stamps everything as seeded; clear the flag so they come back.
        if ledger.isEmpty { defaults.set(false, forKey: "InputConfig.seededExamples.v1") }
        defaults.set(false, forKey: "InputConfig.seededExampleGroups.v1")
        defaults.removeObject(forKey: "InputConfig.lastExampleSeedBuild")
        reseedExamplePresets()
        ActivityLog.shared.info("Presets", "Restored \(missing.count + putBack) built-in preset\(missing.count + putBack == 1 ? "" : "s")")
        return missing.count + putBack
    }

    /// At launch: an empty library with nothing in the Trash lost its files
    /// (or the first launch could not write them), so the built-ins return.
    /// Not when the person emptied it on purpose (deleted every preset and
    /// emptied the Trash): they came back at every launch.
    func restoreBuiltInsIfLibraryLost() {
        // A library with presets again was not emptied for good.
        if !presets.isEmpty { UserDefaults.standard.set(false, forKey: Self.emptiedOnPurposeKey) }
        guard presets.isEmpty, recentlyDeleted.isEmpty, deletedFolders.isEmpty,
              !UserDefaults.standard.bool(forKey: Self.emptiedOnPurposeKey),
              !(UserDefaults.standard.stringArray(forKey: "InputConfig.seededExampleNames.v1") ?? []).isEmpty else { return }
        restoreBuiltInPresets()
    }

    nonisolated static let emptiedOnPurposeKey = "InputConfig.libraryEmptiedOnPurpose"

    /// Called after a permanent delete: the library and the Trash both
    /// empty means the person emptied everything themselves.
    private func noteIfEmptiedOnPurpose() {
        guard presets.isEmpty, recentlyDeleted.isEmpty, deletedFolders.isEmpty else { return }
        UserDefaults.standard.set(true, forKey: Self.emptiedOnPurposeKey)
    }

    func reseedExamplePresets() {
        let defaults = UserDefaults.standard
        let groupSeedKey = "InputConfig.seededExampleGroups.v1"
        let isFirstGroupSeed = !defaults.bool(forKey: groupSeedKey)
        // Self-heal: the seed flag lives in UserDefaults while the folders live
        // in groups.json, so the two can fall out of sync (flag set, file
        // missing) and leave the app permanently folderless. Detect that by
        // actual state, not a one-shot flag: if the ship folders are gone but
        // built-in presets that belong in folders are still present, then
        // groups.json was lost, so recreate the ship folders. Step 3 below then
        // re-files the presets into them. A user who deleted every folder and
        // its built-in presets is left alone (nothing to re-file).
        let shipPresetsPresent = presets.contains {
            ExamplePresets.groupAssignments[$0.name] != nil
        }
        // Only when the folders file itself was lost: a user who deleted
        // every folder but kept a built-in (moved out of its folder) got all
        // the shipped folders back on the next launch.
        let needsGroupRepair = groups.isEmpty && shipPresetsPresent && groupsFileLost

        // Step 1: ensure the named ship groups exist on first launch (or on the
        // one-time repair). Re-seeding presets below adopts these group IDs.
        if isFirstGroupSeed || needsGroupRepair {
            var sortIndex = (groups.map(\.sortOrder).max().map { $0 + 1 }) ?? 0
            for groupName in ExamplePresets.groupOrder {
                if groups.contains(where: { $0.name == groupName }) {
                    // Already have a folder by this exact name; leave it alone.
                    continue
                }
                // Resolve the parent folder by name. groupOrder lists parents
                // before their children, so the parent is already in `groups`.
                let parentID: UUID? = ExamplePresets.groupParents[groupName]
                    .flatMap { parentName in groups.first(where: { $0.name == parentName })?.id }
                let group = PresetGroup(
                    name: groupName,
                    sortOrder: sortIndex,
                    color: ExamplePresets.groupDefaultColors[groupName],
                    parentID: parentID,
                    isBuiltIn: true
                )
                groups.append(group)
                sortIndex += 1
            }
            groups.sort { $0.sortOrder < $1.sortOrder }
            saveGroups()
            defaults.set(true, forKey: groupSeedKey)
        }

        // Step 1b: on initial install, backfill nil colors. On the
        // one-shot "v2" pass, OVERWRITE colors for built-in groups so
        // existing installs pick up the curated palette (orange / green
        // / red / teal). The version bump lets us re-curate the
        // defaults without trampling user customizations on every launch:
        // future launches see the v2 key set and only backfill nils
        // again. User-renamed groups are untouched because the lookup
        // matches by group NAME.
        let colorVersionKey = "InputConfig.appliedDefaultGroupColors.v2"
        let didApplyV2 = defaults.bool(forKey: colorVersionKey)
        var didColorBackfill = false
        for index in groups.indices {
            guard let defaultColor = ExamplePresets.groupDefaultColors[groups[index].name] else {
                continue
            }
            if !didApplyV2 {
                // First time on this version: apply the new curated tint
                // to every built-in group, overwriting whatever was there.
                if groups[index].color != defaultColor {
                    groups[index].color = defaultColor
                    didColorBackfill = true
                }
            }
            // No later backfill: a nil color is the person's own None,
            // which this turned back into the default tint at every launch.
        }
        if didColorBackfill { saveGroups() }
        if !didApplyV2 { defaults.set(true, forKey: colorVersionKey) }

        // One-shot: the shipped Anki preset carried three paragraphs of
        // notes and a paragraph-long slot tag in 1.4. Installs that still
        // have that exact text (never edited) get the short 1.5 version.
        let ankiTrimKey = "InputConfig.trimmedAnkiNotes.v1"
        if !defaults.bool(forKey: ankiTrimKey) {
            upgradePresets { p in
                guard p.name == "Anki", p.notes.hasPrefix("Anki from a controller.") else { return false }
                let fresh = ExamplePresets.anki
                p.notes = fresh.notes
                p.tag = fresh.tag
                if p.joysticks.count == 1 { p.joysticks[0].tag = fresh.joysticks[0].tag }
                return true
            }
            defaults.set(true, forKey: ankiTrimKey)
        }

        // Step 2: seed any missing example preset. Assign its group based on
        // ExamplePresets.groupAssignments + the current group list.
        let existingNames = Set(presets.map { $0.name })
        // Build name -> id map but tolerate duplicates (a user may have two
        // groups with the same name); keep the first occurrence.
        var groupIDsByName: [String: UUID] = [:]
        for group in groups where groupIDsByName[group.name] == nil {
            groupIDsByName[group.name] = group.id
        }

        // Seed the example presets exactly once per install, gated by a flag
        // like the group and color steps above. The previous unguarded version
        // deduped by user-editable display NAME, so renaming a built-in example
        // (or deleting one) made a fresh copy reappear on the next launch and
        // accumulate duplicates without bound.
        let exampleSeedKey = "InputConfig.seededExamples.v1"
        // Per-example seed ledger: every example NAME that has ever been
        // seeded on this install. Guarantees the two update-safety rules:
        //   1. A built-in preset the user modified, renamed, or deleted is
        //      NEVER re-added or replaced by any future app update.
        //   2. Brand-new examples shipped in an update still arrive, exactly
        //      once, because only never-ledgered names are seeded.
        let ledgerKey = "InputConfig.seededExampleNames.v1"
        var seededNames = Set(defaults.stringArray(forKey: ledgerKey) ?? [])
        // Only evaluate ExamplePresets.all (26 computed properties, each a JSON
        // decode) when it can actually matter: a fresh install (empty ledger)
        // or a new app build that may ship new examples. On an ordinary
        // same-build relaunch the ledger already contains every example, so the
        // seed loop below would skip every body anyway - gating here skips the
        // wasted 26-preset parse entirely. Step 3 self-heal below is untouched
        // and still runs every launch (it uses only the cheap static dict).
        let seedBuildKey = "InputConfig.lastExampleSeedBuild"
        // The build, plus the built-ins' own revision, so a built-in added
        // between builds (the Auto Clicker on build 30) still reaches an
        // existing library at its next launch.
        let currentBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
            + "|" + String(ExamplePresets.seedRevision)
        if seededNames.isEmpty || defaults.string(forKey: seedBuildKey) != currentBuild {
            if seededNames.isEmpty && defaults.bool(forKey: exampleSeedKey) {
                // Migration for installs that seeded before the ledger existed:
                // stamp every currently-shipped example as already seeded, so
                // nothing the user has since renamed or deleted comes back.
                seededNames = Set(ExamplePresets.all.map(\.name))
                defaults.set(Array(seededNames).sorted(), forKey: ledgerKey)
            }
            var ledgerDirty = false
            for example in ExamplePresets.all where !seededNames.contains(example.name) {
                if !existingNames.contains(example.name) {
                    var copy = example
                    if let groupName = ExamplePresets.groupAssignments[example.name],
                       let groupID = groupIDsByName[groupName] {
                        copy.groupID = groupID
                    }
                    ExamplePresets.fillShippedNotes(&copy)
                    ExamplePresets.fillShippedSections(&copy)
                    ExamplePresets.fillButtonFamily(&copy)
                    // Seeded with this version's rows: its updates are had.
                    BuiltInUpdate.markSeen(BuiltInUpdate.ids(for: copy.name), on: &copy)
                    savePreset(copy)
                }
                seededNames.insert(example.name)
                ledgerDirty = true
            }
            if ledgerDirty { defaults.set(Array(seededNames).sorted(), forKey: ledgerKey) }
            defaults.set(true, forKey: exampleSeedKey)
            defaults.set(currentBuild, forKey: seedBuildKey)
        }

        // One-shot, 1.6: Desktop Navigation's A clicks now, and Select All
        // moved to the right stick press (see `upgradeDesktopNavigation`).
        let desktopNavKey = "InputConfig.desktopNavigationAClicks.v1"
        if !defaults.bool(forKey: desktopNavKey) {
            upgradePresets { p in
                guard Self.upgradeDesktopNavigation(&p) else { return false }
                ActivityLog.shared.info("Presets", "Updated \(p.name) for 1.6: A now clicks, and Select All moved to the right stick press")
                return true
            }
            defaults.set(true, forKey: desktopNavKey)
        }

        // One-shot, 1.7: game presets stop recentering and hiding the
        // pointer (see `stopGameCursorGuards`).
        let cursorGuardsKey = "InputConfig.gameCursorGuards17.v1"
        if defaults.object(forKey: Self.first17LaunchKey) == nil {
            defaults.set(Date().timeIntervalSince1970, forKey: Self.first17LaunchKey)
        }
        if !defaults.bool(forKey: cursorGuardsKey) {
            upgradePresets { p in
                guard Self.stopGameCursorGuards(&p) else { return false }
                ActivityLog.shared.info("Presets", "Updated \(p.name) for 1.7: the pointer is no longer recentered or hidden; the game does both itself")
                return true
            }
            defaults.set(true, forKey: cursorGuardsKey)
        }

        // One-shot, 1.7: a built-in's notes still as an earlier version
        // wrote them take this version's (the Spoken Feedback notes sent
        // people to a Settings tab that does not exist). Notes the person
        // wrote, and row notes, are left alone.
        // v2: Tap the Mac's notes gained which MacBooks it works on.
        // v3 (1.9): Toggle Mode names the rows that vibrate, and Access
        // Controller's PS button is read; 1.7 and 1.8 libraries had v2 set.
        let notes17Key = "InputConfig.shippedNotes17.v3"
        if !defaults.bool(forKey: notes17Key) {
            upgradePresets { p in
                let name = p.name
                // Only the text this one-shot is for: a 1.5 note on a copy
                // whose rows were changed still describes that copy, and the
                // new text named buttons it does not have.
                // And only on the rows the text describes: a 1.6 Macros &
                // Turbo has neither X nor the sequence the 1.9 text names.
                guard ExamplePresets.groupAssignments[name] != nil, let current = ExamplePresets.presetNotes[name],
                      let example = ExamplePresets.byName[name],
                      Self.matchesShipped(p, example, builtInFolder: p.groupID, exact: true),
                      ExamplePresets.isSupersededNotes(p.notes, for: name),
                      p.notes.trimmingCharacters(in: .whitespacesAndNewlines) != current.trimmingCharacters(in: .whitespacesAndNewlines)
                else { return false }
                p.notes = current
                return true
            }
            defaults.set(true, forKey: notes17Key)
        }

        // One-shot, 1.6: the mouse side buttons' keys (see `upgradeSideButtonKeys`).
        let sideButtonsKey = "InputConfig.sideButtonBrackets.v1"
        if !defaults.bool(forKey: sideButtonsKey) {
            upgradePresets { p in
                guard Self.upgradeSideButtonKeys(&p) else { return false }
                ActivityLog.shared.info("Presets", "Updated \(p.name) for 1.6: the side buttons send Command [ and ] for Back and Forward")
                return true
            }
            defaults.set(true, forKey: sideButtonsKey)
        }

        // One-shot, 1.6: the side buttons block their own action (see
        // `blockSideButtons`).
        let sideBlockKey = "InputConfig.sideButtonBlock.v1"
        if !defaults.bool(forKey: sideBlockKey) {
            upgradePresets { p in
                guard Self.blockSideButtons(&p) else { return false }
                ActivityLog.shared.info("Presets", "Updated \(p.name) for 1.6: the side buttons no longer also do their own action")
                return true
            }
            defaults.set(true, forKey: sideBlockKey)
        }

        // One-shot, 1.6: the built-in row fixes (see `upgradeShippedRows16`).
        let rowFixesKey = "InputConfig.builtInRowFixes16.v1"
        if !defaults.bool(forKey: rowFixesKey) {
            upgradePresets { p in
                guard Self.upgradeShippedRows16(&p) else { return false }
                ActivityLog.shared.info("Presets", "Updated \(p.name) for 1.6: its rows match the 1.6 built-in (see What's New)")
                return true
            }
            defaults.set(true, forKey: rowFixesKey)
        }
        // A second pass for what was added since: Motion Cursor's scroll, and
        // 1.5 notes text on untouched built-ins (the 1.6 text replaces it).
        let rowFixes2Key = "InputConfig.builtInRowFixes16.v2"
        if !defaults.bool(forKey: rowFixes2Key) {
            upgradePresets { p in
                var changed = Self.upgradeShippedRows16(&p)
                if Self.refreshShippedNotes(&p) { changed = true }
                return changed
            }
            defaults.set(true, forKey: rowFixes2Key)
        }

        // One-shot, 1.6: the drive throttle was upside down on every
        // GameController pad in 1.5, and the way round it was Invert throttle.
        // With the sign fixed, that switch would turn driving backward again.
        let throttleKey = "InputConfig.driveThrottleSign16.v1"
        if !defaults.bool(forKey: throttleKey) {
            upgradePresets { p in
                guard Self.clearThrottleWorkaround(&p) else { return false }
                ActivityLog.shared.info("Presets", "Turned off Invert throttle in \(p.name): 1.6 fixed the direction it worked around")
                return true
            }
            defaults.set(true, forKey: throttleKey)
        }

        // One-shot, 1.6: installed copies of the presets written for one
        // controller family learn it, so the visualizer and editor name their
        // buttons that way. Only a copy with no family yet, and only by the
        // shipped name, so a renamed copy is left alone.
        let familiesKey = "InputConfig.presetButtonFamilies.v1"
        if !defaults.bool(forKey: familiesKey) {
            upgradePresets { ExamplePresets.fillButtonFamily(&$0) }
            defaults.set(true, forKey: familiesKey)
        }
        // The Steam Controller presets name their buttons as Steam
        // Controllers now, not as an Xbox pad; a copy still on the Xbox
        // names it was given before takes its own.
        let steamFamiliesKey = "InputConfig.presetButtonFamilies.v2"
        if !defaults.bool(forKey: steamFamiliesKey) {
            upgradePresets { p in
                guard p.buttonFamily == .xbox,
                      p.name == "Steam Controller" || p.name == "Steam Controller (2026)" else { return false }
                p.buttonFamily = ExamplePresets.buttonFamilies[p.name]
                return true
            }
            defaults.set(true, forKey: steamFamiliesKey)
        }
        // The Steam Controller presets read the Steam Controller by name
        // (on Auto-detect they read slot 0, any other pad connected) and
        // take their own section headings, and the touchpad and Access
        // Controller presets name their buttons the PlayStation way. Only
        // copies still on Auto-detect, with the standard headings, or with
        // no family yet.
        let steamTargetKey = "InputConfig.presetButtonFamilies.v3"
        if !defaults.bool(forKey: steamTargetKey) {
            upgradePresets { p in
                var changed = ExamplePresets.familiedIn16v3.contains(p.name)
                    && ExamplePresets.fillButtonFamily(&p)
                changed = ExamplePresets.fillSteamTarget(&p) || changed
                changed = ExamplePresets.refreshSteamSections(&p) || changed
                // The notes pass above could not match a Steam copy until
                // its target was set here.
                changed = Self.refreshShippedNotes(&p) || changed
                return changed
            }
            defaults.set(true, forKey: steamTargetKey)
        }

        // One-shot, 1.6: a Switch Pro Controller or Joy-Con pair now numbers
        // its face buttons by position (0 the bottom one), not by the letter
        // printed on them. Rows scanned from one of those pads before 1.6
        // recorded the letter's index, so they swap once to keep firing from
        // the same button. Only groups whose rows were scanned from a Switch
        // pad (their device fingerprint names one), and never a built-in,
        // which was always written by position.
        let nintendoKey = "InputConfig.nintendoFacePositions.v1"
        if !defaults.bool(forKey: nintendoKey) {
            let shipped = Set(ExamplePresets.byName.keys)
            upgradePresets { p in
                guard !shipped.contains(p.name), Self.swapNintendoFaceRows(&p) else { return false }
                ActivityLog.shared.info("Presets", "Kept \(p.name)'s Switch face buttons on the same buttons: 1.6 numbers them by position")
                return true
            }
            defaults.set(true, forKey: nintendoKey)
        }

        // One-shot, 1.6: the presets already here were made before 1.6, so
        // rows in them recorded on a Switch pad's face buttons or an 8BitDo
        // pad's back buttons are checked when that pad first connects (see
        // LegacyRowCheck). 1.5 wrote no fingerprint, so the one-shots on
        // either side of this only reach rows scanned in a 1.6 build.
        // One-shot, 1.6: row notes 1.5 wrote on untouched built-ins.
        // Again in 1.7, for the Touchpad Zones wording (zones became regions).
        let rowNotesKey = "InputConfig.builtInRowNotes17.v1"
        if !defaults.bool(forKey: rowNotesKey) {
            upgradePresets { p in
                let rows = Self.refreshShippedRowNotes(&p)
                let notes = Self.refreshShippedNotes(&p)
                let tags = Self.refreshShippedTags(&p)
                let sections = Self.renameShippedZonesSection(&p)
                return rows || notes || tags || sections
            }
            defaults.set(true, forKey: rowNotesKey)
        }
        // One-shot, 1.6: descriptions 1.5 shipped that 1.6 reworded.
        let tagsKey = "InputConfig.builtInTags16.v1"
        if !defaults.bool(forKey: tagsKey) {
            upgradePresets { Self.refreshShippedTags(&$0) }
            defaults.set(true, forKey: tagsKey)
        }
        if defaults.object(forKey: Self.first16LaunchKey) == nil { defaults.set(Date(), forKey: Self.first16LaunchKey) }
        let olderKey = "InputConfig.legacyRowCheck.v1"
        if !defaults.bool(forKey: olderKey) {
            Self.rememberOlderRows(presets)
            defaults.set(true, forKey: olderKey)
        }

        // One-shot, 1.6: an 8BitDo pad's back buttons now read as 16 and 17
        // (their own names); before, they were numbered as unknown extras at
        // 20 and 21. Rows scanned from an 8BitDo pad move with them.
        let eightBitDoKey = "InputConfig.eightBitDoBackButtons.v1"
        if !defaults.bool(forKey: eightBitDoKey) {
            upgradePresets { p in
                var changed = false
                for g in p.joysticks.indices {
                    let print = (p.joysticks[g].deviceFingerprint ?? "").lowercased()
                    guard print.hasPrefix("gc:"), print.contains("8bitdo") else { continue }
                    for r in p.joysticks[g].bindings.indices {
                        let input = p.joysticks[g].bindings[r].input
                        if input.type == .button, input.index == 20 || input.index == 21 {
                            p.joysticks[g].bindings[r].input.index = input.index - 4
                            changed = true
                        }
                    }
                }
                return changed
            }
            defaults.set(true, forKey: eightBitDoKey)
        }

        // One-shot, 1.6: Keyboard Deck was retired (Modifier Holds and the Mac
        // keyboard rows any preset can take cover it). A copy still exactly as
        // 1.5 shipped it moves to the Trash, where it can be put back.
        // Rows are compared in full, every fine-tune included. Ignored: every
        // id at any depth (each row and each output carries a random one), and
        // the row's note and section, since other one-shots fill those. A
        // renamed copy, or one with any row changed, added or removed, is the
        // user's and stays.
        let keyboardDeckKey = "InputConfig.retiredKeyboardDeck.v1"
        if !defaults.bool(forKey: keyboardDeckKey) {
            let builtInFolder = groupIDsByName[ExamplePresets.GroupName.desktop]
            for p in presets where Self.isUntouchedKeyboardDeck(p, builtInFolder: builtInFolder) {
                // The preset in use (the one the global toggle starts) stays.
                if p.id == lastActivatedPresetId {
                    ActivityLog.shared.info("Presets", "Keyboard Deck is retired in 1.6 but kept, since it is the preset you use")
                    continue
                }
                deletePreset(p)
                ActivityLog.shared.info("Presets", "Keyboard Deck is retired in 1.6 and moved to the Trash, where it can be put back")
            }
            defaults.set(true, forKey: keyboardDeckKey)
        }

        // One-shot, 1.9: Tap the Mac leaves the built-in presets, since macOS
        // 27's sandbox cannot switch the motion sensor on. As Keyboard Deck
        // above: a copy still as shipped goes to the Trash, where it can be
        // put back; the preset in use, and anyone's own, stays.
        let tapTheMacKey = "InputConfig.retiredTapTheMac.v1"
        if !defaults.bool(forKey: tapTheMacKey) {
            for p in presets where Self.isUntouchedTapTheMac(p) {
                if p.id == lastActivatedPresetId {
                    ActivityLog.shared.info("Presets", "Tap the Mac is retired in 1.9 but kept, since it is the preset you use")
                    continue
                }
                deletePreset(p)
                ActivityLog.shared.info("Presets", "Tap the Mac is retired in 1.9 and moved to the Trash, where it can be put back")
            }
            defaults.set(true, forKey: tapTheMacKey)
        }

        // One-shot: shipped presets used to arrive with no notes and no row
        // notes, so the layout had to be worked out from the key codes. Fill
        // in the shipped text wherever an installed copy still has none;
        // anything the user wrote stays. Keyed by name, so a renamed preset
        // is left alone too.
        let notesKey = "InputConfig.shippedNotesFilled.v1"
        if !defaults.bool(forKey: notesKey) {
            // Two shipped layouts were wrong and are replaced outright when
            // the installed copy still carries the wrong rows: Media
            // Controller sent key codes that no key has (nothing happened),
            // and Web Browsing sent Command comma and Command period where
            // the bracket keys were meant. Edited copies do not match and
            // are left alone.
            upgradePresets { p in
                let codes = Set(p.joysticks.flatMap { $0.bindings.flatMap { $0.outputs.compactMap(\.keyCode) } })
                let fresh: Preset?
                if p.name == "Media Controller", !codes.isDisjoint(with: [232, 233, 234, 235, 237, 238, 128, 129, 130, 131]) {
                    fresh = ExamplePresets.all.first { $0.name == "Media Controller" }
                } else if p.name == "Web Browsing", codes.contains(54) || codes.contains(55) {
                    fresh = ExamplePresets.all.first { $0.name == "Web Browsing" }
                } else {
                    fresh = nil
                }
                guard let fresh else { return false }
                p.joysticks = fresh.joysticks
                p.tag = fresh.tag
                return true
            }
            upgradePresets { p in
                ExamplePresets.groupAssignments[p.name] != nil && ExamplePresets.fillShippedNotes(&p)
            }
            defaults.set(true, forKey: notesKey)
        }

        // One-shot: Anki's builder wrote a one-line note, so the full notes
        // never filled in. A copy still holding that exact line gets them.
        let ankiNotesKey = "InputConfig.ankiShippedNotes.v1"
        if !defaults.bool(forKey: ankiNotesKey) {
            upgradePresets { p in p.name == "Anki" && ExamplePresets.fillShippedNotes(&p) }
            defaults.set(true, forKey: ankiNotesKey)
        }

        // One-shot: shipped presets get their rows under section headings
        // (Left stick, Buttons, D-pad...) now that the editor has sections.
        // Only copies with no sections at all are touched, so anything the
        // user organized themselves stays as they left it.
        let sectionsKey = "InputConfig.shippedSectionsFilled.v1"
        if !defaults.bool(forKey: sectionsKey) {
            upgradePresets { p in
                ExamplePresets.groupAssignments[p.name] != nil && ExamplePresets.fillShippedSections(&p)
            }
            defaults.set(true, forKey: sectionsKey)
        }

        // One-shot: regions used to be one app-wide list per kind. Each
        // preset now carries its own, so hand every region a preset refers
        // to over to that preset. A region no preset refers to is left in
        // the old list, unused.
        let regionsKey = "InputConfig.regionsPerPreset.v1"
        if !defaults.bool(forKey: regionsKey) {
            let legacyTouchpad = TouchpadService.legacyAppWideRegions()
            let legacyCursor = CursorRegionService.legacyAppWideRegions()
            let legacyStick = StickRegionService.legacyAppWideRegions()
            upgradePresets { p in
                let refs = p.referencedRegionIDs
                var changed = false
                for r in legacyTouchpad where refs.touchpad.contains(r.id)
                    && !p.touchpadRegions.contains(where: { $0.id == r.id }) {
                    p.touchpadRegions.append(r); changed = true
                }
                for r in legacyCursor where refs.cursor.contains(r.id)
                    && !p.cursorRegions.contains(where: { $0.id == r.id }) {
                    p.cursorRegions.append(r); changed = true
                }
                for (stick, list) in legacyStick {
                    for r in list where refs.stick.contains(r.id)
                        && !(p.stickRegions["\(stick)"] ?? []).contains(where: { $0.id == r.id }) {
                        p.stickRegions["\(stick)", default: []].append(r); changed = true
                    }
                }
                return changed
            }
            defaults.set(true, forKey: regionsKey)
        }

        // Step 3 (self-heal): make sure every built-in example preset that
        // belongs in a ship folder is actually in it. This only fixes presets
        // that are currently unassigned or point at a group that no longer
        // exists (a dangling id left over when groups.json was lost and
        // rebuilt with fresh ids). A preset the user moved into a different,
        // still-valid folder is left exactly where they put it.
        let validGroupIDs = Set(groups.map { $0.id })
        upgradePresets { p in
            guard let groupName = ExamplePresets.groupAssignments[p.name],
                  let groupID = groupIDsByName[groupName] else { return false }
            // Only a dangling folder id. No folder at all is the user's
            // choice (Remove from Group), which this used to undo on every
            // launch.
            guard let current = p.groupID, !validGroupIDs.contains(current) else { return false }
            p.groupID = groupID
            return true
        }
    }

    /// A one-shot pass over every preset: `upgrade` returns true for one it
    /// changed, and that one is rewritten on disk. The list is published
    /// once at the end; each element write used to publish the whole list,
    /// and everything listening (the hotkeys, Siri) ran once per preset.
    private func upgradePresets(_ upgrade: (inout Preset) -> Bool) {
        var list = presets
        var changed = false
        for i in list.indices where upgrade(&list[i]) {
            savePresetToDisk(list[i])
            changed = true
        }
        if changed { presets = list }
    }

    // MARK: - Saving

    /// Block until every queued preset write and delete has run. For quit.
    /// `retryFailed` also gives each failed write one more try now; off
    /// for Put Back, which only needs the queued trash move finished and
    /// should not stall the main thread on a disk that keeps refusing.
    /// Files still unwritten after their retries (a full disk), for Quit.
    static var unwrittenCount: Int {
        failedLock.lock(); defer { failedLock.unlock() }
        return failedWrites.count
    }

    static func flushPendingWrites(retryFailed: Bool = true) {
        ioQueue.sync {}
        guard retryFailed else { return }
        // A write still waiting for its 30 second retry would be lost with
        // the quit; one more try now, under the lock the retry holds.
        failedLock.lock()
        defer { failedLock.unlock() }
        for (url, entry) in failedWrites where (try? entry.data.write(to: url, options: .atomic)) != nil {
            failedWrites[url] = nil
        }
    }

    /// Save to disk only (no array update)
    /// Shared serial queue for all disk I/O so JSON encoding and file
    /// writes never block the main thread. Saving a preset with many
    /// bindings can otherwise take 100-200 ms on the main run loop,
    /// which the user feels as a freeze when clicking Save.
    nonisolated private static let ioQueue = DispatchQueue(label: "com.inputconfig.preset-io",
                                                qos: .utility)

    /// Per-preset write generation, used to coalesce a burst of superseded
    /// saves (e.g. a live ColorPicker drag firing the binding setter dozens of
    /// times/sec) down to the final write. Incremented on the MainActor in
    /// savePreset, read on ioQueue; guarded by writeGenLock. The snapshot step
    /// and the synchronous in-memory update are unaffected, so version history
    /// and UI stay identical, only redundant intermediate encode+writes drop.
    // nonisolated(unsafe): the class is @MainActor but these are touched from
    // the background ioQueue too; writeGenLock serializes all access, so the
    // manual synchronization is sound and we opt out of actor/Sendable checks.
    nonisolated(unsafe) private var writeGeneration: [UUID: Int] = [:]
    private let writeGenLock = NSLock()

    /// When each preset last had a save that could keep a version (one
    /// that is not words only), so a stream of saves is told apart from
    /// separate edits. Main actor only, like the store.
    private var lastStructuralSave: [UUID: Date] = [:]

    /// Whether a save follows a pause: no save of this kind for the preset
    /// in the last three seconds, or none yet since launch.
    nonisolated static func isQuietSave(last: Date?, now: Date) -> Bool {
        last.map { now.timeIntervalSince($0) >= 3 } ?? true
    }

    /// Whether a save keeps the file it replaces as a version. The newest
    /// kept version must be three seconds old, and the save must follow a
    /// pause: half a minute of dragging the light bar color used to keep
    /// one version every three seconds and push all ten real earlier ones
    /// out. A stream that never pauses still gets one every five minutes.
    nonisolated static func keepsVersion(forced: Bool, newestVersionAge: TimeInterval, quiet: Bool) -> Bool {
        forced || (newestVersionAge >= 3.0 && (quiet || newestVersionAge >= 300))
    }

    /// Rewrite a preset's file without it counting as an edit: reorders
    /// and upgrade migrations keep the preset's modified date, so they do
    /// not float to the top of "recently edited" or win a duplicate check.
    private func savePresetToDisk(_ preset: Preset) {
        let fileURL = presetsDirectory.appendingPathComponent(preset.filename)
        writeGenLock.lock()
        let myGen = (writeGeneration[preset.id] ?? 0) + 1
        writeGeneration[preset.id] = myGen
        writeGenLock.unlock()
        Self.ioQueue.async {
            self.writeGenLock.lock()
            let isLatest = self.writeGeneration[preset.id] == myGen
            self.writeGenLock.unlock()
            guard isLatest else { return }
            Self.write(try? JSONEncoder().encode(preset), to: fileURL, what: "\u{201C}\(preset.name)\u{201D}")
        }
    }

    /// Posted after every preset save, carrying the saved preset. MappingEngine
    /// listens so an edit to the RUNNING preset takes effect immediately.
    static let presetSavedNotification = Notification.Name("InputConfig.PresetSaved")

    /// `skipSnapshot`: the file on disk is already this preset (Put Back
    /// just restored it), so keeping it as a version would push a real
    /// earlier one out of the history.
    /// `keepDate`: a write that is not an edit (the tour putting a slot
    /// type back) keeps the preset's date, so it does not float to the top
    /// of Recently Edited.
    func savePreset(_ preset: Preset, forceSnapshot: Bool = false, skipSnapshot: Bool = false, keepDate: Bool = false) {
        var mutable = preset
        if !keepDate { mutable.modifiedAt = Date() }
        // A preset that has never been placed (freshly seeded example, or one
        // the user just created) goes to the end of its own container. Without
        // this, new presets keep a nil sortOrder and fall back to
        // newest-modified-first, which is the unstable ordering this replaced.
        if mutable.sortOrder == nil {
            let home = container(of: mutable.groupID)
            let folders = Set(groups.map(\.id))
            let siblings = presets.filter {
                $0.id != mutable.id && $0.groupID.flatMap({ folders.contains($0) ? $0 : nil }) == home
            }
            mutable.sortOrder = (siblings.compactMap(\.sortOrder).max()).map { $0 + 1 } ?? siblings.count
        }
        // The engine holds a snapshot taken at start(), so without this an edit
        // to the active preset did nothing until the preset was restarted or
        // the app quit: deleted bindings kept firing and new ones stayed dead.
        defer {
            NotificationCenter.default.post(
                name: Self.presetSavedNotification, object: nil,
                userInfo: ["preset": mutable])
        }
        // The store owns which preset is running: the editor's copy carries
        // the flag from when the sheet opened, and a Save after a stop or a
        // switch marked a preset running that was not (or the reverse).
        let prior = presets.first(where: { $0.id == mutable.id })
        if prior != nil { mutable.isActive = mutable.id == activePresetId }
        // A save that changes only words (notes, name, tag) takes no
        // snapshot: the notes field saves on every keystroke, and ten slow
        // keystrokes pushed every real earlier version out of the history.
        let wordsOnly: Bool = {
            guard var before = prior else { return false }
            before.notes = mutable.notes
            before.name = mutable.name
            before.tag = mutable.tag
            before.modifiedAt = mutable.modifiedAt
            before.isActive = mutable.isActive
            before.sortOrder = mutable.sortOrder
            return before == mutable
        }()
        // Read and stamped here on main; the block below only gets the
        // answer. A Put Back (skipSnapshot) is not an edit and leaves the
        // stamp alone.
        var quiet = true
        if !skipSnapshot, !wordsOnly {
            let now = Date()
            quiet = Self.isQuietSave(last: lastStructuralSave[mutable.id], now: now)
            lastStructuralSave[mutable.id] = now
        }
        let followsPause = quiet
        let fileURL = presetsDirectory.appendingPathComponent(mutable.filename)

        // Snapshot the prior contents (if any) before overwriting, so the
        // user can revert. Capture mutates only the prior file, not the new
        // one - so this runs before the encode of the new state.
        let priorFile = fileURL
        let snapshotDir = versionsDirectory.appendingPathComponent(mutable.id.uuidString)

        // Bump this preset's write generation now (on the MainActor). A later
        // savePreset for the same id enqueued while this one waits will raise
        // the generation, so the stale block below skips its encode+write.
        writeGenLock.lock()
        let myGen = (writeGeneration[mutable.id] ?? 0) + 1
        writeGeneration[mutable.id] = myGen
        writeGenLock.unlock()

        // Update the in-memory model immediately so the UI stays in sync,
        // but push the encode + write to a background queue so the Save
        // button feels instant.
        Self.ioQueue.async {
            // 1. Snapshot the prior file content alongside its modification
            //    timestamp (used as the snapshot filename). Throttled: typing a
            //    preset name calls savePreset on every keystroke, which used to
            //    spam the version history with partial-typing states and evict
            //    meaningful older versions (the prune keeps only the most recent
            //    10). Skip the snapshot when the newest existing snapshot is only
            //    seconds old, so an editing burst leaves at most one checkpoint.
            //    The new state itself is always written below, so no edit is lost.
            // Words only (a note or a name being typed) never snapshots, so
            // it reads no prior file and lists no folder: every keystroke
            // on the page did both before deciding not to.
            if !skipSnapshot, forceSnapshot || !wordsOnly, let priorData = try? Data(contentsOf: priorFile) {
                let newestSnapshotAge: TimeInterval = {
                    guard let existing = try? FileManager.default.contentsOfDirectory(
                        at: snapshotDir, includingPropertiesForKeys: [.contentModificationDateKey]),
                        !existing.isEmpty else { return .greatestFiniteMagnitude }
                    let newest = existing.compactMap {
                        try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    }.max() ?? .distantPast
                    return Date().timeIntervalSince(newest)
                }()
                if Self.keepsVersion(forced: forceSnapshot, newestVersionAge: newestSnapshotAge, quiet: followsPause) {
                    try? FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
                    // Milliseconds: two forced snapshots in one second
                    // used to share a name, and the second replaced the first.
                    let snapName = "\(Int(Date().timeIntervalSince1970 * 1000)).json"
                    let snapURL = snapshotDir.appendingPathComponent(snapName)
                    try? priorData.write(to: snapURL, options: .atomic)
                    // The preset page's Previous versions list reloads, so
                    // the version just saved is there to revert to at once.
                    let id = mutable.id
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Self.versionsChangedNotification, object: id)
                    }
                    // Prune to the most recent 10 snapshots.
                    if let existing = try? FileManager.default.contentsOfDirectory(at: snapshotDir,
                                                                                   includingPropertiesForKeys: [.contentModificationDateKey]) {
                        let sorted = existing.sorted {
                            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
                                ?? .distantPast >
                            (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
                                ?? .distantPast
                        }
                        for url in sorted.dropFirst(10) {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                }
            }

            // 2. Write the new state, unless a newer save for this preset was
            //    enqueued while this one waited (color-drag burst): the final
            //    generation still writes, intermediate ones nobody reads drop.
            self.writeGenLock.lock()
            let isLatest = self.writeGeneration[mutable.id] == myGen
            self.writeGenLock.unlock()
            guard isLatest else { return }
            Self.write(try? JSONEncoder().encode(mutable), to: fileURL, what: "\u{201C}\(mutable.name)\u{201D}")
        }

        if let index = presets.firstIndex(where: { $0.id == mutable.id }) {
            presets[index] = mutable
        } else {
            presets.insert(mutable, at: 0)
        }
    }

    // MARK: - Version history

    /// Posted (object: the preset's UUID) after a new version is kept.
    nonisolated static let versionsChangedNotification = Notification.Name("InputConfig.presetVersionsChanged")

    /// Directory holding per-preset snapshots: `versions/<presetID>/<unix>.json`.
    private lazy var versionsDirectory: URL = {
        let dir = presetsDirectory.deletingLastPathComponent().appendingPathComponent("versions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// One historical snapshot of a preset: its file, its file modification
    /// date and how many bindings it holds, which is all the list shows.
    /// The content is read again from the file on Revert; every decoded
    /// snapshot of every preset visited was kept for the app's life.
    /// Equatable, so the page's list is written only when it changed.
    struct PresetVersion: Identifiable, Equatable {
        var id: URL { fileURL }
        let fileURL: URL
        let savedAt: Date
        let bindingCount: Int
    }

    /// List the most-recent-first snapshots of a preset's file, newest first.
    /// Snapshots already decoded, by file. A snapshot never changes once
    /// written (a prune removes it), so a file seen before with the same
    /// modification date is handed back as it was: the preset page asked
    /// for the list on every switch and decoded every snapshot again.
    /// Only files that decode are listed, as before.
    private var decodedVersions: [URL: PresetVersion] = [:]

    func versions(for preset: Preset) -> [PresetVersion] {
        versions(forID: preset.id)
    }

    /// The same, by the preset's id, which is all the list is keyed on.
    func versions(forID id: UUID) -> [PresetVersion] {
        let dir = versionsDirectory.appendingPathComponent(id.uuidString)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        var out: [PresetVersion] = []
        var seen: Set<URL> = []
        for url in files {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            seen.insert(url)
            if let cached = decodedVersions[url], cached.savedAt == date {
                out.append(cached)
                continue
            }
            // The row count alone: the whole preset is read on Revert.
            guard let data = try? Data(contentsOf: url),
                  let rows = Self.versionRowCount(in: data) else { continue }
            let version = PresetVersion(fileURL: url, savedAt: date, bindingCount: rows)
            decodedVersions[url] = version
            out.append(version)
        }
        // Pruned or reverted snapshots of this preset leave the cache.
        for url in decodedVersions.keys where url.deletingLastPathComponent() == dir && !seen.contains(url) {
            decodedVersions[url] = nil
        }
        return out.sorted { $0.savedAt > $1.savedAt }
    }

    /// How many rows a kept version holds, nil when the file is not a
    /// preset. The list decoded every kept version in full on the first
    /// visit to a preset (every row, zone and watch of up to ten files,
    /// inside the switch) only to count the rows.
    static func versionRowCount(in data: Data) -> Int? {
        guard !JSONValue.nestsTooDeep(data) else { return nil }
        return (try? JSONDecoder().decode(VersionRows.self, from: data))?.count
    }

    /// A snapshot file's content, nil when it does not read.
    private static func decodeVersion(at url: URL) -> Preset? {
        guard let data = try? Data(contentsOf: url), !JSONValue.nestsTooDeep(data) else { return nil }
        return try? JSONDecoder().decode(Preset.self, from: data)
    }

    /// Restore a snapshot: write its content over the current preset file
    /// and swap the in-memory model. The current state of the preset is
    /// itself snapshotted first (via the usual savePreset path) so a revert
    /// is reversible. We preserve the existing preset's UUID / filename so
    /// the sidebar selection and on-disk identity stay stable.
    /// A copy from before 1.5 (in the Trash, or an old version) refers to
    /// the app-wide zones of that time, handed to the presets of the day
    /// by a one-shot it missed.
    private static func adoptOldRegions(_ preset: inout Preset) {
        _ = preset.adoptLegacyRegions(touchpad: TouchpadService.legacyAppWideRegions(),
                                      cursor: CursorRegionService.legacyAppWideRegions(),
                                      stick: StickRegionService.legacyAppWideRegions())
    }

    func revertPreset(_ preset: Preset, to version: PresetVersion) {
        // The snapshot as the list read it. One pruned since the list was
        // read (the oldest, right after a save) is gone: the list is read
        // again so its row goes too.
        guard let snapshot = Self.decodeVersion(at: version.fileURL) else {
            NotificationCenter.default.post(name: Self.versionsChangedNotification, object: preset.id)
            // Not silent: the row goes from the list, and a beep says nothing
            // changed. A spoken line waits for a translated string.
            NSSound.beep()
            ActivityLog.shared.warning("Presets", "Revert of \(preset.name): the version was pruned, nothing changed")
            return
        }
        // Restore the FULL snapshot (light, notes, automation, cursor flags,
        // every field) instead of a lossy memberwise init, keeping the live
        // preset's identity so it stays the same sidebar entry.
        var restored = snapshot
        Self.adoptOldRegions(&restored)
        // Before 1.6 only: format 3 changed nothing those upgrades fix.
        let old = snapshot.writtenByFormatVersion < 2
        restored.filename = preset.filename
        restored.isActive = preset.isActive
        // savePreset will set modifiedAt; preserve createdAt from the live
        // preset since the snapshot represented an older save.
        restored.createdAt = preset.createdAt
        // A revert changes what the preset does, never where it sits in the
        // sidebar: the old version's folder and place came back with it.
        restored.groupID = preset.groupID
        restored.sortOrder = preset.sortOrder
        // Reassign the live UUID via Codable round-trip (struct is value
        // type, so we serialize+rewrite to put the original id back).
        if let data = try? JSONEncoder().encode(restored),
           var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            dict["id"] = preset.id.uuidString
            if let patched = try? JSONSerialization.data(withJSONObject: dict),
               var final = try? JSONDecoder().decode(Preset.self, from: patched) {
                // A version saved before 1.6 gets the same upgrades the
                // preset got, under the live id the row check keys on.
                if old { final = upgradedFromBefore16(final) }
                if Self.isBefore17(version.savedAt) { _ = Self.stopGameCursorGuards(&final) }
                // A shortcut another preset took since that version stays
                // with that one.
                clearConflictingHotKey(&final)
                savePreset(final, forceSnapshot: true)
                return
            }
        }
        // Fallback: save with whatever the snapshot's id was (which will
        // appear as a "new" preset in the sidebar).
        if old { restored = upgradedFromBefore16(restored) }
        // A version saved before 1.7 still recentered and hid the pointer.
        if Self.isBefore17(version.savedAt) { _ = Self.stopGameCursorGuards(&restored) }
        clearConflictingHotKey(&restored)
        savePreset(restored, forceSnapshot: true)
    }

    /// Public URL of the preset's JSON file on disk. Used by the "Open in
    /// Finder" action in PresetDetailView.
    func fileURL(for preset: Preset) -> URL {
        presetsDirectory.appendingPathComponent(preset.filename)
    }

    // MARK: - CRUD

    func createPreset() -> Preset {
        var preset = Preset(name: String(localized: "New Preset").withoutRTLMark, joysticks: [JoystickMapping(tag: "")])
        // The newest preset goes to the top of My Presets, where the New
        // Preset button is, so it is never hidden below the built-ins.
        let minOrder = presets(in: nil).compactMap(\.sortOrder).min() ?? 1
        preset.sortOrder = max(Preset.sortOrderRange.lowerBound, minOrder - 1)
        savePreset(preset)
        return preset
    }

    /// Soft-deleted preset waiting to be either restored via undo or
    /// expired out of the buffer. The full Preset value is preserved so
    /// restore is a pure value-copy + rewrite of the JSON file.
    struct DeletedPreset: Identifiable {
        let id = UUID()
        let preset: Preset
        let deletedAt: Date
    }

    /// Everything the user has deleted, newest first. Persisted to disk
    /// under `trash/` so deletions survive launches. No TTL - entries stay
    /// until the user restores them or empties the trash explicitly.
    @Published var recentlyDeleted: [DeletedPreset] = []

    /// On-disk directory where deleted presets are parked. Sibling of
    /// `presets/` so the user can find both in the same Application
    /// Support folder.
    private lazy var trashDirectory: URL = {
        let dir = presetsDirectory.deletingLastPathComponent()
            .appendingPathComponent("trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func deletePreset(_ preset: Preset) {
        if preset.id == activePresetId {
            deactivateAll()
        }
        // Its star stays while it is in the Trash, so Put Back brings it
        // back starred (as a folder's presets always were); it goes on a
        // permanent delete. With no starred preset left in the library the
        // filter turns off, or it stayed on unseen and flipped the sidebar.
        if !presets.contains(where: { $0.id != preset.id && favoriteIDs.contains($0.id) }) { showFavoritesOnly = false }
        // Never stored as running: put back, it came back marked active with
        // nothing running, and its Deactivate stopped the preset that was.
        var preset = preset
        preset.isActive = false
        presets.removeAll { $0.id == preset.id }

        // Move the on-disk file from presets/ to trash/ instead of
        // deleting it. Restoring is then a simple move-back operation.
        // On the save queue, after any write still waiting for this preset
        // (which the generation bump turns into a no-op): moving first let a
        // queued write recreate the file, and the deleted preset came back.
        let source = presetsDirectory.appendingPathComponent(preset.filename)
        let dest = trashDirectory.appendingPathComponent(preset.filename)
        cancelPendingWrites(for: preset.id, file: source)
        let id = preset.id
        movingToTrash[id] = preset
        Self.ioQueue.async {
            // If the destination already exists (re-deleted preset), remove
            // the old copy first so the move can succeed.
            try? FileManager.default.removeItem(at: dest)
            // The preset as it is now, not the file on disk: the newest
            // write was just called off, so the file could be an older save,
            // and Put Back after a relaunch returned that.
            let inTrash: Bool
            if let data = try? JSONEncoder().encode(preset), (try? data.write(to: dest, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: source)
                inTrash = true
            } else {
                inTrash = (try? FileManager.default.moveItem(at: source, to: dest)) != nil
            }
            // Neither made it: the preset stays in the library rather than
            // showing in the Trash with nothing to put back.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.trashWriteFinished(id, landed: inTrash) } }
            guard inTrash else { return }
            // The deletion date, which Recently Deleted reads back at launch.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
        }

        recentlyDeleted.insert(DeletedPreset(preset: preset, deletedAt: Date()), at: 0)
        pruneTrash()
    }

    /// Presets on their way into the Trash, by id, until the trash copy is
    /// written: one whose copy could not be written goes back from here.
    private var movingToTrash: [UUID: Preset] = [:]

    /// The trash copy could not be written: the preset goes back where it
    /// was, and its file is written again in case the move took it.
    private func trashWriteFinished(_ id: UUID, landed: Bool) {
        guard let preset = movingToTrash.removeValue(forKey: id), !landed else { return }
        recentlyDeleted.removeAll { $0.preset.id == id }
        guard !presets.contains(where: { $0.id == id }) else { return }
        ActivityLog.shared.error("Presets", "Could not move \u{201C}\(preset.name)\u{201D} to the Trash: the trash copy could not be written, so it was not deleted")
        presets = Self.inDisplayOrder(presets + [preset])
        savePresetToDisk(preset)
    }

    /// Cap on how many deleted presets stay in Recently Deleted. Older entries
    /// are pruned (and their on-disk trash file removed) so heavy create/delete
    /// or import churn can't grow the trash folder or this @Published list
    /// without bound. Mirrors the 10-snapshot cap on per-preset version history.
    private static let trashCap = 60

    /// A failed write still waiting to land at this file is called off: a
    /// Trash entry deleted for good came back when its retry landed.
    nonisolated static func dropFailedWrite(at url: URL) {
        failedLock.lock()
        failedWrites[url] = nil
        failedLock.unlock()
    }

    private func pruneTrash() {
        guard recentlyDeleted.count > Self.trashCap else { return }
        // recentlyDeleted is newest-first, so the overflow to drop is the tail.
        // A preset that is live again, or still inside a trashed folder,
        // keeps its version history.
        let kept = Set(presets.map(\.id)).union(deletedFolders.flatMap { $0.presets.map(\.id) })
        let dropped = recentlyDeleted[Self.trashCap...].map(\.preset.name)
        ActivityLog.shared.info("Presets", "The Trash keeps the last \(Self.trashCap) presets; deleted for good: " + dropped.joined(separator: ", "))
        for entry in recentlyDeleted[Self.trashCap...] {
            let file = trashDirectory.appendingPathComponent(entry.preset.filename)
            Self.dropFailedWrite(at: file)
            let id = entry.preset.id
            let keepVersions = kept.contains(id)
            Self.ioQueue.async {
                try? FileManager.default.removeItem(at: file)
                if !keepVersions { self.removeVersions(of: id) }
            }
        }
        forgetStars(recentlyDeleted[Self.trashCap...].map(\.preset.id))
        recentlyDeleted.removeLast(recentlyDeleted.count - Self.trashCap)
        pruneDefaultsRecords()
    }

    /// Permanent delete: skip the trash + Recently Deleted buffer.
    /// Used when the user cancels out of the editor on a newly created
    /// draft - we don't want a string of empty "New Preset" drafts
    /// piling up in the undo history just because the user clicked
    /// "New" and then changed their mind.
    func hardDeletePreset(_ preset: Preset) {
        if preset.id == activePresetId {
            deactivateAll()
        }
        presets.removeAll { $0.id == preset.id }
        let source = presetsDirectory.appendingPathComponent(preset.filename)
        cancelPendingWrites(for: preset.id, file: source)
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: source)
            self.removeVersions(of: preset.id)
        }
        pruneDefaultsRecords()
    }

    /// Make any write still queued for this preset skip itself.
    /// `file`: the preset's file, whose failed write (kept for a retry) is
    /// dropped too, or the retry wrote a deleted preset back.
    private func cancelPendingWrites(for id: UUID, file: URL? = nil) {
        writeGenLock.lock()
        writeGeneration[id, default: 0] += 1
        writeGenLock.unlock()
        if let file {
            Self.failedLock.lock(); Self.failedWrites[file] = nil; Self.failedLock.unlock()
        }
    }

    /// A permanently deleted preset's version history goes with it.
    nonisolated private func removeVersions(of id: UUID) {
        let dir = presetsDirectory.deletingLastPathComponent()
            .appendingPathComponent("versions", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Re-create a previously-deleted preset. Moves the JSON back from
    /// trash/ to presets/ and drops the entry from `recentlyDeleted`.
    @discardableResult
    func restoreDeleted(_ entry: DeletedPreset) -> Bool {
        guard recentlyDeleted.contains(where: { $0.id == entry.id }) else { return false }
        recentlyDeleted.removeAll { $0.id == entry.id }
        // A queued move into the trash finishes first, or putting a preset
        // back right after deleting it found no trash file yet and the late
        // move then took the restored file away again.
        Self.flushPendingWrites(retryFailed: false)
        // Already live again (a backup restore brought it back): leave the
        // live one alone rather than overwrite it with the trash copy.
        if presets.contains(where: { $0.id == entry.preset.id }) {
            try? FileManager.default.removeItem(at: trashDirectory.appendingPathComponent(entry.preset.filename))
            return true
        }

        let trashed = trashDirectory.appendingPathComponent(entry.preset.filename)
        let restored = presetsDirectory.appendingPathComponent(entry.preset.filename)
        // A retry still owed for a backup's trash file would bring it back.
        Self.dropFailedWrite(at: trashed)
        if FileManager.default.fileExists(atPath: trashed.path) {
            try? FileManager.default.removeItem(at: restored)
            try? FileManager.default.moveItem(at: trashed, to: restored)
        }

        // savePreset re-inserts into in-memory `presets` (no-op file
        // write is fine - the file already exists at the target). A shortcut
        // another preset took meanwhile goes to that one.
        var back = entry.preset
        // Its folder deleted since: it goes to My Presets, where it is shown,
        // rather than keeping an id no folder has (Move Up and Down and the
        // next selection after a delete looked in that missing folder).
        if let folder = back.groupID, !groups.contains(where: { $0.id == folder }) { back.groupID = nil }
        if takeDeletedBefore16(entry.deletedAt, id: back.id) { back = upgradedFromBefore16(back) }
        // Deleted before 1.7 ran, it missed the one-shot cursor change.
        if takeDeletedBefore17(entry.deletedAt, id: back.id) { _ = Self.stopGameCursorGuards(&back) }
        Self.adoptOldRegions(&back)
        back.isActive = false
        clearConflictingHotKey(&back)
        // The file just moved back is this preset: kept as a version, it
        // pushed a real earlier one out of the history.
        savePreset(back, skipSnapshot: true)
        return true
    }

    /// Permanently delete a single trash entry. Removes the on-disk file
    /// and the in-memory record. Use sparingly - the user can no longer
    /// restore after this.
    func permanentlyDelete(_ entry: DeletedPreset) {
        recentlyDeleted.removeAll { $0.id == entry.id }
        forgetStars([entry.preset.id])
        let url = trashDirectory.appendingPathComponent(entry.preset.filename)
        Self.dropFailedWrite(at: url)
        let id = entry.preset.id
        // The same preset can be live again (a backup restore); its version
        // history is then the live preset's and stays.
        let live = presets.contains { $0.id == id }
            || deletedFolders.contains { $0.presets.contains { $0.id == id } }
        Self.ioQueue.async {
            try? FileManager.default.removeItem(at: url)
            if !live { self.removeVersions(of: id) }
        }
        pruneDefaultsRecords()
        noteIfEmptiedOnPurpose()
    }

    /// Permanently delete everything in the trash. The on-disk trash
    /// folder is wiped along with the in-memory list.
    func emptyTrash() {
        // Queued moves into the trash finish first, or a file still on its
        // way in was left behind and came back on the next launch.
        Self.flushPendingWrites()
        // Folders' presets too, whose version history piled up on disk; not
        // a preset that is live again.
        let live = Set(presets.map(\.id))
        let ids = (recentlyDeleted.map(\.preset.id) + deletedFolders.flatMap { $0.presets.map(\.id) })
            .filter { !live.contains($0) }
        Self.ioQueue.async { for id in ids { self.removeVersions(of: id) } }
        forgetStars(ids)
        // Only the files of the entries shown: one the launch could not read
        // (logged then) is left where it is rather than thrown out unseen.
        let files = deletedFolders.map { deletedFolderFile($0) }
            + recentlyDeleted.map { trashDirectory.appendingPathComponent($0.preset.filename) }
        recentlyDeleted.removeAll()
        deletedFolders.removeAll()
        for f in files {
            Self.dropFailedWrite(at: f)
            try? FileManager.default.removeItem(at: f)
        }
        pruneDefaultsRecords()
        noteIfEmptiedOnPurpose()
    }

    /// Re-insert a previously-trashed preset from a backup envelope.
    /// Writes the JSON to trash/ on disk and pushes it into the
    /// in-memory `recentlyDeleted` list so the trash survives a
    /// machine migration. Skips when the preset ID is already in the
    /// trash (idempotent backup restore).
    func restoreTrashFromBackup(preset: Preset, deletedAt: Date) {
        if recentlyDeleted.contains(where: { $0.preset.id == preset.id }) { return }
        // A file name with a path in it would write outside the Trash folder.
        var preset = preset
        if preset.filename.contains("/") || preset.filename.contains("..") || preset.filename.isEmpty {
            preset.filename = Preset.generateFilename()
        }
        // Still inside a folder in the Trash here: not a second, loose copy.
        if deletedFolders.contains(where: { $0.presets.contains { $0.id == preset.id } }) { return }
        let target = trashDirectory.appendingPathComponent(preset.filename)
        // Through the same write as a live preset: a failure is retried and
        // said, where a silent one left the entry gone at the next launch.
        Self.write(try? JSONEncoder().encode(preset), to: target, what: preset.shownName)
        // Keep the original deletion date, which Recently Deleted
        // reads back from the file at launch.
        try? FileManager.default.setAttributes([.modificationDate: deletedAt], ofItemAtPath: target.path)
        // In date order, newest first, so pruning past the cap drops the
        // oldest, not this Mac's newer entries.
        let entry = DeletedPreset(preset: preset, deletedAt: deletedAt)
        let at = recentlyDeleted.firstIndex { $0.deletedAt < deletedAt } ?? recentlyDeleted.count
        recentlyDeleted.insert(entry, at: at)
        pruneTrash()
    }

    /// What a backup restore did, for the summary shown afterwards.
    struct RestoreSummary {
        var presetsAdded = 0
        var builtInsReplaced = 0
        var presetsSkipped = 0
        var groupsAdded = 0
        var trashAdded = 0
        var unreadable = 0
        /// Restored presets that open apps or websites, or start by
        /// themselves when an app comes to the front, so the summary can say.
        var withOpeners: [String] = []
        /// A preset in the backup that is the same as one already here, by
        /// its backup id and this Mac's id, so stars and Activate Preset
        /// targets that name it follow to the copy that was kept.
        var idMap: [UUID: UUID] = [:]
    }

    // MARK: - Built-in upgrades from 1.5

    /// Every 1.6 upgrade of a shipped 1.5 layout, applied to one preset. The
    /// one-shots run these on installed copies; restoring a 1.5 backup runs
    /// them on the backup's copy, so an untouched 1.5 built-in is seen as
    /// untouched instead of coming back a second time "(from backup)".
    static func upgradedFrom15(_ preset: Preset) -> Preset {
        var p = preset
        upgradeDesktopNavigation(&p)
        upgradeSideButtonKeys(&p)
        blockSideButtons(&p)
        upgradeShippedRows16(&p)
        clearThrottleWorkaround(&p)
        refreshShippedNotes(&p)
        return p
    }

    /// Row notes still exactly as 1.5 wrote them, on a built-in whose rows
    /// are the 1.6 built-in's, take the 1.6 text, so they agree with the
    /// preset's notes. A note the user wrote is never touched.
    @discardableResult
    static func refreshShippedRowNotes(_ p: inout Preset) -> Bool {
        guard let old = ExamplePresets.rowNotes15[p.name],
              var example = ExamplePresets.byName[p.name],
              matchesShipped(p, example, builtInFolder: p.groupID, exact: true) else { return false }
        ExamplePresets.fillShippedNotes(&example)
        var fresh: [String: String] = [:]
        for row in example.joysticks.flatMap(\.bindings) { if let n = row.note { fresh[row.input.serialized] = n } }
        var changed = false
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices {
                let key = p.joysticks[g].bindings[r].input.serialized
                let note = (p.joysticks[g].bindings[r].note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let was = old[key], note == was, let now = fresh[key], now != note {
                    p.joysticks[g].bindings[r].note = now
                    changed = true
                }
            }
        }
        return changed
    }

    /// When 1.7 first ran here: a preset deleted or a version saved before
    /// then missed the one-shot cursor change, and one from after it is the
    /// person's own choice.
    static let first17LaunchKey = "InputConfig.first17LaunchAt"

    static func isBefore17(_ date: Date) -> Bool {
        let first = UserDefaults.standard.double(forKey: first17LaunchKey)
        return first == 0 || date.timeIntervalSince1970 < first
    }

    /// Whether a trash entry put back missed the 1.7 cursor change. An
    /// entry restored from a backup is judged by the Mac that made it (the
    /// marks below, used up here); any other by this Mac's first 1.7 date.
    /// A restore onto a new Mac turned off a recenter set in 1.7.
    private func takeDeletedBefore17(_ date: Date, id: UUID) -> Bool {
        let defaults = UserDefaults.standard
        let marked = (defaults.stringArray(forKey: Self.trashBefore17Key) ?? []).contains(id.uuidString)
        let from17 = (defaults.stringArray(forKey: Self.trashFrom17Key) ?? []).contains(id.uuidString)
        for key in [Self.trashBefore17Key, Self.trashFrom17Key] {
            if let list = defaults.stringArray(forKey: key), list.contains(id.uuidString) {
                defaults.set(list.filter { $0 != id.uuidString }, forKey: key)
            }
        }
        if marked { return true }
        if from17 { return false }
        return Self.isBefore17(date)
    }
    /// Trash entries restored from a backup, sorted by the Mac that made
    /// it. Mac-local, like the other upgrade records.
    static let trashFrom17Key = "InputConfig.gameCursorGuards17.trashFrom17"
    static let trashBefore17Key = "InputConfig.gameCursorGuards17.trashBefore17"

    /// When 1.6 first ran here, for telling a preset deleted before then.
    static let first16LaunchKey = "InputConfig.first16LaunchAt"

    /// Everything 1.6 does once to the presets already here, for a preset
    /// that missed it: one put back from Recently Deleted that was deleted
    /// before 1.6 first ran. Its Switch and 8BitDo rows join the check made
    /// when those pads connect.
    func upgradedFromBefore16(_ preset: Preset) -> Preset {
        var p = Self.upgradedFrom15(preset)
        ExamplePresets.fillButtonFamily(&p)
        ExamplePresets.fillSteamTarget(&p)
        ExamplePresets.refreshSteamSections(&p)
        Self.refreshShippedNotes(&p)
        Self.refreshShippedRowNotes(&p)
        Self.refreshShippedTags(&p)
        Self.rememberOlderRows([p])
        return p
    }

    /// Whether a trash entry was deleted before 1.6 first ran here.
    /// Called on Put Back, which uses up the restore's marks: a later delete
    /// is judged by its own date, so the 1.5 upgrades never run twice.
    private func takeDeletedBefore16(_ date: Date, id: UUID) -> Bool {
        let defaults = UserDefaults.standard
        let marked = (defaults.stringArray(forKey: Self.trashBefore16Key) ?? []).contains(id.uuidString)
        let from16 = (defaults.stringArray(forKey: Self.trashFrom16Key) ?? []).contains(id.uuidString)
        for key in [Self.trashBefore16Key, Self.trashFrom16Key] {
            if let list = defaults.stringArray(forKey: key), list.contains(id.uuidString) {
                defaults.set(list.filter { $0 != id.uuidString }, forKey: key)
            }
        }
        if marked { return true }
        if from16 { return false }
        guard let first = defaults.object(forKey: Self.first16LaunchKey) as? Date else { return false }
        return date < first
    }

    /// Trash entries restored from a 1.6 backup: never given the pre-1.6
    /// upgrades on Put Back. Mac-local, like the other upgrade records.
    static let trashFrom16Key = "InputConfig.legacyRowCheck.trashFrom16"
    /// Trash entries restored from a backup that 1.6 never upgraded.
    static let trashBefore16Key = "InputConfig.legacyRowCheck.trashBefore16"
    static func markTrash(_ id: UUID, key: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !list.contains(id.uuidString) { list.append(id.uuidString) }
        UserDefaults.standard.set(list, forKey: key)
    }

    /// Invert throttle on a stick-driven drive, turned on in 1.5 to undo the
    /// upside-down throttle that 1.6 fixed.
    @discardableResult
    static func clearThrottleWorkaround(_ p: inout Preset) -> Bool {
        guard var drive = p.driveConfig, drive.invertThrottle, !drive.throttleIsTrigger else { return false }
        drive.invertThrottle = false
        p.driveConfig = drive
        return true
    }

    /// The preset and group descriptions 1.6 reworded (ExamplePresets.tags15):
    /// each one still exactly as 1.5 shipped it takes the 1.6 wording; one
    /// the user rewrote is left alone.
    @discardableResult
    /// The Touchpad Zones heading 1.6 named "Zones", on an untouched copy.
    static func renameShippedZonesSection(_ p: inout Preset) -> Bool {
        guard p.name == "Touchpad Zones",
              let example = ExamplePresets.byName[p.name],
              matchesShipped(p, example, builtInFolder: p.groupID) else { return false }
        var changed = false
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices where p.joysticks[g].bindings[r].section == "Zones" {
                p.joysticks[g].bindings[r].section = "Regions"
                changed = true
            }
        }
        return changed
    }

    static func refreshShippedTags(_ p: inout Preset) -> Bool {
        // Not while an update is still on offer: the tag names its rows. A
        // declined one (or one the copy had and lost) is not on offer.
        guard BuiltInUpdate.offers(for: p).isEmpty,
              let old = ExamplePresets.tags15[p.name],
              let example = ExamplePresets.byName[p.name] else { return false }
        var changed = false
        // 1.5 shipped British spellings, which the pass over the catalog
        // changed in the list above: compared as the notes are.
        func same(_ a: String, _ b: String) -> Bool {
            a.replacingOccurrences(of: "centre", with: "center") == b.replacingOccurrences(of: "centre", with: "center")
        }
        if same(p.tag, old.preset), example.tag != old.preset { p.tag = example.tag; changed = true }
        for g in p.joysticks.indices where g < old.groups.count && g < example.joysticks.count {
            if same(p.joysticks[g].tag, old.groups[g]), example.joysticks[g].tag != old.groups[g] {
                p.joysticks[g].tag = example.joysticks[g].tag
                changed = true
            }
        }
        return changed
    }

    /// Notes 1.5 wrote for a built-in become the 1.6 text, but only when the
    /// rest of the preset is the 1.6 built-in: on a copy whose rows were not
    /// upgraded (the user had changed them), the new text described buttons
    /// that copy does not have.
    @discardableResult
    static func refreshShippedNotes(_ p: inout Preset) -> Bool {
        let notes = p.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty, ExamplePresets.isShippedNotes(notes, for: p.name),
              let text = ExamplePresets.presetNotes[p.name], notes != text,
              let example = ExamplePresets.byName[p.name],
              matchesShipped(p, example, builtInFolder: p.groupID, exact: true) else { return false }
        p.notes = text
        return true
    }

    /// Desktop Navigation's A clicks now, and Select All moved to the right
    /// stick press. Only a copy whose rows still send exactly what the old
    /// shipped layout sent is updated; a copy with any row changed, added or
    /// removed is the user's and is left alone.
    @discardableResult
    /// Auto-recenter and hide off where the app turned them on: the built-in
    /// Minecraft preset and presets the Smart Preset Maker made for a game
    /// (its interval of 250 ms, the game's subtitle as the tag). Those games
    /// lock and hide the mouse themselves while playing and read the
    /// movement InputConfig sends, or aim with the pointer, so both did
    /// nothing in play, while in inventories and menus the pointer was
    /// pulled to the middle four times a second and kept hidden. Keeping
    /// the pointer off the screen edges stays. A preset whose recenter a
    /// person set up themselves (another interval) keeps it.
    static func stopGameCursorGuards(_ p: inout Preset) -> Bool {
        let a = p.automation
        guard a.autoRecenterCursor || a.hideCursorWhileActive, a.autoRecenterIntervalMs == 250 else { return false }
        let builtInMinecraft = p.name == "Minecraft" && a.launchAppPath == "/Applications/Minecraft.app" && a.confineCursor
        // The games that shipped with recenter and hide on are the ones that confine.
        // 1.5 subtitles joined with " - " where 1.6 uses ": ".
        let tag16 = p.tag.replacingOccurrences(of: " - ", with: ": ")
        let smartGame = SmartPresetLibrary.all.contains {
            $0.category == .game && $0.confineCursor && ($0.subtitle == p.tag || $0.subtitle == tag16)
        }
        guard builtInMinecraft || smartGame else { return false }
        p.automation.autoRecenterCursor = false
        p.automation.hideCursorWhileActive = false
        return true
    }

    static func upgradeDesktopNavigation(_ p: inout Preset) -> Bool {
        guard p.name == "Desktop Navigation", p.joysticks.count == 1,
              let fresh = ExamplePresets.byName["Desktop Navigation"] else { return false }
        func signature(_ p: Preset) -> [String: String] {
            var sig: [String: String] = [:]
            for group in p.joysticks {
                for b in group.bindings {
                    sig[b.input.serialized] = b.outputs.map(\.serialized).joined(separator: "|")
                }
            }
            return sig
        }
        var old = signature(fresh)
        old["btn 0"] = [OutputAction(type: .key, keyCode: 227), OutputAction(type: .key, keyCode: 4)]
            .map(\.serialized).joined(separator: "|")
        old.removeValue(forKey: "btn 12")
        guard signature(p) == old else { return false }
        var rows = p.joysticks[0].bindings
        if let a = rows.firstIndex(where: { $0.input.serialized == "btn 0" }) {
            rows[a].outputs = [OutputAction(type: .mouseButton, mouseButtonIndex: 0)]
            if rows[a].note == "Select all (Cmd A)" { rows[a].note = "Left click" }
        }
        var selectAll = BindingModel(input: .button(12),
                                     outputs: [OutputAction(type: .key, keyCode: 227),
                                               OutputAction(type: .key, keyCode: 4)])
        selectAll.note = "Select all (Cmd A)"
        if rows.contains(where: { !($0.section ?? "").isEmpty }) {
            selectAll.section = ControllerScaffold.grouped([selectAll]).first?.section
        }
        rows.append(selectAll)
        p.joysticks[0].bindings = rows
        if p.notes.contains("Face buttons: A selects all") {
            p.notes = ExamplePresets.presetNotes["Desktop Navigation"] ?? p.notes
        }
        return true
    }

    /// The mouse side buttons in Trackpad & Mouse and Keyboard & Mouse Input
    /// sent Command with keypad 3 and 4 (91, 92) instead of Command with [
    /// and ] (47, 48), so back and forward did nothing. A row is corrected
    /// only while it still sends exactly the old keys.
    @discardableResult
    static func upgradeSideButtonKeys(_ p: inout Preset) -> Bool {
        guard ["Trackpad & Mouse", "Keyboard & Mouse Input"].contains(p.name) else { return false }
        let fixes: [String: Int] = ["key 91": 47, "key 92": 48]
        var changed = false
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices {
                let row = p.joysticks[g].bindings[r]
                guard row.input.type == .extMouse, [3, 4].contains(row.input.index),
                      row.outputs.count == 2, row.outputs[0].serialized == "key 227",
                      let fixed = fixes[row.outputs[1].serialized] else { continue }
                p.joysticks[g].bindings[r].outputs[1].keyCode = fixed
                changed = true
            }
        }
        return changed
    }

    /// The same two presets' side-button rows block the button's own
    /// action, so Back and Forward go one page in Chrome and Firefox instead
    /// of two. Only rows still exactly as shipped.
    @discardableResult
    static func blockSideButtons(_ p: inout Preset) -> Bool {
        guard ["Trackpad & Mouse", "Keyboard & Mouse Input"].contains(p.name) else { return false }
        var changed = false
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices {
                let row = p.joysticks[g].bindings[r]
                guard row.input.type == .extMouse, [3, 4].contains(row.input.index),
                      row.blockOriginal == nil,
                      row.outputs.map(\.serialized) == ["key 227", row.input.index == 3 ? "key 47" : "key 48"]
                else { continue }
                p.joysticks[g].bindings[r].blockOriginal = true
                changed = true
            }
        }
        return changed
    }

    /// The built-in row fixes, which reached new installs only.
    /// Rows that still send exactly what 1.5 shipped take the 1.6 rows:
    /// Knob Deck scrolls from a pan knob (CC 10) instead of the mod wheel,
    /// Transport Control's D-pad sends CC 20 and 21 instead of dropping
    /// CC 7 to 0, Minecraft's right stick click swaps hands (F), the PS5
    /// FPS touchpad opens the map (M) with R3 taking Use (E), and Menu is
    /// Escape with View on Tab (Racing Game too). Rows that only work together (a swap, a
    /// knob's two halves) change only when every one of them is as
    /// shipped. Any row the user changed is theirs and stays; notes and
    /// the group's description still holding the 1.5 text follow.
    @discardableResult
    static func upgradeShippedRows16(_ preset: inout Preset) -> Bool {
        /// A row as 1.5 shipped it, keyed in the table by the input of
        /// the 1.6 row that replaces it.
        struct OldRow { let input: InputEvent; let outputs: [OutputAction]; let note: String? }
        struct OldPreset { let groups: [[String: OldRow]]; let notes: String?; let joystickTag: String? }
        func key(_ code: Int) -> [OutputAction] { [OutputAction(type: .key, keyCode: code)] }
        // An earlier spelling pass may have touched the shipped text.
        func same(_ a: String?, _ b: String?) -> Bool {
            func norm(_ t: String?) -> String {
                (t ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "centre", with: "center")
            }
            return norm(a) == norm(b)
        }
        let menuSwap: [String: OldRow] = [
            "btn 8": OldRow(input: .button(8), outputs: key(41), note: "Menu (Escape)"),
            "btn 9": OldRow(input: .button(9), outputs: key(43), note: "Scoreboard (Tab)"),
        ]
        let table: [String: OldPreset] = [
            "MIDI: Knob Deck": OldPreset(groups: [[
                InputEvent.midi(.cc, number: 10, direction: .positive, ccMode: .centered).serialized: OldRow(
                    input: .midi(.cc, number: 1, direction: .positive, ccMode: .centered),
                    outputs: [OutputAction(type: .mouseWheel, mouseAxis: .vertical, mouseDirection: .positive, speed: 6)],
                    note: "Mod wheel above center: scroll up, faster the further you push"),
                InputEvent.midi(.cc, number: 10, direction: .negative, ccMode: .centered).serialized: OldRow(
                    input: .midi(.cc, number: 1, direction: .negative, ccMode: .centered),
                    outputs: [OutputAction(type: .mouseWheel, mouseAxis: .vertical, mouseDirection: .negative, speed: 6)],
                    note: "Mod wheel below center: scroll down"),
            ]], notes: "A MIDI controller runs the Mac. CC 7 (a fader) is the Mac's volume, the mod wheel scrolls, CC 71 turned sends the arrow keys, the sustain pedal clicks, pads 36 and 37 send Return and Escape. Pick your MIDI device in the slot's input kind menu.",
               joystickTag: "CC 7 = volume fader, mod wheel = scroll, CC 71 = arrows, pedal = click"),
            // One group: the two halves are a pair a DAW learns together, and
            // upgrading one split it while the notes described both.
            "MIDI: Transport Control": OldPreset(groups: [
                ["hat 0 U": OldRow(input: .hat(0, direction: .up),
                                   outputs: [OutputAction(type: .midiCC, midiCCNumber: 7, midiCCValue: 127, midiChannel: 1)],
                                   note: "Volume up (CC 7)"),
                 "hat 0 D": OldRow(input: .hat(0, direction: .down),
                                   outputs: [OutputAction(type: .midiCC, midiCCNumber: 7, midiCCValue: 0, midiChannel: 1)],
                                   note: "Volume down (CC 7)")],
            ], notes: "A DAW remote over MIDI. A starts, B stops, X continues (MIDI transport messages), the bumpers select patch 1 and patch 2 with program changes, the D-pad nudges CC 7 volume. Map them in your DAW's control surface or MIDI Learn settings.",
               joystickTag: "A = Start, B = Stop, X = Continue, LB/RB = patch up/down"),
            "Minecraft": OldPreset(groups: [
                ["btn 12": OldRow(input: .button(12), outputs: key(62), note: "Swap hands (F)")],
                ["btn 8": OldRow(input: .button(8), outputs: key(41), note: "Escape (menu)"),
                 "btn 9": OldRow(input: .button(9), outputs: key(43), note: "Player list (Tab)")],
            ], notes: nil, joystickTag: nil),
            "FPS (PS5 DualSense)": OldPreset(groups: [[
                "btn 12": OldRow(input: .button(12), outputs: key(25), note: "V"),
                "btn 13": OldRow(input: .button(13), outputs: key(8), note: "Map (M)"),
            ], [
                // A copy from a 1.6 beta, with R3 already on E.
                "btn 12": OldRow(input: .button(12), outputs: key(8), note: "Use (E)"),
                "btn 13": OldRow(input: .button(13), outputs: key(8), note: "Map (M)"),
            ]], notes: "A first-person layout for games with no controller support. Left stick moves, right stick looks, R2 fires, L2 aims. Cross jumps, Circle crouches with Control, Square reloads, Triangle is slot 1. L1 is slot 4, R1 middle-clicks. D-pad up and down scroll weapons, left is Q, right is F. L3 sprints with Shift, R3 sends V. The touchpad press opens the map with M. Share is Tab, Options is Escape.\n\nThe touchpad can also be a trackpad; see the Touchpad Mouse preset.",
               joystickTag: nil),
            "Racing Game": OldPreset(groups: [[
                "btn 8": OldRow(input: .button(8), outputs: key(41), note: "Menu (Escape)"),
                "btn 9": OldRow(input: .button(9), outputs: key(43), note: "Tab"),
            ]], notes: "Any racing game that takes keyboard input. Left stick steers with A and D, right trigger is the throttle (W), left trigger the brake (S). A is the handbrake, B shifts up with Shift, X sends E, Y sends R for reset, bumpers send Q and F. Right stick looks around. Back is Escape, Start is Tab.\n\nChange the letters on each row to match the game's own key list; most racers let you rebind.",
               joystickTag: nil),
            "FPS (Xbox)": OldPreset(groups: [menuSwap],
                                    notes: "A first-person layout for games with no controller support. Left stick moves, right stick looks, right trigger fires, left trigger aims. A jumps, B is C for crouch, X reloads, Y is slot 1. LB is slot 4, RB middle-clicks. D-pad up and down scroll weapons, left is Q, right is F. Left stick click sprints with Shift, right stick click sends E. View is Escape, Menu is Tab.",
                                    joystickTag: nil),
            // Its right stick scrolled the opposite way to every other
            // pointer preset.
            "Motion Cursor": OldPreset(groups: [[
                "axi 3 +": OldRow(input: .axis(3, direction: .positive),
                                  outputs: [OutputAction(type: .mouseWheel, mouseAxis: .vertical, mouseDirection: .negative, speed: 4)],
                                  note: "Scroll up"),
                "axi 3 -": OldRow(input: .axis(3, direction: .negative),
                                  outputs: [OutputAction(type: .mouseWheel, mouseAxis: .vertical, mouseDirection: .positive, speed: 4)],
                                  note: "Scroll down"),
            ]], notes: nil, joystickTag: nil),
            "FPS (8BitDo)": OldPreset(groups: [menuSwap],
                                      notes: "The first-person layout tuned for 8BitDo pads in A (Apple) mode. Left stick moves, right stick looks, right trigger fires, left trigger aims. A jumps, B is C for crouch, X reloads, Y is slot 1. L1 is slot 4, R1 middle-clicks. D-pad up and down scroll weapons, left is Q, right is F. Left stick click sprints, right stick click sends E. Select is Escape, Start is Tab.\n\nSet the mode switch on the back to A before pairing.",
                                      joystickTag: nil),
        ]
        func outputs(_ list: [OutputAction]) -> [String] { list.map(\.serialized) }
        guard let old = table[preset.name],
              let fresh = ExamplePresets.byName[preset.name],
              fresh.joysticks.count == 1, preset.joysticks.count == 1 else { return false }
        let name = preset.name
        var rows = preset.joysticks[0].bindings
        var changed = false
        for group in old.groups {
            // Every row of the group present exactly once and still exactly
            // as shipped, and no row already on a 1.6 input that is not part
            // of the group.
            let matches = group.allSatisfy { newKey, oldRow in
                let hits = rows.filter { $0.input.serialized == oldRow.input.serialized }
                guard hits.count == 1, outputs(hits[0].outputs) == outputs(oldRow.outputs) else { return false }
                return newKey == oldRow.input.serialized
                    || !rows.contains(where: { $0.input.serialized == newKey })
            }
            guard matches else { continue }
            for (newKey, oldRow) in group {
                guard let r = rows.firstIndex(where: { $0.input.serialized == oldRow.input.serialized }),
                      let freshRow = fresh.joysticks[0].bindings.first(where: { $0.input.serialized == newKey })
                else { continue }
                rows[r].input = freshRow.input
                rows[r].outputs = freshRow.outputs
                if (rows[r].note ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || same(rows[r].note, oldRow.note) {
                    rows[r].note = freshRow.note ?? ExamplePresets.rowNotes[name]?[newKey]
                }
                changed = true
            }
        }
        guard changed else { return false }
        preset.joysticks[0].bindings = rows
        // The notes and tag describe the whole new layout, so they change
        // only when every group was upgraded.
        let allApplied = old.groups.allSatisfy { group in
            group.keys.allSatisfy { newKey in rows.contains { $0.input.serialized == newKey } }
        }
        guard allApplied else { return true }
        if let oldTag = old.joystickTag, same(preset.joysticks[0].tag, oldTag) {
            preset.joysticks[0].tag = fresh.joysticks[0].tag
        }
        if let oldNotes = old.notes, same(preset.notes, oldNotes),
           let text = ExamplePresets.presetNotes[name] {
            preset.notes = text
        }
        return true
    }

    /// Tap the Mac as it shipped: its name, and the two taps on Mission
    /// Control and Dictation with nothing added.
    nonisolated static func isUntouchedTapTheMac(_ p: Preset) -> Bool {
        guard p.name == "Tap the Mac", p.joysticks.count == 1 else { return false }
        let rows = p.joysticks[0].bindings
        guard rows.count == 2 else { return false }
        func matches(_ row: BindingModel, taps: Int, _ kind: SystemActionKind) -> Bool {
            row.input.type == .chassisTap && row.input.index == taps && row.outputs.count == 1
                && row.outputs[0].type == .systemAction && row.outputs[0].systemActionKind == kind
        }
        return matches(rows[0], taps: 2, .missionControl) && matches(rows[1], taps: 3, .startDictation)
    }

    /// True when `p` is the shipped `example` with nothing of the user's in
    /// it. Compared in full, every row setting and preset setting, except
    /// what each install fills in by itself: ids, file name, dates, order,
    /// the running flag, row notes and sections, the button family, and a
    /// folder that is the preset's own built-in one. Preset notes count as
    /// untouched when empty or the shipped text.
    /// A Keyboard Deck exactly as 1.5 shipped it: every row the same (ids,
    /// notes and sections aside) and no settings of the user's own. The
    /// retirement one-shot and a backup restore both ask.
    static func isUntouchedKeyboardDeck(_ p: Preset, builtInFolder: UUID?) -> Bool {
        guard p.name == "Keyboard Deck", p.joysticks.count == 1 else { return false }
        func withoutIDs(_ value: Any) -> Any {
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (key, inner) in dict where key != "id" { out[key] = withoutIDs(inner) }
                return out
            }
            if let list = value as? [Any] { return list.map(withoutIDs) }
            return value
        }
        func rowSignatures(_ rows: [BindingModel]) -> [String] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let decoder = JSONDecoder()
            return rows.map { row in
                // One save-and-load round trip first, so a row built in
                // code and a row read back from disk are compared in the
                // same form.
                guard let first = try? encoder.encode(row),
                      let normalized = try? decoder.decode(BindingModel.self, from: first),
                      let data = try? encoder.encode(normalized),
                      let object = try? JSONSerialization.jsonObject(with: data),
                      var dict = withoutIDs(object) as? [String: Any]
                else { return UUID().uuidString }   // unreadable row: never matches
                dict["note"] = nil; dict["section"] = nil
                guard let out = try? JSONSerialization.data(withJSONObject: dict, options: .sortedKeys)
                else { return UUID().uuidString }
                return String(decoding: out, as: UTF8.self)
            }.sorted()
        }
        let shipped = rowSignatures(ExamplePresets.retiredKeyboardDeckRows)
        // The notes 1.5 shipped with it, which an earlier one-shot filled in.
        let shippedNotes = "The Mac's own keyboard as an input. F13 opens Mission Control, F14 Spotlight, F15 plays or pauses, F16 opens the screenshot menu, F17 Launchpad, F18 starts dictation, F19 locks the screen.\n\nThose seven keys are on every full-size keyboard and nothing in macOS uses them, so this preset never takes a key away from you: InputConfig listens alongside macOS, it does not replace what a key does. Scan any row and press the key you would rather use. Needs the Accessibility permission the app asks for."
        // Untouched at the preset level as well: a copy given its own
        // hotkey, auto-switch apps or other automation, a light color or
        // brightness, its own notes or descriptions, zones, a drive setup,
        // a group pinned to one keyboard or set to another kind of input,
        // or moved to another folder is the user's.
        func untouchedSettings(_ p: Preset) -> Bool {
            let notes = p.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = p.joysticks[0]
            return p.activateHotKey == nil
                && p.automation == PresetAutomation()
                && p.lightBarColor == nil
                && p.lightBarBrightness == nil
                && p.lightBarRainbow == nil
                && (notes.isEmpty || notes == shippedNotes)
                && (p.tag.isEmpty || p.tag == "F13 to F19 run the Mac")
                && (group.tag.isEmpty || group.tag == "The Mac's keyboard: seven spare function keys, each a system function")
                && group.customName == nil
                && group.inputKind == .auto
                && p.touchpadRegions.isEmpty && p.cursorRegions.isEmpty && p.stickRegions.isEmpty && p.screenPixels.isEmpty && p.screenTexts.isEmpty && p.voicePhrases.isEmpty
                && p.driveConfig == nil
                && (p.groupID == nil || p.groupID == builtInFolder)
        }
        return rowSignatures(p.joysticks[0].bindings) == shipped && untouchedSettings(p)
    }

    /// Row notes, section names and the Buttons picker as this app set
    /// them. matchesShipped leaves these out (1.6 reworded them), so a
    /// restore checks them too: a copy with the user's own notes, section
    /// names or face letters is theirs, not "already here".
    /// Swaps buttons 0 with 1 and 2 with 3 in every group whose rows were
    /// scanned from a Switch Pro Controller or Joy-Con pair (see the
    /// one-shot that calls it). Returns true when anything changed.
    static func swapNintendoFaceRows(_ preset: inout Preset) -> Bool {
        func swapped(_ e: InputEvent) -> InputEvent {
            guard e.type == .button, (0...3).contains(e.index) else { return e }
            var out = e
            out.index = [1, 0, 3, 2][e.index]
            return out
        }
        var changed = false
        for g in preset.joysticks.indices {
            let print = (preset.joysticks[g].deviceFingerprint ?? "").lowercased()
            guard print.hasPrefix("gc:"), print.contains("pro controller") || print.contains("joy-con") else { continue }
            for r in preset.joysticks[g].bindings.indices {
                let row = preset.joysticks[g].bindings[r]
                let input = swapped(row.input)
                let mods = row.modifiers.map(swapped)
                if input != row.input || mods != row.modifiers {
                    preset.joysticks[g].bindings[r].input = input
                    preset.joysticks[g].bindings[r].setModifiers(mods)
                    changed = true
                }
            }
        }
        return changed
    }

    static func userTextUntouched(_ p: Preset, as example: Preset) -> Bool {
        // Automatic and no choice mean the same.
        let family = p.buttonFamily == .automatic ? nil : p.buttonFamily
        if family != ExamplePresets.buttonFamilies[p.name] { return false }
        // A controller chosen for a group, or a description written, is the
        // user's (matchesShipped leaves both out).
        if p.joysticks.contains(where: { $0.controllerModel != nil }) { return false }
        let old = ExamplePresets.tags15[p.name]
        if p.tag != example.tag && p.tag != old?.preset { return false }
        let groupTags = p.joysticks.map(\.tag)
        if groupTags != example.joysticks.map(\.tag) && groupTags != old?.groups { return false }
        var shipped = example
        ExamplePresets.fillShippedNotes(&shipped)
        ExamplePresets.fillShippedSections(&shipped)
        var sectionFor: [String: String] = [:]
        var noteFor: [String: String] = [:]
        for row in shipped.joysticks.flatMap(\.bindings) {
            if let s = row.section, !s.isEmpty { sectionFor[row.input.serialized] = s }
            // Notes set in the preset's own code count as shipped, as do
            // the ones filled in from the notes table.
            if let n = row.note, !n.isEmpty { noteFor[row.input.serialized] = n }
        }
        let notes15 = ExamplePresets.rowNotes15[p.name] ?? [:]
        for row in p.joysticks.flatMap(\.bindings) {
            let key = row.input.serialized
            let note = (row.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty, note != noteFor[key], note != notes15[key] { return false }
            // The heading the standard grouping gives counts as shipped too:
            // 1.5 filed every built-in that way, the Steam ones included.
            if let s = row.section, !s.isEmpty, s != sectionFor[key], s != ControllerScaffold.section(for: row.input) {
                return false
            }
        }
        return true
    }

    /// Presets made before 1.6, for the row check: a custom preset's every
    /// row, and in an edited built-in only the rows the user changed or
    /// added (a row exactly as shipped is numbered as 1.6 reads it). An
    /// untouched built-in has nothing to offer.
    static func rememberOlderRows(_ presets: [Preset]) {
        func sig(_ b: BindingModel) -> String {
            // Serialized, not display names: names follow the keyboard layout
            // and the language, and two keys can share one.
            b.input.serialized + "|" + b.outputs.map(\.serialized).joined(separator: "+")
        }
        var older: [Preset] = []
        for p in presets {
            guard let example = ExamplePresets.byName[p.name] else { older.append(p); continue }
            if matchesShipped(p, example, builtInFolder: p.groupID) { continue }
            let shippedRows = Set(example.joysticks.flatMap(\.bindings).map(sig))
            var q = p
            for g in q.joysticks.indices { q.joysticks[g].bindings.removeAll { shippedRows.contains(sig($0)) } }
            if q.joysticks.contains(where: { !$0.bindings.isEmpty }) { older.append(q) }
        }
        LegacyRowCheck.rememberOlder(older)
    }

    /// `exact`: the rows as they stand, for text that describes them (a
    /// copy still waiting for an update lacks what the new text names).
    static func matchesShipped(_ p: Preset, _ example: Preset, builtInFolder: UUID?, exact: Bool = false) -> Bool {
        if let g = p.groupID, g != builtInFolder { return false }
        let notes = p.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        // Notes this app wrote, in 1.6 or an earlier version, count as
        // untouched: 1.6 rewrote the text of a dozen built-ins, and their
        // untouched 1.5 copies came back "(from backup)".
        if !notes.isEmpty, !ExamplePresets.isShippedNotes(notes, for: p.name) { return false }
        guard let a = comparable(p), let b = comparable(example) else { return false }
        if a == b { return true }
        // An untouched copy from before a row update this version offers
        // (1.8's Macros & Turbo, without X and the sequence) matches once
        // the update is applied, or a backup restore added a second copy.
        // Only a file from before the rows existed: one written since and
        // without them had them deleted, and that edit is the person's.
        guard !exact else { return false }
        var updated = p
        // Not an update the copy already had: its rows deleted since are an edit.
        let pending = BuiltInUpdate.all.filter { $0.presetName == p.name && !$0.isApplied(p) && !$0.seen(by: p) }
        guard !pending.isEmpty else { return false }
        for u in pending {
            for (key, list) in u.apply(&updated) { updated.stickRegions["\(key)", default: []] += list }
        }
        return comparable(updated) == b
    }

    private static func comparable(_ p: Preset) -> NSDictionary? {
        let ignored: Set<String> = ["id", "filename", "isActive", "createdAt", "modifiedAt", "sortOrder", "seenUpdates",
                                    // A collapsed group is view state, as in the editor.
                                    "isExpanded",
                                    "formatVersion", "groupID", "notes", "note", "section", "buttonFamily",
                                    // What Automatic in the Controller menu puts back.
                                    "familyBeforeModel",
                                    // The Live Visualizer's controller choice for a group.
                                    "controllerModel",
                                    // A device's slot description, which 1.6 also reworded.
                                    "tag"]
        func strip(_ value: Any) -> Any {
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (key, inner) in dict where !ignored.contains(key) { out[key] = strip(inner) }
                // Row order is not the user's doing here: one-shots append
                // rows, so rows compare as a set.
                if let rows = out["bindings"] as? [Any] {
                    func key(_ row: Any) -> String {
                        (try? JSONSerialization.data(withJSONObject: row, options: .sortedKeys))
                            .map { String(decoding: $0, as: UTF8.self) } ?? ""
                    }
                    out["bindings"] = rows.sorted { key($0) < key($1) }
                }
                return out
            }
            if let list = value as? [Any] { return list.map(strip) }
            return value
        }
        // One save-and-load round trip first, so a preset built in code and
        // one read back from disk are compared in the same form.
        let encoder = JSONEncoder()
        guard let first = try? encoder.encode(p),
              let normalized = try? JSONDecoder().decode(Preset.self, from: first),
              let data = try? encoder.encode(normalized),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = strip(object) as? [String: Any] else { return nil }
        return dict as NSDictionary
    }

    /// A backup is a file from elsewhere too: its typed text gets the cap
    /// an import gets (the same cut as `Preset.sanitizedForImport`), since
    /// posting a huge one held the main thread. The rest of that
    /// sanitizing is not run on a backup: its openers, auto-switch apps,
    /// shortcut, device fingerprints and order are the user's own, kept,
    /// and the openers and shortcut are reported and marked for review
    /// below.
    static func capTypedText(_ p: inout Preset) {
        func capped(_ o: OutputAction) -> OutputAction {
            guard o.type == .typeText || o.type == .systemAction,
                  let t = o.text, t.count > Preset.importTextLimit else { return o }
            var c = o
            c.text = String(t.prefix(Preset.importTextLimit))
            return c
        }
        for g in p.joysticks.indices {
            for r in p.joysticks[g].bindings.indices {
                var row = p.joysticks[g].bindings[r]
                row.outputs = row.outputs.map(capped)
                row.holdOutputs = row.holdOutputs?.map(capped)
                row.doubleTapOutputs = row.doubleTapOutputs?.map(capped)
                row.tripleTapOutputs = row.tripleTapOutputs?.map(capped)
                row.macroSteps = row.macroSteps?.map { var s = $0; s.action = capped(s.action); return s }
                p.joysticks[g].bindings[r] = row
            }
        }
    }

    /// Restore presets, folders, and trash from a backup.
    ///
    /// Built-in folders are matched by name, since every install seeds
    /// them under fresh ids; restoring onto a new Mac used to add a second
    /// copy of every built-in folder and preset. A built-in preset that is
    /// still exactly as shipped on this Mac is replaced by the backup's
    /// copy when that copy was edited, and kept when it was not. User
    /// presets and folders already here (same id) are left alone.
    /// `madeBy16`: the backup came from 1.6 or later, so its presets already
    /// have the 1.6 changes, and a row matching 1.5 is one the user set back.
    func restoreFromBackup(presets incoming: [Preset], groups incomingGroups: [PresetGroup],
                           trash: [TrashSnapshot], madeBy16: Bool = false,
                           madeBefore17: Bool = false,
                           source16Since: Date? = nil, source17Since: Date? = nil) -> RestoreSummary {
        var summary = RestoreSummary()
        var groupMap: [UUID: UUID] = [:]
        var addedGroupIDs: [UUID] = []
        for group in incomingGroups {
            if groups.contains(where: { $0.id == group.id }) { continue }
            if group.isBuiltIn,
               let local = groups.first(where: { $0.isBuiltIn && $0.name == group.name }) {
                groupMap[group.id] = local.id
                continue
            }
            upsertGroup(group)
            addedGroupIDs.append(group.id)
            summary.groupsAdded += 1
        }
        // A restored folder whose parent was a mapped built-in follows it.
        for id in addedGroupIDs {
            if let i = groups.firstIndex(where: { $0.id == id }),
               let parent = groups[i].parentID, let mapped = groupMap[parent] {
                groups[i].parentID = mapped
            }
        }
        // A backup's folder whose parent is not in the library or the backup.
        if !addedGroupIDs.isEmpty { repairGroups(); saveGroups() }

        let shipped = ExamplePresets.byName
        // The built-in folder a shipped preset belongs in, on this Mac.
        func builtInFolder(for name: String) -> UUID? {
            guard let folder = ExamplePresets.groupAssignments[name] else { return nil }
            return groups.first(where: { $0.isBuiltIn && $0.name == folder })?.id
        }
        // A copy that lacks only a feature the built-in gained since (one
        // still on offer, as Minecraft's sprint ring) is as shipped too:
        // otherwise a restore added a second "Minecraft".
        func withUpdates(_ p: Preset) -> Preset {
            var copy = p
            for u in BuiltInUpdate.all where u.presetName == p.name && !u.isApplied(p) && !u.seen(by: p) {
                for (key, list) in u.apply(&copy) { copy.stickRegions["\(key)", default: []] += list }
            }
            return copy
        }
        func untouched(_ p: Preset, as example: Preset) -> Bool {
            Self.matchesShipped(withUpdates(p), example, builtInFolder: builtInFolder(for: example.name))
        }
        // The backup's copy: also its row notes, sections and face letters.
        func incomingUntouched(_ p: Preset, as example: Preset) -> Bool {
            untouched(p, as: example) && Self.userTextUntouched(withUpdates(p), as: example)
        }
        let desktopFolder = groups.first(where: { $0.isBuiltIn && $0.name == ExamplePresets.GroupName.desktop })?.id
        var toAdd: [Preset] = []
        var restoredFromBefore16: [Preset] = []
        defer { Self.rememberOlderRows(restoredFromBefore16) }
        for var preset in incoming {
            if presets.contains(where: { $0.id == preset.id }) {
                summary.presetsSkipped += 1
                continue
            }
            if let gid = preset.groupID, let mapped = groupMap[gid] { preset.groupID = mapped }
            // Keyboard Deck is retired in 1.6: a backup's untouched copy goes
            // to the Trash, as the in-place update does, by the same test
            // (whole rows and its settings). An edited one is kept. One
            // already in the Trash stays there.
            // A 1.6 backup's Keyboard Deck is one the user kept (or put back).
            if !madeBy16, Self.isUntouchedKeyboardDeck(preset, builtInFolder: desktopFolder) {
                if recentlyDeleted.contains(where: { $0.preset.id == preset.id }) {
                    summary.presetsSkipped += 1
                } else {
                    // Untrusted file: a safe name, as every other restore path.
                    preset.filename = Preset.generateFilename()
                    preset.isActive = false
                    Self.capTypedText(&preset)
                    restoreTrashFromBackup(preset: preset, deletedAt: Date())
                    summary.trashAdded += 1
                }
                continue
            }
            // The 1.6 fixes to built-ins, on rows still exactly as 1.5
            // shipped them: an edited 1.5 copy came back with side buttons
            // that did nothing, though the same copy upgraded in place got
            // the fix. Not on a 1.6 backup, whose rows already have them: a
            // row the user set back to the 1.5 value was flipped again.
            if !madeBy16 {
                preset = Self.upgradedFrom15(preset)
                ExamplePresets.fillButtonFamily(&preset)
                // Switch rows scanned before 1.6 numbered the face buttons
                // by letter (see swapNintendoFaceRows).
                if shipped[preset.name] == nil {
                    _ = Self.swapNintendoFaceRows(&preset)
                }
                // Descriptions 1.5 shipped get the 1.6 wording, and the row
                // check gets a custom preset's rows and an edited built-in's
                // changed ones (rememberOlderRows sorts them by name).
                Self.refreshShippedTags(&preset)
                restoredFromBefore16.append(preset)
            }
            // A backup from an earlier 1.6 build: the Steam presets were on
            // the Xbox names then.
            if preset.buttonFamily == .xbox, ExamplePresets.buttonFamilies[preset.name]?.isSteam == true {
                preset.buttonFamily = ExamplePresets.buttonFamilies[preset.name]
            }
            if ExamplePresets.familiedIn16v3.contains(preset.name) { ExamplePresets.fillButtonFamily(&preset) }
            // Only for a backup from before 1.6: a 1.6 copy on Auto-detect
            // was set that way by its owner.
            if !madeBy16 {
                ExamplePresets.fillSteamTarget(&preset)
                ExamplePresets.refreshSteamSections(&preset)
                // Now that a Steam copy has its target, its notes and the
                // row notes 1.5 wrote can match, as in an in-place upgrade.
                Self.refreshShippedNotes(&preset)
                Self.refreshShippedRowNotes(&preset)
            }
            // A backup from before 1.7 missed the one-shot cursor change.
            if madeBefore17 { _ = Self.stopGameCursorGuards(&preset) }
            if let example = shipped[preset.name],
               let local = presets.first(where: { $0.name == preset.name && untouched($0, as: example) }) {
                // Untouched as shipped now, or as 1.5 shipped it (a 1.5
                // backup on 1.6): the 1.6 upgrades make it match. Untouched
                // means the whole preset, not only its rows' main outputs: a
                // copy whose hotkey, auto-switch apps, light, notes, folder,
                // deadzones, hold or double tap were changed is the user's
                // and was being thrown away here.
                if incomingUntouched(preset, as: example)
                    || (!madeBy16 && incomingUntouched(Self.upgradedFrom15(preset), as: example)) {
                    summary.presetsSkipped += 1   // both untouched: keep this Mac's copy
                    summary.idMap[preset.id] = local.id
                    continue
                }
                // The backup's copy differs from this Mac's untouched one.
                // It may be the user's edit, or an older version's built-in
                // (a 1.5 backup on 1.6): both are kept, nothing is deleted on
                // a guess, and the backup's copy is named so.
                // Named in the app's language, as the restore summary says.
                preset.name = (ShippedText.t(preset.name) + " " + String(localized: "(from backup)"))
                    .replacingOccurrences(of: "\u{200F}", with: "")
                summary.builtInsReplaced += 1
            } else if let example = shipped[preset.name],
                      let local = presets.first(where: { $0.name == preset.name }),
                      incomingUntouched(preset, as: example)
                        || (!madeBy16 && incomingUntouched(Self.upgradedFrom15(preset), as: example)) {
                // The backup's built-in is as shipped and this Mac's copy was
                // edited: this Mac's is kept, rather than adding a second
                // preset of the same name.
                summary.presetsSkipped += 1
                summary.idMap[preset.id] = local.id
                continue
            }
            // Coming back from the backup while still in Recently Deleted:
            // the trash entry goes, or Put Back and Delete Permanently later
            // acted on the live copy (overwriting it, or wiping its history).
            // Only for a copy that is restored; a skipped one keeps its
            // Trash entry.
            if let trashed = recentlyDeleted.first(where: { $0.preset.id == preset.id }) {
                recentlyDeleted.removeAll { $0.id == trashed.id }
                try? FileManager.default.removeItem(at: trashDirectory.appendingPathComponent(trashed.preset.filename))
            }
            toAdd.append(preset)
            if !preset.automation.launchAppPath.isEmpty || !preset.automation.launchURL.isEmpty
                || !(preset.automation.autoActivateBundleIDs ?? []).isEmpty || !preset.automationOutputs.isEmpty {
                summary.withOpeners.append(preset.shownName)
            }
            // One that opens things or has a system-wide shortcut waits for
            // its first start from its page, as an import does: the summary
            // asks for a check, and a shortcut or auto-switch could start it
            // before that.
            if Self.needsFirstStartReview(preset) {
                markUnreviewedImport(preset.id)
            }
        }
        // Activate Preset targets that named a skipped duplicate follow it
        // to the copy that was kept.
        func remapTargets(_ preset: inout Preset) {
            for g in preset.joysticks.indices {
                for r in preset.joysticks[g].bindings.indices {
                    func remap(_ list: [OutputAction]) -> [OutputAction] {
                        list.map { o in
                            var o = o
                            if let t = o.targetPresetID, let mapped = summary.idMap[t] { o.targetPresetID = mapped }
                            return o
                        }
                    }
                    var row = preset.joysticks[g].bindings[r]
                    row.outputs = remap(row.outputs)
                    row.holdOutputs = row.holdOutputs.map(remap)
                    row.doubleTapOutputs = row.doubleTapOutputs.map(remap)
                    row.tripleTapOutputs = row.tripleTapOutputs.map(remap)
                    preset.joysticks[g].bindings[r] = row
                }
            }
        }
        for var preset in toAdd {
            remapTargets(&preset)
            // Untrusted file: a safe on-disk name, never marked running, no
            // shortcut that clashes, and out-of-range values clamped.
            preset.filename = Preset.generateFilename()
            preset.isActive = false
            preset = preset.clampedValues()
            Self.capTypedText(&preset)
            // Against other presets only; the Emergency Stop is checked
            // once the backup's own stop chord is restored.
            clearConflictingHotKey(&preset, againstStop: false)
            savePreset(preset)
            summary.presetsAdded += 1
        }
        for snap in trash {
            // An id already in the library or the trash is skipped: Put
            // Back would otherwise overwrite the live preset with it.
            if presets.contains(where: { $0.id == snap.preset.id }) { continue }
            if recentlyDeleted.contains(where: { $0.preset.id == snap.preset.id }) { continue }
            if deletedFolders.contains(where: { $0.presets.contains { $0.id == snap.preset.id } }) { continue }
            var p = snap.preset
            p.filename = Preset.generateFilename()
            p.isActive = false
            // Its folder as this Mac names it, as a live preset's is above.
            if let gid = p.groupID, let mapped = groupMap[gid] { p.groupID = mapped }
            remapTargets(&p)
            Self.capTypedText(&p)
            restoreTrashFromBackup(preset: p, deletedAt: snap.deletedAt)
            // Put Back later is a first start too: its shortcut or app switch
            // started it at once and it could open things unasked.
            if Self.needsFirstStartReview(p) { markUnreviewedImport(p.id) }
            // Sorted by its own history, not this Mac's dates: from a 1.5
            // backup it is owed the 1.6 upgrades; from a 1.6 backup, only if
            // it was deleted before 1.6 first ran on the Mac that made it.
            if !madeBy16 {
                Self.markTrash(p.id, key: Self.trashBefore16Key)
            } else if source16Since.map({ snap.deletedAt >= $0 }) ?? true {
                Self.markTrash(p.id, key: Self.trashFrom16Key)
            } else {
                Self.markTrash(p.id, key: Self.trashBefore16Key)
            }
            // The same for the 1.7 cursor change, by the source Mac's date.
            if madeBefore17 || (source17Since.map { snap.deletedAt < $0 } ?? false) {
                Self.markTrash(p.id, key: Self.trashBefore17Key)
            } else {
                Self.markTrash(p.id, key: Self.trashFrom17Key)
            }
            summary.trashAdded += 1
        }
        return summary
    }

    /// Codable snapshot of one trash entry for backup export / restore.
    /// `DeletedPreset.id` is a transient UUID that's re-minted on every
    /// load, so we expose `preset` + `deletedAt` only.
    struct TrashSnapshot: Codable {
        let preset: Preset
        let deletedAt: Date
    }

    /// Export every trash entry for a backup envelope. Empty array if
    /// the trash is empty - the backup file stays tidy.
    func snapshotTrashForBackup() -> [TrashSnapshot] {
        // A deleted folder's presets too, each as its own Recently Deleted
        // entry: they were missing from backups, so restoring on a new Mac
        // lost them though single deleted presets came back.
        recentlyDeleted.map { TrashSnapshot(preset: $0.preset, deletedAt: $0.deletedAt) }
            + deletedFolders.flatMap { folder in
                folder.presets.map { TrashSnapshot(preset: $0, deletedAt: folder.deletedAt) }
            }
    }

    /// Re-hydrate `recentlyDeleted` from on-disk trash on launch so the
    /// list survives app restarts. Called once from init.
    func loadTrash() {
        let dir = trashDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                       includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        var loaded: [DeletedPreset] = []
        // All at once off main, taken in the listed order (see loadPresets).
        let jsonFiles = files.filter { $0.pathExtension.lowercased() == "json" }
        let decoded = Self.decodeFiles(jsonFiles) { try $0.decode(Preset.self, from: $1) }
        for (url, read) in zip(jsonFiles, decoded) {
            var preset: Preset
            do {
                preset = try read.result.get()
            } catch {
                NSLog("PresetStore.loadTrash: skipping \(url.lastPathComponent): \(error)")
                continue
            }
            // The file's real name, as loadPresets() does: a renamed or copied
            // trash file must restore and delete by the name it has on disk.
            preset.filename = url.lastPathComponent
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            loaded.append(DeletedPreset(preset: preset, deletedAt: date))
        }
        recentlyDeleted = loaded.sorted { $0.deletedAt > $1.deletedAt }
        // Folders first: the prune keeps the version history of a preset
        // that is in a trashed folder, and only knows it once they are loaded.
        loadDeletedFolders()
        pruneTrash()
    }

    func duplicatePreset(_ preset: Preset) -> Preset {
        // Copy ALL fields (light, notes, automation, groupID, cursor flags, ...)
        // and override only what a duplicate must change. id is immutable, so
        // mint a fresh one via a Codable round-trip, the technique revertPreset
        // also uses. The old memberwise init dropped every field it did not list.
        var copy = preset
        // Named in the app's language, from the name the sidebar shows.
        copy.name = String(localized: "\(preset.shownName.withoutRTLMark) (Copy)").replacingOccurrences(of: "\u{200F}", with: "")
        copy.filename = Preset.generateFilename()
        copy.isActive = false
        // Not its shortcut or its auto-switch apps: the copy, first in the
        // list, took both over from the original until the next launch.
        copy.activateHotKey = nil
        copy.automation.autoActivateBundleIDs = nil
        copy.automation.autoActivateControllers = nil
        if let data = try? JSONEncoder().encode(copy),
           var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            dict["id"] = UUID().uuidString
            if let patched = try? JSONSerialization.data(withJSONObject: dict),
               let final = try? JSONDecoder().decode(Preset.self, from: patched) {
                savePreset(final)
                // A copy of an import not yet confirmed waits for review too.
                if isUnreviewedImport(preset.id) { markUnreviewedImport(final.id) }
                // And a copy of a preset made before 1.6 is still offered its rows.
                LegacyRowCheck.carry(from: preset.id, to: final.id)
                return final
            }
        }
        // Fallback (round-trip failed): the init mints a fresh id, but cannot
        // carry the fields it does not list.
        let fallback = Preset(name: copy.name, tag: copy.tag, joysticks: copy.joysticks,
                              filename: copy.filename, isActive: false, groupID: copy.groupID)
        savePreset(fallback)
        if isUnreviewedImport(preset.id) { markUnreviewedImport(fallback.id) }
        LegacyRowCheck.carry(from: preset.id, to: fallback.id)
        return fallback
    }

    // MARK: - Reordering

    func movePresets(from source: IndexSet, to destination: Int) {
        let valid = IndexSet(source.filter { $0 >= 0 && $0 < presets.count })
        guard !valid.isEmpty else { return }
        presets.move(fromOffsets: valid, toOffset: min(max(destination, 0), presets.count))
    }

    // MARK: - Activation

    func activatePreset(_ preset: Preset) {
        // Suppress the "deactivated" announcement so a preset switch only
        // announces the activation, not both halves of the swap.
        deactivateAll(announce: false)
        activePresetId = preset.id
        lastActivatedPresetId = preset.id
        noteRecent(preset.id)
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index].isActive = true
        }
        // Persist active preset to the recovery sentinel so a crash here
        // doesn't lose the user's place. Called synchronously (not in a
        // detached Task) so deactivateAll's nil above and this preset.id record
        // in deterministic order; two unstructured Tasks could reorder and
        // leave the sentinel stuck at nil while a preset is actually active.
        CrashRecoveryService.shared.recordActivePreset(preset.id)
        // Said honestly when Accessibility is off: the preset runs, but
        // macOS drops its keys and clicks.
        if preset.needsAccessibility && !AccessibilityPermissionService.shared.isTrusted {
            let overridePane = AccessibilityPermissionService.usesProtectionOverride
            AccessibilityNotification.Announcement(preset.needsAccessibilityOnlyForVirtualController
                ? (overridePane ? String(localized: "\(preset.shownName) started, but InputConfig is not allowed in System Settings, so macOS does not make its virtual controller")
                                : String(localized: "\(preset.shownName) started, but Accessibility is off, so macOS does not make its virtual controller"))
                : (overridePane ? String(localized: "\(preset.shownName) started, but InputConfig is not allowed in System Settings, so its keys and clicks are blocked")
                                : String(localized: "\(preset.shownName) started, but Accessibility is off, so its keys and clicks are blocked"))).post()
        } else {
            AccessibilityNotification.Announcement(String(localized: "Activated preset \(preset.shownName)")).post()
        }
    }

    func deactivateAll(announce: Bool = true) {
        let wasActive = activePresetId != nil
        activePresetId = nil
        // Only rewrite presets that are actually active. Writing isActive=false
        // on every preset copy-on-write-copied the whole library on each switch;
        // in practice at most one preset is active.
        for i in presets.indices where presets[i].isActive {
            presets[i].isActive = false
        }
        CrashRecoveryService.shared.recordActivePreset(nil)
        if announce && wasActive {
            AccessibilityNotification.Announcement(String(localized: "Presets deactivated")).post()
        }
    }

    func togglePreset(_ preset: Preset) {
        if preset.isActive {
            deactivateAll()
        } else {
            activatePreset(preset)
        }
    }

    // MARK: - Import / Export

    /// One row in the import review sheet. Either a parsed preset
    /// (which the user can rename before confirming) or a parse error
    /// (which the sheet shows verbatim). The URL is kept for re-read /
    /// "Show in Finder" actions.
    /// The sidebar's Import and a file dropped on the Dock both come here:
    /// a text file that is a macro, not a preset, gets its own message in
    /// the review sheet, and the rest go to the importer.
    func previewImportsOrMacroText(from urls: [URL]) {
        var presetURLs: [URL] = []
        for url in urls {
            if Self.isMacroTextFile(url) {
                importReviewQueue.append(ImportPreview(
                    url: url, filename: url.lastPathComponent,
                    nameDraft: (url.lastPathComponent as NSString).deletingPathExtension,
                    preset: nil,
                    errorMessage: String(localized: "This is a macro, not a preset. Open a row, switch Show steps as to Text and paste it.")))
            } else {
                presetURLs.append(url)
            }
        }
        if !presetURLs.isEmpty { previewImports(from: presetURLs) }
    }

    /// A readable text file whose first lines are macro text (never JSON,
    /// which stays a preset file).
    private static func isMacroTextFile(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= PresetStore.maxImportBytes,
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return false }
        guard let first = text.first(where: { !$0.isWhitespace }), first != "{", first != "[" else { return false }
        return MacroText.looksLikeMacro(text)
    }

    struct ImportPreview: Identifiable {
        let id = UUID()
        let url: URL
        let filename: String
        /// Editable name shown in the review sheet. Pre-populated from
        /// the parsed preset's name, or the filename minus extension
        /// for files we couldn't parse.
        var nameDraft: String
        /// Parsed preset value. Mutated when the user types into the
        /// rename field. nil when the file failed to parse.
        var preset: Preset?
        /// Specific failure message when preset is nil.
        var errorMessage: String?
        /// Whether this is a parseable file the user accepted.
        var isImportable: Bool { preset != nil }
        /// Said on the row when part of the file could not be read.
        var warning: String? = nil
        /// Remove outputs that open apps, URLs, or Shortcuts on import. On
        /// by default: a shared file should not open things on a first press
        /// before its new owner has looked at it.
        var removeOpeners = true
        /// Turn off hiding, confining and recentering the pointer, the
        /// speed multipliers and drive mode on import. Off by default: they
        /// are part of how a preset plays and harm nothing, so they come in
        /// as shared, named on the review row and again before the first start.
        var removePointerSettings = false

        /// What import leaves out that the file carries (its keyboard
        /// shortcut, the apps that switch to it, the app or website it opens
        /// when started), said on the review row so none of it goes quietly.
        var droppedLine: String? {
            guard let p = preset else { return nil }
            var parts: [String] = []
            if let hotKey = p.activateHotKey { parts.append(String(localized: "its keyboard shortcut (\(hotKey.displayString))")) }
            let apps = p.automation.autoActivateBundleIDs?.count ?? 0
            if apps > 0 {
                parts.append(apps == 1 ? String(localized: "switching to it when its app comes to the front")
                             : String(localized: "switching to it when its \(apps) apps come to the front"))
            }
            let pads = p.automation.autoActivateControllers?.count ?? 0
            if pads > 0 {
                parts.append(pads == 1 ? String(localized: "switching to it when its controller connects")
                             : String(localized: "switching to it when one of its \(pads) controllers connects"))
            }
            if !p.automation.launchAppPath.isEmpty || !p.automation.launchURL.isEmpty {
                parts.append(String(localized: "the app or website it opens when started"))
            }
            guard !parts.isEmpty else { return nil }
            let list = ListFormatter.localizedString(byJoining: parts)
            return String(localized: "Not brought in: \(list). Set them again in the preset if you want them.")
        }

        /// One line per output that opens something or types text, for the
        /// review row.
        /// Every one of them in full, then the Lock Screen and preset
        /// switching outputs, then every macro with all of its steps, so
        /// nothing a shared preset does is left off the review.
        var automationLines: [String] {
            guard let p = preset else { return [] }
            return PresetStore.reviewLines(for: p)
        }
        var hasOpeners: Bool {
            guard let p = preset else { return false }
            return p.automationOutputs.contains(where: \.opensSomething) || p.hasSpotlightChord
        }
        var pointerLine: String? { preset?.importPointerLine }
    }

    /// The keys a preset holds back go first, then `pointer` (the first
    /// start's pointer line), as the alert shows twelve lines and cut the
    /// two that reach every app.
    nonisolated static func reviewLines(for p: Preset, pointer: String? = nil) -> [String] {
        // Virtual Controller steps by this preset's controller, not by the
        // one whose page was drawn last.
        let shown = GameControllerControl.shownKind
        GameControllerControl.shownKind = p.virtualControllerKind ?? .xbox
        defer { GameControllerControl.shownKind = shown }
        var first: [String] = []
        // Typing in every app does only the rows' outputs from the first
        // start. A key held back only with its chord is named with it.
        let chords = MappingEngine.keyBlockChords(in: p)
        let held = chords.keys.sorted().flatMap { code -> [String] in
            let key = KeyCodeMap.name(for: code)
            // Every chord row on the key, or the key alone when any row
            // holds it back on every press.
            guard let lists = chords[code], !lists.contains(where: \.isEmpty) else { return [key] }
            return lists.map { chord in
                chord.allSatisfy({ $0.type == .extKey })
                    ? (chord.map { KeyCodeMap.name(for: $0.index) } + [key]).joined(separator: " + ") : key
            }
        }
        if !held.isEmpty {
            first.append(String(localized: "Holds back these keys from other apps: \(ListFormatter.localizedString(byJoining: held))"))
        }
        if let pointer { first.append(pointer) }
        var lines = p.automationOutputs.map(\.importReviewLine)
        if p.hasCommandSpaceChord { lines.append(String(localized: "Opens Spotlight with Command Space")) }
        lines += p.allOutputs.filter(\.isNotableOnImport).map(\.importReviewLine)
        lines += p.importMacroLines
        return first + lines
    }

    // MARK: - Imported presets not yet started

    /// Imported presets that have never been started. The first start asks
    /// first and says what the preset does, so a shared file cannot type or
    /// open things on its first press without its new owner having looked.
    static let unreviewedKey = "InputConfig.unreviewedImports"

    /// A preset that opens things or starts itself (a system-wide shortcut,
    /// auto-switch) waits for its first start from its page after a restore.
    static func needsFirstStartReview(_ preset: Preset) -> Bool {
        !preset.automation.launchAppPath.isEmpty || !preset.automation.launchURL.isEmpty
            || !(preset.automation.autoActivateBundleIDs ?? []).isEmpty || !preset.automationOutputs.isEmpty
            || !(preset.automation.autoActivateControllers ?? []).isEmpty
            || preset.activateHotKey != nil
    }

    func markUnreviewedImport(_ id: UUID) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: Self.unreviewedKey) ?? [])
        ids.insert(id.uuidString)
        UserDefaults.standard.set(Array(ids), forKey: Self.unreviewedKey)
    }

    func isUnreviewedImport(_ id: UUID) -> Bool {
        (UserDefaults.standard.stringArray(forKey: Self.unreviewedKey) ?? []).contains(id.uuidString)
    }

    func markReviewed(_ id: UUID) {
        let ids = (UserDefaults.standard.stringArray(forKey: Self.unreviewedKey) ?? []).filter { $0 != id.uuidString }
        UserDefaults.standard.set(ids, forKey: Self.unreviewedKey)
    }

    /// Asks before an imported preset's first start. True to go ahead.
    /// Started by something other than the person at the Mac (a controller
    /// button, a hotkey), it does not start and the log says why.
    func confirmFirstStart(_ preset: Preset, background: Bool) -> Bool {
        guard isUnreviewedImport(preset.id) else { return true }
        guard !background else {
            ActivityLog.shared.warning("Presets", "\(preset.name) was imported and has not been started yet; start it from its page once to confirm it")
            let said = String(localized: "\(preset.shownName) was imported and has not been started yet. Start it once from its page to confirm it.")
            AccessibilityNotification.Announcement(said).post()
            // Seen too: a shortcut that does nothing looks broken otherwise.
            StatusHUD.shared.show(said, seconds: 8)
            return false
        }
        let lines = Self.reviewLines(for: preset, pointer: preset.importPointerLine)
        let alert = NSAlert()
        alert.messageText = String(localized: "Start \(preset.shownName)?")
        // A preset that posts nothing and only presses its virtual
        // controller says so, not keys and clicks.
        let padOnly = preset.needsAccessibilityOnlyForVirtualController
        alert.informativeText = String(localized: "You imported this preset and have not started it before. ")
            + (lines.isEmpty
               ? (padOnly ? String(localized: "It presses its virtual controller from its rows; nothing in it opens apps, websites or Shortcuts, or types text.")
                  : String(localized: "It sends keys and clicks from its rows; nothing in it opens apps, websites or Shortcuts, or types text."))
               : (padOnly ? String(localized: "Besides pressing its virtual controller, it does this:\n\n")
                  : String(localized: "Besides its keys and clicks, it does this:\n\n")) + lines.prefix(12).joined(separator: "\n")
                 + (lines.count > 12 ? String(localized: "\nand \(lines.count - 12) more; open it in the editor to see them all.") : ""))
        alert.addButton(withTitle: String(localized: "alert.startPreset", defaultValue: "Start", comment: "Alert button that starts the preset (a verb)"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        // Escape by hand: AppKit gives it to Cancel only when the title is
        // its own word for Cancel, which some translations are not.
        alert.buttons[1].keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)  // in front, so the keyboard and VoiceOver reach it
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        markReviewed(preset.id)
        return true
    }

    // MARK: - Presets that hold the pointer

    /// Something a preset does to the pointer or the mouse while it runs
    /// that could leave someone unable to reach the Mac.
    enum PointerRestriction: String {
        case confine, recenter, hide, mouseButtons
    }

    /// The preset's restrictions, each with whether it comes from the
    /// Settings utilities that apply to every preset.
    @MainActor
    static func pointerRestrictions(for preset: Preset) -> [(kind: PointerRestriction, everyPreset: Bool)] {
        let a = preset.automation
        let g = CursorGuardService.shared
        var out: [(kind: PointerRestriction, everyPreset: Bool)] = []
        if a.confineCursor || g.edgeConfineEnabled { out.append((.confine, !a.confineCursor)) }
        if a.autoRecenterCursor || g.autoRecenterEnabled { out.append((.recenter, !a.autoRecenterCursor)) }
        if a.hideCursorWhileActive || g.hideCursorWhileEngineRunning { out.append((.hide, !a.hideCursorWhileActive)) }
        // The buttons the engine really blocks, not every row once ticked.
        if !MappingEngine.blockedMouseButtons(in: preset).isEmpty { out.append((.mouseButtons, false)) }
        return out
    }

    /// The restrictions in words. Empty when nothing of the kind is on.
    @MainActor
    static func restrictionLines(for preset: Preset) -> [String] {
        let everyPreset = String(localized: " (on for every preset in Settings, Advanced, Gaming utilities)")
        return pointerRestrictions(for: preset).map { r in
            let line: String
            switch r.kind {
            case .confine:
                line = String(localized: "Keeps the pointer away from the screen edges, so the menu bar, the Dock and hot corners are out of reach")
            case .recenter:
                let ms = r.everyPreset ? CursorGuardService.shared.recenterIntervalMs : preset.automation.autoRecenterIntervalMs
                let seconds = ms / 1000
                line = seconds == 1
                    ? String(localized: "Moves the pointer back to the middle of the screen every second")
                    : String(localized: "Moves the pointer back to the middle of the screen every \(seconds.formatted(.number.precision(.fractionLength(0...2)))) seconds")
            case .hide:
                line = String(localized: "Hides the pointer")
            case .mouseButtons:
                line = String(localized: "Your mouse's middle or side buttons do only what this preset's rows say")
            }
            return line + (r.everyPreset ? everyPreset : "")
        }
    }

    /// Every way to stop a running preset right now, from the person's own
    /// Emergency Stop settings and the preset's own stop rows.
    @MainActor
    static func stopLines(for preset: Preset) -> [String] {
        let stop = EmergencyStopService.shared
        var lines: [String] = []
        if stop.isEnabled, stop.isRegistered {
            // The chord's words too: VoiceOver drops a lone "." or ":".
            lines.append(String(localized: "Press \(stop.spec.displayString) (\(stop.spec.spokenString))") + stop.voiceOverChordNote)
        }
        if stop.controllerHoldEnabled {
            func short(_ index: Int) -> String { EmergencyStopService.holdButtonName(index, short: true) }
            let names = stop.holdNeedsStart
                ? LocalizedList.and([short(stop.controllerButton), short(EmergencyStopService.startButton)])
                : short(stop.controllerButton)
            lines.append((stop.holdSeconds == 1
                ? String(localized: "Hold \(names) on the controller for 1 second")
                : String(localized: "Hold \(names) on the controller for \(stop.holdSeconds.formatted(.number.precision(.fractionLength(0...1)))) seconds"))
                + stop.accessControllerHoldNote)
        }
        for group in preset.joysticks {
            for b in group.bindings where b.outputs.contains(where: { $0.type == .appAction && $0.appActionKind == .emergencyStop }) {
                // The whole chord: "Press R1" for an L1 + R1 row did nothing.
                let name = (b.modifiers + [b.input]).map { ButtonNames.inputName($0, family: preset.buttonFamily) }.joined(separator: " + ")
                lines.append(String(localized: "Press \(name), this preset's Emergency Stop row"))
            }
        }
        // The window's Emergency Stop button opens its settings; Deactivate
        // stops. A pointer held at the middle, hidden or kept off the edges
        // is free again once InputConfig is in front, which the line says.
        let held = pointerRestrictions(for: preset).contains { $0.kind != .mouseButtons }
        let free = held ? String(localized: " (switch to InputConfig first; the pointer is free there)") : ""
        lines.append(String(localized: "Click Deactivate on the preset in InputConfig's window") + free)
        if (UserDefaults.standard.object(forKey: MenuBarController.defaultsKey) as? Bool) ?? true {
            lines.append(String(localized: "Click Emergency Stop in InputConfig's menu bar icon") + free)
        }
        return lines
    }

    /// One restriction in a few words, for the warning panel.
    @MainActor
    static func shortRestrictionLine(_ kind: PointerRestriction, preset: Preset, everyPreset: Bool) -> String {
        switch kind {
        case .confine: return String(localized: "Keeps the pointer off the screen edges")
        case .recenter:
            let ms = everyPreset ? CursorGuardService.shared.recenterIntervalMs : preset.automation.autoRecenterIntervalMs
            let seconds = ms / 1000
            return seconds == 1
                ? String(localized: "Moves the pointer to the middle every second")
                : String(localized: "Moves the pointer to the middle every \(seconds.formatted(.number.precision(.fractionLength(0...2)))) seconds")
        case .hide: return String(localized: "Hides the pointer")
        case .mouseButtons: return String(localized: "Middle and side mouse buttons do only this preset's rows")
        }
    }

    /// Every way to stop, as a key or a button and a few words.
    @MainActor
    static func shortStopItems(for preset: Preset) -> [(key: String, label: String)] {
        let stop = EmergencyStopService.shared
        var items: [(key: String, label: String)] = []
        if stop.isEnabled, stop.isRegistered {
            items.append((stop.spec.displayString, String(localized: "Emergency Stop")))
        }
        if stop.controllerHoldEnabled {
            func short(_ index: Int) -> String { EmergencyStopService.holdButtonName(index, short: true) }
            let names = stop.holdNeedsStart
                ? [short(stop.controllerButton), short(EmergencyStopService.startButton)].joined(separator: " + ")
                : short(stop.controllerButton)
            items.append((names, String(localized: "Hold for \(stop.holdSeconds.formatted(.number.precision(.fractionLength(0...1)))) s")))
        }
        for group in preset.joysticks {
            for b in group.bindings where b.outputs.contains(where: { $0.type == .appAction && $0.appActionKind == .emergencyStop }) {
                items.append(((b.modifiers + [b.input]).map { ButtonNames.inputName($0, family: preset.buttonFamily) }.joined(separator: " + "),
                              String(localized: "This preset's stop row")))
            }
        }
        items.append((String(localized: "Deactivate"), String(localized: "In InputConfig's window")))
        if (UserDefaults.standard.object(forKey: MenuBarController.defaultsKey) as? Bool) ?? true {
            items.append((String(localized: "Emergency Stop"), String(localized: "In the menu bar icon")))
        }
        return items
    }

    /// The warning's title and text.
    static func restrictiveStartText(_ preset: Preset, restrictions: [String], stops: [String]) -> (title: String, body: String) {
        (String(localized: "\(preset.shownName) takes over the pointer"),
         String(localized: "While it runs, this preset:") + "\n"
            + restrictions.map { "\u{2022} " + $0 }.joined(separator: "\n")
            + "\n\n" + String(localized: "To stop it at any time:") + "\n"
            + stops.map { "\u{2022} " + $0 }.joined(separator: "\n"))
    }

    /// The restrictions each preset's warning was seen with "Don't show
    /// this again", by kind, so a language change or a smaller set does not
    /// ask again and a new kind does.
    static let restrictionWarningKey = "InputConfig.pointerRestrictionsSeen"

    /// Before a person starts a preset that holds the pointer, says what it
    /// will do and how to stop it, so nobody is surprised or stuck. True to
    /// go ahead. Started by something other than the person at the Mac (a
    /// hotkey, auto-switch, a controller button) it starts without asking,
    /// as an alert would pull focus from the game, and the log says how to stop.
    @MainActor
    func confirmRestrictiveStart(_ preset: Preset, background: Bool) -> Bool {
        let kinds = Set(Self.pointerRestrictions(for: preset).map(\.kind.rawValue))
        guard !kinds.isEmpty else { return true }
        var seen = UserDefaults.standard.dictionary(forKey: Self.restrictionWarningKey) as? [String: [String]] ?? [:]
        if kinds.isSubset(of: Set(seen[preset.id.uuidString] ?? [])) { return true }
        let stops = Self.stopLines(for: preset)
        if background {
            ActivityLog.shared.info("Presets", "\(preset.name) holds the pointer while it runs; to stop it: " + stops.joined(separator: "; "))
            return true
        }
        let text = Self.restrictiveStartText(preset, restrictions: Self.restrictionLines(for: preset), stops: stops)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text.title
        // Short lines with a symbol each, and the ways to stop as keys and
        // buttons, rather than two long paragraphs of bullets. VoiceOver
        // reads the full text from the panel's label.
        alert.informativeText = ""
        let panel = NSHostingView(rootView: RestrictionWarningPanel(
            restrictions: Self.pointerRestrictions(for: preset).map { r in
                (r.kind, Self.shortRestrictionLine(r.kind, preset: preset, everyPreset: r.everyPreset), r.everyPreset)
            },
            stops: Self.shortStopItems(for: preset),
            fullText: text.body))
        panel.frame = NSRect(origin: .zero, size: panel.fittingSize)
        alert.accessoryView = panel
        alert.addButton(withTitle: String(localized: "alert.startPreset", defaultValue: "Start", comment: "Alert button that starts the preset (a verb)"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        // Escape by hand: AppKit gives it to Cancel only when the title is
        // its own word for Cancel, which some translations are not.
        alert.buttons[1].keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't show this again for this preset")
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if alert.suppressionButton?.state == .on {
            seen[preset.id.uuidString] = Array(kinds).sorted()
            UserDefaults.standard.set(seen, forKey: Self.restrictionWarningKey)
        }
        return true
    }

    /// Sheet-driven state: a non-empty array opens the review sheet.
    /// Reset to empty on dismiss / cancel / completion.
    @Published var importReviewQueue: [ImportPreview] = []

    /// Pull the human-readable description out of a DecodingError so
    /// the import alert can say exactly which field failed (e.g.
    /// "joysticks: expected array, got number").
    private func describe(_ error: Error) -> String {
        guard let de = error as? DecodingError else { return error.localizedDescription }
        switch de {
        case .typeMismatch(_, let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? ctx.debugDescription
                                 : "\(path): \(ctx.debugDescription)"
        case .valueNotFound(_, let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return String(localized: "\(path): value not found")
        case .keyNotFound(let key, _):
            return String(localized: "missing field '\(key.stringValue)'")
        case .dataCorrupted(let ctx):
            return ctx.debugDescription
        @unknown default:
            return de.localizedDescription
        }
    }

    /// Read each URL and produce a preview (parsed preset OR error
    /// message). Does NOT touch the on-disk preset list - the user
    /// has to confirm via `commitImportPreviews(_:)` first. Drives the
    /// ImportReviewSheet.
    ///
    /// SwiftUI's fileImporter hands us security-scoped URLs. The app
    /// is sandboxed, so reading them with plain `Data(contentsOf:)`
    /// silently fails with "permission denied" unless we claim the
    /// security scope first. Pair every `startAccessing` with a
    /// matched `stop`.
    func previewImports(from urls: [URL]) {
        var previews: [ImportPreview] = []
        for url in urls {
            let filename = url.lastPathComponent
            let baseName = (filename as NSString).deletingPathExtension
            let scopedAccess = url.startAccessingSecurityScopedResource()
            defer {
                if scopedAccess { url.stopAccessingSecurityScopedResource() }
            }
            func failed(_ message: String) {
                previews.append(ImportPreview(url: url, filename: filename, nameDraft: baseName,
                                              preset: nil, errorMessage: message))
            }
            // A preset file is a few hundred kilobytes at most; anything
            // far larger is not one, and reading it would stall the app.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= Self.maxImportBytes else {
                failed(String(localized: "This file is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)), too large to be a preset."))
                continue
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                failed(String(localized: "Couldn't read file: \(error.localizedDescription)"))
                continue
            }
            // A whole-library backup is restored in Settings, not imported
            // as a preset.
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               object["schemaVersion"] != nil, object["presets"] is [Any] {
                failed(String(localized: "This is a whole InputConfig backup, not a preset. A backup replaces settings and adds presets without review, so restore only one you made yourself, in Settings, Advanced, Restore from Backup."))
                continue
            }
            // No preset nests this deep, and reading one that does holds
            // the app for seconds: refused before either decode below.
            if JSONValue.nestsTooDeep(data) {
                failed(String(localized: "InputConfig cannot read this preset file. It may be from a newer version: update InputConfig, or ask for the file again.")
                       + "\n\n" + String(localized: "Details: \(describe(JSONValue.nestingError))"))
                continue
            }
            // Try modern Preset codable shape first.
            JoystickMapping.droppedRowsDuringDecode = 0
            JoystickMapping.keptRowsDuringDecode = 0
            do {
                var preset = try JSONDecoder().decode(Preset.self, from: data)
                preset.filename = Preset.generateFilename()
                var preview = ImportPreview(url: url, filename: filename,
                                            nameDraft: preset.name.isEmpty ? baseName : preset.name,
                                            preset: preset, errorMessage: nil)
                let unreadable = JoystickMapping.droppedRowsDuringDecode + JoystickMapping.keptRowsDuringDecode
                    + preset.unreadableJoysticks.count
                let readable = preset.joysticks.reduce(0) { $0 + $1.bindings.count }
                if unreadable > 0 && readable == 0 {
                    preview.preset = nil
                    preview.errorMessage = String(localized: "None of this file's rows could be read. It may come from a newer version of InputConfig, or it is missing fields such as row ids.")
                } else if unreadable > 0 {
                    preview.warning = unreadable == 1
                        ? String(localized: "1 row could not be read (made by a newer version of InputConfig, or edited by hand) and is left out of the import.")
                        : String(localized: "\(unreadable) rows could not be read (made by a newer version of InputConfig, or edited by hand) and are left out of the import.")
                }
                previews.append(preview)
                continue
            } catch let decodeError {
                // Try legacy text-based preset format before giving up.
                if var legacy = Preset.fromLegacyJSON(data, filename: Preset.generateFilename()) {
                    legacy.filename = Preset.generateFilename()
                    previews.append(ImportPreview(url: url, filename: filename,
                                                  nameDraft: legacy.name.isEmpty ? baseName : legacy.name,
                                                  preset: legacy, errorMessage: nil))
                    continue
                }
                let isSyntaxError: Bool
                if let de = decodeError as? DecodingError, case .dataCorrupted = de {
                    isSyntaxError = true
                } else {
                    isSyntaxError = false
                }
                failed(isSyntaxError
                       ? String(localized: "Invalid JSON. Open the file in a text editor and check for missing braces, quotes, or commas.")
                       : String(localized: "InputConfig cannot read this preset file. It may be from a newer version: update InputConfig, or ask for the file again.")
                         + "\n\n" + String(localized: "Details: \(describe(decodeError))"))
            }
        }
        JoystickMapping.droppedRowsDuringDecode = 0
        JoystickMapping.keptRowsDuringDecode = 0
        // A second batch while the sheet is open joins the first instead
        // of replacing it unseen.
        importReviewQueue += previews
    }

    /// Largest file the importer will read.
    static let maxImportBytes = 5 * 1024 * 1024
    /// A backup holds the whole library with every preset's history and
    /// regions, so Export writes far more than one preset; this is the
    /// size past which a file is not a backup at all.
    static let maxBackupBytes = 64 * 1024 * 1024

    /// Commit the user's reviewed selections. Each importable preview is
    /// saved under a fresh identity, made safe for the library (see
    /// `Preset.sanitizedForImport`). Returns the new presets' ids, in order,
    /// so the sidebar can select the first.
    @discardableResult
    func commitImportPreviews(_ previews: [ImportPreview]) -> [UUID] {
        var saved: [UUID] = []
        for preview in previews {
            guard let parsed = preview.preset else { continue }
            // Fresh identity, so an import can never overwrite (and then
            // lose on next launch) a local preset sharing the decoded id.
            var preset = parsed.withNewIdentity().sanitizedForImport(removingOpeners: preview.removeOpeners,
                                                                                removingPointerSettings: preview.removePointerSettings)
            // A file written before 1.6: the same upgrades the library got,
            // and its Switch and 8BitDo rows offered the fix when that pad
            // connects.
            let older = parsed.writtenByFormatVersion < 2
            if older { preset = Self.upgradedFrom15(preset) }
            let trimmed = preview.nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { preset.name = trimmed }
            clearConflictingHotKey(&preset)
            // A folder from the Mac it came from is no folder here: kept, Move
            // Up and Down saw no neighbors and a launch moved it unasked.
            if let g = preset.groupID, !groups.contains(where: { $0.id == g }) { preset.groupID = nil }
            savePreset(preset)
            markUnreviewedImport(preset.id)
            if older { Self.rememberOlderRows([preset]) }
            saved.append(preset.id)
        }
        importReviewQueue.removeAll { done in previews.contains { $0.id == done.id } }
        return saved
    }

    /// An imported or restored preset's shortcut is dropped when another
    /// preset or the Emergency Stop already uses it: it would take that
    /// shortcut over, and the Emergency Stop must always stop.
    private func clearConflictingHotKey(_ preset: inout Preset, againstStop: Bool = true) {
        guard let key = preset.activateHotKey else { return }
        let stop = EmergencyStopService.shared
        if presets.contains(where: { $0.id != preset.id && $0.activateHotKey == key })
            || (againstStop && stop.isEnabled && stop.spec == key) {
            preset.activateHotKey = nil
        }
    }

    /// Take a preset's shortcut away when it is the Emergency Stop's chord.
    /// Run after a backup restore set the stop chord.
    /// Returns the shown names of the presets that lost their shortcut, so
    /// the caller can say so.
    @discardableResult
    func clearHotKeysClaimedByEmergencyStop() -> [String] {
        let stop = EmergencyStopService.shared
        guard stop.isEnabled else { return [] }
        var cleared: [String] = []
        for i in presets.indices where presets[i].activateHotKey == stop.spec {
            presets[i].activateHotKey = nil
            savePresetToDisk(presets[i])
            cleared.append(presets[i].shownName)
            ActivityLog.shared.warning("Presets", "\(presets[i].name) lost its shortcut: the Emergency Stop uses the same keys again")
        }
        // Let go of those chords now, so the stop can take its chord at once.
        PresetHotKeyService.shared.sync(with: presets)
        return cleared
    }

    /// Discard the pending review without saving anything.
    func cancelImportReview() {
        importReviewQueue = []
    }

    /// False when the file could not be written, so the caller can say so.
    @discardableResult
    func exportPresetToFile(_ preset: Preset, to url: URL) -> Bool {
        // Lossless native encode (matching Share), NOT the legacy string form.
        // toLegacyJSON serializes only input->output tokens and silently drops
        // deadzones, curves, macros, haptics, and the entire driveConfig, so an
        // exported "backup" quietly lost the user's real configuration. Import
        // decodes native Preset JSON first (falling back to legacy), so this
        // round-trips cleanly.
        // Device fingerprints stay on this Mac.
        var copy = preset.withoutDisplayPins()
        for g in copy.joysticks.indices { copy.joysticks[g].deviceFingerprint = nil }
        guard let data = try? JSONEncoder().encode(copy) else { return false }
        do { try data.write(to: url, options: .atomic) } catch { return false }
        return true
    }

    // MARK: - Conversion

    func convertPreset(_ preset: Preset, from source: ControllerType, to destination: ControllerType) -> Preset {
        // A new preset beside the original. Keeping the id made the copy
        // replace the original in the library and left its file orphaned.
        var converted = ControllerType.convert(preset: preset, from: source, to: destination).withNewIdentity()
        // A new preset beside the original: the shortcut and auto-switch
        // apps stay with the original.
        converted.activateHotKey = nil
        converted.automation.autoActivateBundleIDs = nil
        converted.automation.autoActivateControllers = nil
        converted.name = "\(preset.shownName.withoutRTLMark) (\(destination.displayName))"
        converted.sortOrder = nil
        // Rows moved to the other pad's positions are named that pad's way.
        // The family moves in ControllerType.convert, for the editor too.
        savePreset(converted)
        if isUnreviewedImport(preset.id) { markUnreviewedImport(converted.id) }
        return converted
    }
}

/// The warning before a preset that holds the pointer starts: what it does,
/// one short line each, then every way to stop it as a key and a few words.
struct RestrictionWarningPanel: View {
    let restrictions: [(PresetStore.PointerRestriction, String, Bool)]
    let stops: [(key: String, label: String)]
    /// The whole warning in words, for VoiceOver.
    let fullText: String

    private func symbol(_ kind: PresetStore.PointerRestriction) -> String {
        switch kind {
        case .confine: return "rectangle.inset.filled"
        case .recenter: return "scope"
        case .hide: return "eye.slash"
        case .mouseButtons: return "computermouse"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(restrictions.enumerated()), id: \.offset) { _, r in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol(r.0))
                            .foregroundStyle(.orange)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(r.1)
                            if r.2 {
                                Text("On for every preset in Settings")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Divider()
            Text("To stop it")
                .font(.callout.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                ForEach(Array(stops.enumerated()), id: \.offset) { _, item in
                    GridRow {
                        Text(item.key)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.18), lineWidth: 0.5))
                        Text(item.label)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("The pointer is free whenever InputConfig is in front.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .frame(width: 330, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(fullText)
    }
}

/// One file read and decoded by PresetStore.decodeFiles.
struct PresetFileDecode<T> {
    /// The bytes, when the file could be read.
    let data: Data?
    let result: Result<T, Error>
    /// Rows the decode dropped or kept raw.
    let counts: RowDecodeCounts
}

/// PresetStore.decodeFiles' results, one slot per file. Each slot is written
/// once, under `lock`, by the thread that decoded that file, and read on the
/// calling thread after concurrentPerform has returned.
private final class PresetDecodeSlots<T>: @unchecked Sendable {
    let lock = NSLock()
    var items: [PresetFileDecode<T>?]
    init(count: Int) { items = Array(repeating: nil, count: count) }
}
