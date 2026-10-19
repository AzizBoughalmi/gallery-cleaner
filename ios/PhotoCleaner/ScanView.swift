// v2 UI: scan settings, progress, and the groups of similar photos (see docs/V2_SPEC.md).
// Threshold and time window regroup the cached embeddings live; the date range needs a new scan.

import Photos
import SwiftUI

struct ScanView: View {
    @StateObject private var scanner = LibraryScanner()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("threshold") private var threshold = 0.9
    @AppStorage("windowMinutes") private var windowMinutes = 10
    @State private var useDateRange = false
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: .now)!
    @State private var endDate = Date.now
    @State private var groups: [PhotoGroup] = []
    @State private var toDelete: Set<String> = []
    @State private var fileSizes: [String: Int64] = [:]

    var body: some View {
        NavigationStack {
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
            .navigationTitle("Scan")
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { scanner.resumeIfInterrupted() }
        }
        .task(id: "\(scanner.scanID)-\(threshold)-\(windowMinutes)") { await regroup() }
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
            Text(summary)
            if scanner.skipped > 0 {
                Text("\(scanner.skipped) photos couldn't be read and were skipped.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Tap a photo to switch between keep and delete. Nothing is deleted yet.")
        }
        ForEach(groups) { group in
            Section {
                GroupRow(ids: group.members.map { scanner.items[$0].id }, keeper: scanner.items[group.keeper].id, toDelete: $toDelete)
            } header: {
                Text(header(group))
            }
        }
    }

    private var progressText: String {
        var text = "\(scanner.done.formatted()) / \(scanner.total.formatted()) photos"
        if let s = scanner.secondsLeft {
            text += s < 60 ? " · less than a minute left" : " · ~\(Int((s / 60).rounded())) min left"
        }
        return text
    }

    private var summary: String {
        let bytes = toDelete.reduce(Int64(0)) { $0 + (fileSizes[$1] ?? 0) }
        var text = "\(groups.count) groups · \(toDelete.count) photos could be deleted"
        if bytes > 0 { text += " · " + bytes.formatted(.byteCount(style: .file)) }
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

    /// Regroups the last scan with the current settings, and pre-selects every non-keeper for deletion.
    private func regroup() async {
        let items = scanner.items
        let threshold = Float(threshold), window = TimeInterval(windowMinutes * 60)
        try? await Task.sleep(for: .milliseconds(150))  // debounce slider drags
        if Task.isCancelled { return }
        let found = await Task.detached(priority: .userInitiated) { groupSimilar(items, threshold: threshold, window: window) }.value
        if Task.isCancelled { return }
        groups = found
        toDelete = Set(found.flatMap { g in g.members.filter { $0 != g.keeper }.map { items[$0].id } })

        let missing = found.flatMap { $0.members.map { items[$0].id } }.filter { fileSizes[$0] == nil }
        let sizes = await Task.detached(priority: .utility) { fileSizesOnDisk(missing) }.value
        fileSizes.merge(sizes) { old, _ in old }
    }
}

private struct GroupRow: View {
    let ids: [String]
    let keeper: String
    @Binding var toDelete: Set<String>

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ids, id: \.self) { id in
                    let deleting = toDelete.contains(id)
                    AssetThumbnail(id: id)
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .opacity(deleting ? 0.6 : 1)
                        .overlay(alignment: .topLeading) {
                            if id == keeper {
                                Text("Suggested").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(.green, in: Capsule()).padding(4)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: deleting ? "trash.circle.fill" : "checkmark.circle.fill")
                                .font(.title2).symbolRenderingMode(.palette)
                                .foregroundStyle(.white, deleting ? .red : .green).padding(4)
                        }
                        .onTapGesture {
                            if deleting { toDelete.remove(id) } else { toDelete.insert(id) }
                        }
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    }
}

private struct AssetThumbnail: View {
    let id: String
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .task(id: id) { image = await loadThumbnail(id) }
    }
}

private func loadThumbnail(_ id: String, side: CGFloat = 240) async -> UIImage? {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: allAssetsOptions()).firstObject else { return nil }
    let options = PHImageRequestOptions()
    options.deliveryMode = .highQualityFormat  // a single callback, so the continuation resumes once
    options.isNetworkAccessAllowed = true
    return await withCheckedContinuation { continuation in
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFill, options: options
        ) { image, _ in continuation.resume(returning: image) }
    }
}

/// Total size of each photo's files (original, edits, Live Photo video).
private func fileSizesOnDisk(_ ids: [String]) -> [String: Int64] {
    var sizes: [String: Int64] = [:]
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: allAssetsOptions()).enumerateObjects { asset, _, _ in
        // "fileSize" isn't public API, but it's the only way to get it; missing values count as 0.
        sizes[asset.localIdentifier] = PHAssetResource.assetResources(for: asset)
            .reduce(0) { $0 + (($1.value(forKey: "fileSize") as? Int64) ?? 0) }
    }
    return sizes
}
