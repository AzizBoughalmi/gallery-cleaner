// v2 grouping: turns scanned photos (date-sorted CLS embeddings) into groups of similar photos,
// and suggests which photo of each group to keep. Pure logic, no UIKit/PhotoKit (see docs/V2_SPEC.md).

import Accelerate
import Foundation

struct ScanItem {
    let id: String           // PHAsset.localIdentifier
    let date: Date           // creationDate (or modificationDate if missing)
    let cls: [Float]         // L2-normalized CLS embedding, so cosine = dot product
    let aesthetic: Float     // AestheticHead score: higher = better looking (only meaningful within a group)
    let isFavorite: Bool
    let isEdited: Bool
    let isBurstPick: Bool    // the frame the user picked in a burst
    let isInUserAlbum: Bool  // in an album the user made
    let pixels: Int          // pixelWidth * pixelHeight

    /// Never pre-marked for deletion (v3), even when it isn't the suggested keeper.
    var isProtected: Bool { isFavorite || isEdited || isInUserAlbum }
}

struct PhotoGroup: Identifiable {
    let members: [Int]       // indices into the scanned items, in date order
    let keeper: Int          // suggested photo to keep (an index in `members`' values)
    let minSimilarity: Float // lowest similarity between two photos of the group
    var id: Int { members[0] }
}

/// Groups photos with complete linkage inside a time window: a photo joins a group only if its
/// similarity to *every* member is >= threshold, which avoids A≈B≈C chaining.
/// `items` must be sorted by date. Returns groups of 2+ photos, newest first.
func groupSimilar(_ items: [ScanItem], threshold: Float, window: TimeInterval) -> [PhotoGroup] {
    struct Draft { var members: [Int]; var last: Date; var minSimilarity: Float = 1 }
    var open: [Draft] = []    // groups whose last photo is less than `window` before the current one
    var closed: [Draft] = []

    for (i, item) in items.enumerated() {
        let expired = open.filter { item.date.timeIntervalSince($0.last) >= window }
        closed += expired.filter { $0.members.count > 1 }
        open.removeAll { item.date.timeIntervalSince($0.last) >= window }

        // Best open group = all similarities >= threshold, highest mean.
        var best: (group: Int, mean: Float, min: Float)?
        for (g, draft) in open.enumerated() {
            var sum: Float = 0, lowest: Float = 1
            var fits = true
            for m in draft.members {
                let s = vDSP.dot(item.cls, items[m].cls)
                if s < threshold { fits = false; break }
                sum += s
                lowest = min(lowest, s)
            }
            let mean = sum / Float(draft.members.count)
            if fits, mean > best?.mean ?? -.infinity { best = (g, mean, lowest) }
        }

        if let best {
            open[best.group].members.append(i)
            open[best.group].last = item.date
            open[best.group].minSimilarity = min(open[best.group].minSimilarity, best.min)
        } else {
            open.append(Draft(members: [i], last: item.date))
        }
    }

    return (closed + open.filter { $0.members.count > 1 })
        .map { PhotoGroup(members: $0.members, keeper: suggestedKeeper($0.members, items), minSimilarity: $0.minSimilarity) }
        .sorted { items[$0.members[0]].date > items[$1.members[0]].date }
}

/// Keeper rules, in order: favorite, edited, burst pick, best aesthetic score, highest resolution, most recent.
func suggestedKeeper(_ members: [Int], _ items: [ScanItem]) -> Int {
    func rank(_ i: Int) -> (Int, Int, Int, Float, Int, Date) {
        let p = items[i]
        return (p.isFavorite ? 1 : 0, p.isEdited ? 1 : 0, p.isBurstPick ? 1 : 0, p.aesthetic, p.pixels, p.date)
    }
    return members.max { rank($0) < rank($1) }!
}
