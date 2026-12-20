// Scan tab: scan settings and progress (v2), then the list of groups to review and the basket bar (v3).
// See docs/V2_SPEC.md and docs/V3_SPEC.md. Threshold and time window regroup the cached embeddings live;
// the date range needs a new scan. Decisions are stored per photo, so they survive regrouping.

import Photos
import SwiftUI

/// The group shown in the large view, and the photo it opens on (an index into the scanned items).
struct OpenedGroup: Identifiable {
    let group: Int
    let photo: Int
    var id: Int { group }
}

struct ScanView: View {
    @StateObject private var scanner = LibraryScanner()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("threshold") private var threshold = 0.9
    @AppStorage("windowMinutes") private var windowMinutes = 10
    @State private var useDateRange = false
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: .now)!
    @State private var endDate = Date.now
    @State private var groups: [PhotoGroup] = []
    @State private var decisions = Decisions.load()
    @State private var fileSizes: [String: Int64] = [:]
    @State private var opened: OpenedGroup?
    @State private var expanded: Set<Int> = []  // done groups shown as full rows again (IDs, not saved)
    @State private var showBasket = false
    @State private var scrollTarget: Int?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    Section("Settings") {
                        Toggle("Limit to a date range", isOn: $useDateRange)
                        if useDateRange {
                            DatePicker("From", selection: $startDate, displayedComponents: .date)
                            DatePicker("To", selection: $endDate, in: startDate..., displayedComponents: .date)
                        }
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Similarity")
                                Spacer()
                                Text(threshold, format: .number.precision(.fractionLength(2))).monospacedDigit()
                            }
                            Slider(value: $threshold, in: 0.7...1, step: 0.01)
                        }
                        Stepper("Time window: \(windowMinutes) min", value: $windowMinutes, in: 1...60)
                    }
                    Section { scanControls }
                    if scanner.phase == .done { results }
                }
                .onChange(of: scrollTarget) {
                    guard let target = scrollTarget else { return }
                    withAnimation { proxy.scrollTo(target, anchor: .center) }
                    scrollTarget = nil
                }
            }
            .navigationTitle("Scan")
            .toolbar {
                if scanner.phase == .done, !groups.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("\(doneCount) / \(groups.count) done").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { basketBar }
            .navigationDestination(isPresented: $showBasket) {
                BasketView(decisions: $decisions, fileSizes: fileSizes) { scanner.remove($0) }
            }
            .fullScreenCover(item: $opened) { start in
                GroupDetailView(groups: groups, items: scanner.items, start: start, decisions: $decisions, fileSizes: fileSizes) {
                    let group = groups[$0]
                    if decisions.isDone(group, scanner.items) { expanded.remove(group.id) }
                    scrollTarget = group.id
                }
            }
            .sensoryFeedback(.success, trigger: doneCount) { old, new in new > old }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { scanner.resumeIfInterrupted() }
        }
        .onChange(of: decisions) { decisions.save() }
        .onChange(of: scanner.scanID) { Task { await pruneDecisions() } }
        .task(id: "\(scanner.scanID)-\(threshold)-\(windowMinutes)") { await regroup() }
        .task(id: decisions.basket.count) { await loadFileSizes(decisions.basket) }
    }

    @ViewBuilder private var scanControls: some View {
        if scanner.phase == .scanning {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(scanner.done), total: Double(max(scanner.total, 1)))
                Text(progressText).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            Button("Cancel", role: .destructive) { scanner.cancel() }
        } else {
            Button(scanner.phase == .done ? "Scan again" : "Scan") { scanner.start(range: dateRange) }
        }
        if scanner.limitedAccess {
            Text("Only the photos you allowed are scanned. To scan everything, allow full access in Settings → Privacy & Security → Photos.")
                .font(.footnote)
        }
        if let error = scanner.error {
            Text(error).foregroundStyle(.red).font(.footnote)
        }
    }

    @ViewBuilder private var results: some View {
        Section {
            Text("\(groups.count) groups · \(doneCount) done")
            if scanner.skipped > 0 {
                Text("\(scanner.skipped) photos couldn't be read and were skipped.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Tap ✓ (or swipe right) to accept, swipe left to keep all, or tap a photo to look closer. Tap a done group to show it again. Nothing is deleted until you empty the basket.")
        }
        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
            let done = decisions.isDone(group, scanner.items)
            if !done || expanded.contains(group.id) {
                Section {
                    GroupRow(group: group, items: scanner.items, decisions: decisions) {
                        opened = OpenedGroup(group: index, photo: $0)
                    } accept: {
                        accept(group)
                    }
                    .swipeActions(edge: .leading) {
                        Button("Accept", systemImage: "checkmark") { accept(group) }
                            .tint(.green)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Keep all", systemImage: "nosign") {
                            withAnimation {
                                decisions.keepAll(group, scanner.items)
                                expanded.remove(group.id)
                            }
                        }
                        .tint(.gray)
                    }
                } header: {
                    Text((done ? "✓ Done · " : "") + header(group))
                }
            } else {
                Section { doneRow(group) }
            }
        }
    }

    /// Accepts the group's current marks; an expanded done group collapses back to one line.
    private func accept(_ group: PhotoGroup) {
        withAnimation {
            decisions.accept(group, scanner.items)
            expanded.remove(group.id)
        }
    }

    /// One line for a reviewed group. Tapping it shows the full row again, without changing any decision.
    private func doneRow(_ group: PhotoGroup) -> some View {
        let deleting = decisions.deleteCount(group, scanner.items)
        let date = scanner.items[group.members[0]].date.formatted(date: .abbreviated, time: .shortened)
        return Button {
            _ = withAnimation { expanded.insert(group.id) }
        } label: {
            HStack {
                Label {
                    Text("\(date) · \(group.members.count) photos · " + (deleting > 0 ? "\(deleting) in basket" : "kept all"))
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: deleting > 0 ? "checkmark.circle.fill" : "nosign")
                        .foregroundStyle(deleting > 0 ? .green : .secondary)
                }
                Spacer()
                Image(systemName: "chevron.down").font(.footnote).foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder private var basketBar: some View {
        let basket = decisions.basket
        if !basket.isEmpty && !showBasket {
            Button { showBasket = true } label: {
                HStack {
                    Image(systemName: "trash")
                    Text("Basket: \(basket.count) photos" + sizeText(basket))
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            .padding(.bottom, 4)
        }
    }

    private var doneCount: Int {
        groups.filter { decisions.isDone($0, scanner.items) }.count
    }

    private func sizeText(_ ids: [String]) -> String {
        let bytes = ids.reduce(Int64(0)) { $0 + (fileSizes[$1] ?? 0) }
        return bytes > 0 ? " · " + bytes.formatted(.byteCount(style: .file)) : ""
    }

    private var progressText: String {
        var text = "\(scanner.done.formatted()) / \(scanner.total.formatted()) photos"
        if let s = scanner.secondsLeft {
            text += s < 60 ? " · less than a minute left" : " · ~\(Int((s / 60).rounded())) min left"
        }
        return text
    }

    private func header(_ group: PhotoGroup) -> String {
        let date = scanner.items[group.members[0]].date.formatted(date: .abbreviated, time: .shortened)
        let similarity = group.minSimilarity.formatted(.number.precision(.fractionLength(2)))
        return "\(date) · \(group.members.count) photos · ≥ \(similarity)"
    }

    private var dateRange: ClosedRange<Date>? {
        guard useDateRange else { return nil }
        let calendar = Calendar.current
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: endDate))!.addingTimeInterval(-1)
        return calendar.startOfDay(for: startDate)...max(end, startDate)
    }

    /// Regroups the last scan with the current settings.
    private func regroup() async {
        let items = scanner.items
        let threshold = Float(threshold), window = TimeInterval(windowMinutes * 60)
        try? await Task.sleep(for: .milliseconds(150))  // debounce slider drags
        if Task.isCancelled { return }
        let found = await Task.detached(priority: .userInitiated) { groupSimilar(items, threshold: threshold, window: window) }.value
        if Task.isCancelled { return }
        groups = found
        await loadFileSizes(found.flatMap { $0.members.map { items[$0].id } })
    }

    private func loadFileSizes(_ ids: [String]) async {
        let missing = ids.filter { fileSizes[$0] == nil }
        guard !missing.isEmpty else { return }
        let sizes = await Task.detached(priority: .utility) { fileSizesOnDisk(missing) }.value
        fileSizes.merge(sizes) { old, _ in old }
    }

    /// Drops decisions for photos that no longer exist (deleted outside the app).
    private func pruneDecisions() async {
        let ids = Array(decisions.entries.keys)
        let existing = await Task.detached(priority: .utility) { existingAssetIDs(ids) }.value
        decisions.remove(Set(ids).subtracting(existing))
    }
}

/// A group to review: up to 4 photos with their current marks (kept ones larger), and the ✓ button.
/// The row never scrolls sideways, so the swipe actions work anywhere on it. Bigger groups show
/// 3 photos (kept ones first) and a "+N" tile that opens the large view.
private struct GroupRow: View {
    let group: PhotoGroup
    let items: [ScanItem]
    let decisions: Decisions
    let open: (Int) -> Void
    let accept: () -> Void

    private static let maxTiles = 4

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {  // shrinks the thumbnails until the row fits
                ForEach([1, 0.85, 0.7, 0.55], id: \.self) { strip(scale: $0) }
            }
            Spacer(minLength: 0)
            Button(action: accept) {
                Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Accept suggestion")
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    }

    private func strip(scale: CGFloat) -> some View {
        let (shown, hidden) = tiles
        return HStack(spacing: 8) {
            ForEach(shown, id: \.self) { m in
                let keep = decisions.mark(m, in: group, items) == .keep
                let side = (keep ? 110 : 72) * scale
                MarkedThumbnail(id: items[m].id, keep: keep)
                    .frame(width: side, height: side)
                    .onTapGesture { open(m) }
            }
            if let first = hidden.first {
                Text("+\(hidden.count)")
                    .font(.headline).foregroundStyle(.secondary)
                    .frame(width: 72 * scale, height: 72 * scale)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { open(first) }
                    .accessibilityLabel("\(hidden.count) more photos")
            }
        }
    }

    /// The photos shown (kept ones first, then in date order) and the ones behind the "+N" tile.
    private var tiles: (shown: [Int], hidden: [Int]) {
        guard group.members.count > Self.maxTiles else { return (group.members, []) }
        let keep = group.members.filter { decisions.mark($0, in: group, items) == .keep }
        let picked = Set((keep + group.members.filter { !keep.contains($0) }).prefix(Self.maxTiles - 1))
        return (group.members.filter { picked.contains($0) }, group.members.filter { !picked.contains($0) })
    }
}

/// A thumbnail with its keep (green check) or delete (red trash, dimmed) badge. Callers set the frame.
struct MarkedThumbnail: View {
    let id: String
    let keep: Bool

    var body: some View {
        AssetThumbnail(id: id)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .opacity(keep ? 1 : 0.6)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: keep ? "checkmark.circle.fill" : "trash.circle.fill")
                    .font(.title3).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, keep ? .green : .red).padding(4)
            }
    }
}

struct AssetThumbnail: View {
    let id: String
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .task(id: id) { image = await loadImage(id, side: 330, contentMode: .aspectFill) }
    }
}

func loadImage(_ id: String, side: CGFloat, contentMode: PHImageContentMode) async -> UIImage? {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: allAssetsOptions()).firstObject else { return nil }
    let options = PHImageRequestOptions()
    options.deliveryMode = .highQualityFormat  // a single callback, so the continuation resumes once
    options.isNetworkAccessAllowed = true
    return await withCheckedContinuation { continuation in
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: side, height: side), contentMode: contentMode, options: options
        ) { image, _ in continuation.resume(returning: image) }
    }
}

/// Total size of each photo's files (original, edits, Live Photo video).
func fileSizesOnDisk(_ ids: [String]) -> [String: Int64] {
    var sizes: [String: Int64] = [:]
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: allAssetsOptions()).enumerateObjects { asset, _, _ in
        // "fileSize" isn't public API, but it's the only way to get it; missing values count as 0.
        sizes[asset.localIdentifier] = PHAssetResource.assetResources(for: asset)
            .reduce(0) { $0 + (($1.value(forKey: "fileSize") as? Int64) ?? 0) }
    }
    return sizes
}
