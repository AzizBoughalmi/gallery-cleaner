// v3 review decisions: a keep/delete mark and a "reviewed" flag per photo, saved on disk (see docs/V3_SPEC.md).
// Stored per photo, not per group, because groups change with the threshold and time window. No UI here.

import Foundation

struct Decisions: Equatable {
    enum Mark: String, Codable { case keep, delete }

    struct Entry: Codable, Equatable {
        var mark: Mark?        // nil = follow the suggestion
        var reviewed = false   // the user confirmed the group this photo was in
    }

    private(set) var entries: [String: Entry] = [:]  // keyed by PHAsset.localIdentifier

    /// The explicit mark, or the suggestion: the keeper and protected photos are kept, the others deleted.
    func mark(_ member: Int, in group: PhotoGroup, _ items: [ScanItem]) -> Mark {
        if let mark = entries[items[member].id]?.mark { return mark }
        return member == group.keeper || items[member].isProtected ? .keep : .delete
    }

    func deleteCount(_ group: PhotoGroup, _ items: [ScanItem]) -> Int {
        group.members.filter { mark($0, in: group, items) == .delete }.count
    }

    /// Done = every member is reviewed. A regroup that adds an unreviewed photo makes the group "to review" again.
    func isDone(_ group: PhotoGroup, _ items: [ScanItem]) -> Bool {
        group.members.allSatisfy { entries[items[$0].id]?.reviewed == true }
    }

    func isInBasket(_ id: String) -> Bool {
        entries[id].map { $0.reviewed && $0.mark == .delete } ?? false
    }

    /// Photos the user confirmed for deletion, whatever group they are in now. Unreviewed groups add nothing.
    var basket: [String] {
        entries.filter { $0.value.reviewed && $0.value.mark == .delete }.map(\.key)
    }

    mutating func set(_ mark: Mark, for id: String) {
        entries[id, default: Entry()].mark = mark
    }

    mutating func toggle(_ member: Int, in group: PhotoGroup, _ items: [ScanItem]) {
        set(mark(member, in: group, items) == .keep ? .delete : .keep, for: items[member].id)
    }

    /// Makes `member` the only keeper. Protected photos stay kept.
    mutating func makeKeeper(_ member: Int, in group: PhotoGroup, _ items: [ScanItem]) {
        for m in group.members {
            set(m == member || items[m].isProtected ? .keep : .delete, for: items[m].id)
        }
    }

    /// Freezes the current (possibly suggested) marks and marks every member reviewed.
    mutating func accept(_ group: PhotoGroup, _ items: [ScanItem]) {
        for m in group.members {
            entries[items[m].id] = Entry(mark: mark(m, in: group, items), reviewed: true)
        }
    }

    mutating func keepAll(_ group: PhotoGroup, _ items: [ScanItem]) {
        for m in group.members {
            entries[items[m].id] = Entry(mark: .keep, reviewed: true)
        }
    }

    mutating func remove(_ ids: some Sequence<String>) {
        for id in ids { entries[id] = nil }
    }

    // MARK: File

    private static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("decisions.plist")

    static func load() -> Decisions {
        guard let data = try? Data(contentsOf: url),
              let entries = try? PropertyListDecoder().decode([String: Entry].self, from: data) else { return Decisions() }
        return Decisions(entries: entries)
    }

    func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.url, options: .atomic)
    }
}
