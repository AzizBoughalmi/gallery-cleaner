// v2 library scan: fetch PhotoKit assets in a date range, embed each one (cached on disk),
// report progress, and keep running in the background (see docs/V2_SPEC.md).

import Accelerate
import BackgroundTasks
import Photos
import UIKit

@MainActor
final class LibraryScanner: ObservableObject {
    enum Phase { case idle, scanning, done }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var secondsLeft: Double?
    @Published private(set) var skipped = 0
    @Published private(set) var limitedAccess = false
    @Published private(set) var error: String?
    @Published private(set) var items: [ScanItem] = []  // result of the last finished scan, date-sorted
    @Published private(set) var scanID = 0              // bumped when `items` changes

    private var task: Task<Void, Never>?
    private var lastRange: ClosedRange<Date>?
    private var interrupted = false  // background time ran out (iOS < 26): resume when the app is reopened
    private var backgroundID = UIBackgroundTaskIdentifier.invalid
    private var continuedTask: BGTask?  // BGContinuedProcessingTask on iOS 26+

    func start(range: ClosedRange<Date>?) {
        let previous = task
        previous?.cancel()
        lastRange = range
        interrupted = false
        error = nil
        task = Task {
            await previous?.value  // let a cancelled scan save its cache first
            await run(range: range)
        }
    }

    func cancel() {
        task?.cancel()
    }

    func resumeIfInterrupted() {
        if interrupted { start(range: lastRange) }
    }

    /// Drops deleted photos from the results, so the groups update without a rescan.
    func remove(_ ids: Set<String>) {
        items.removeAll { ids.contains($0.id) }
        scanID += 1
    }

    private func run(range: ClosedRange<Date>?) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            error = "Photo access denied. Allow it in Settings → Privacy & Security → Photos."
            return
        }
        limitedAccess = status == .limited
        phase = .scanning
        done = 0
        total = 0
        skipped = 0
        secondsLeft = nil
        beginBackgroundExecution()

        let scan = Task.detached(priority: .userInitiated) { [weak self] in
            scanLibrary(range: range) { progress in
                Task { @MainActor in self?.report(progress) }
            }
        }
        let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }

        endBackgroundExecution(success: result != nil)
        if let result {
            items = result.items
            skipped = result.skipped
            scanID += 1
            phase = .done
        } else {
            phase = items.isEmpty ? .idle : .done  // cancelled: keep the previous results
        }
    }

    private func report(_ p: ScanProgress) {
        guard phase == .scanning else { return }
        done = p.done
        total = p.total
        skipped = p.skipped
        secondsLeft = p.secondsLeft
        if let error = p.error { self.error = error }
        #if !targetEnvironment(macCatalyst)  // only so the Mac Catalyst type-check compiles; the app is iPhone-only
        if #available(iOS 26, *), let bg = continuedTask as? BGContinuedProcessingTask {
            bg.progress.totalUnitCount = Int64(p.total)
            bg.progress.completedUnitCount = Int64(p.done)
            bg.updateTitle("Scanning photos", subtitle: "\(p.done.formatted()) / \(p.total.formatted())")
        }
        #endif
    }

    // MARK: Background execution

    /// iOS 26+: a continued-processing task keeps the scan running, with a system progress UI.
    /// Older iOS (or if the system refuses): ~30 s of background time, then the scan pauses and
    /// resumes when the app is opened again. The cache makes resuming cheap.
    private func beginBackgroundExecution() {
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 26, *), submitContinuedTask() { return }
        #endif
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Photo scan") { [weak self] in
            self?.interrupted = true
            self?.task?.cancel()
            self?.endBackgroundExecution(success: false)
        }
    }

    private func endBackgroundExecution(success: Bool) {
        continuedTask?.setTaskCompleted(success: success)
        continuedTask = nil
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
    }

    #if !targetEnvironment(macCatalyst)
    @available(iOS 26, *)
    private func submitContinuedTask() -> Bool {
        // Must match BGTaskSchedulerPermittedIdentifiers (`<bundle id>.scan.*`). A fresh suffix per scan,
        // because registering the same identifier twice crashes the app.
        let id = "\(Bundle.main.bundleIdentifier!).scan.\(UUID().uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, self.phase == .scanning else { return task.setTaskCompleted(success: true) }
                self.continuedTask = task
                task.expirationHandler = { [weak self] in  // user tapped Stop in the system UI, or the system needs resources
                    MainActor.assumeIsolated { self?.task?.cancel() }
                }
            }
        }
        guard registered else { return false }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Scanning photos", subtitle: "Starting…")
        request.strategy = .fail  // run now or not at all; we fall back to beginBackgroundTask
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            return false
        }
    }
    #endif
}

// MARK: - Scan (runs off the main thread)

struct ScanProgress {
    var done: Int
    var total: Int
    var skipped: Int
    var secondsLeft: Double?
    var error: String?
}

/// Embeds every asset in the range (reusing the cache) and returns them date-sorted, or nil if cancelled.
private func scanLibrary(range: ClosedRange<Date>?, report: (ScanProgress) -> Void) -> (items: [ScanItem], skipped: Int)? {
    let model: SimilarityModel
    let head: AestheticHead
    do {
        // No GPU: iOS doesn't allow it in the background (Neural Engine and CPU are fine).
        model = try SimilarityModel(computeUnits: .cpuAndNeuralEngine)
        head = try AestheticHead()
    } catch {
        report(ScanProgress(done: 0, total: 0, skipped: 0, error: error.localizedDescription))
        return nil
    }

    let options = allAssetsOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
    if let range {
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", range.lowerBound as NSDate, range.upperBound as NSDate)
    }
    let fetch = PHAsset.fetchAssets(with: options)
    let assets = fetch.objects(at: IndexSet(integersIn: 0..<fetch.count))

    let cache = EmbeddingCache()
    let inAlbums = photosInUserAlbums()
    let toEmbed = assets.filter { cache.entry(for: $0) == nil }.count
    var embedded = 0, skipped = 0
    var items: [ScanItem] = []
    let start = Date()
    var lastReport = Date.distantPast

    for (i, asset) in assets.enumerated() {
        if Task.isCancelled {
            cache.save()
            return nil
        }
        autoreleasepool {
            var entry = cache.entry(for: asset)
            if entry == nil, let image = thumbnail(asset), let e = try? model.embed(image) {
                entry = CachedEmbedding(modified: asset.modificationDate, cls: normalize(e.cls), aesthetic: head.score(e.cls))
                cache.set(entry!, for: asset.localIdentifier)
                embedded += 1
                if embedded % 500 == 0 { cache.save() }
            }
            guard let entry else { skipped += 1; return }
            items.append(ScanItem(
                id: asset.localIdentifier,
                date: asset.creationDate ?? asset.modificationDate ?? .distantPast,
                cls: entry.vector,
                aesthetic: entry.aesthetic!,
                isFavorite: asset.isFavorite,
                isEdited: asset.hasAdjustments,
                isBurstPick: asset.burstSelectionTypes.contains(.userPick),
                isInUserAlbum: inAlbums.contains(asset.localIdentifier),
                pixels: asset.pixelWidth * asset.pixelHeight))
        }

        if Date().timeIntervalSince(lastReport) > 0.25 || i == assets.count - 1 {
            lastReport = Date()
            let perPhoto = embedded > 0 ? Date().timeIntervalSince(start) / Double(embedded) : nil
            report(ScanProgress(
                done: i + 1, total: assets.count, skipped: skipped,
                secondsLeft: perPhoto.map { $0 * Double(max(toEmbed - embedded - skipped, 0)) }))
        }
    }

    cache.prune()
    cache.save()
    items.sort { $0.date < $1.date }  // assets without creationDate were sorted by PhotoKit, not by modificationDate
    return (items, skipped)
}

/// Nothing excluded: hidden photos and every frame of bursts too.
func allAssetsOptions() -> PHFetchOptions {
    let options = PHFetchOptions()
    options.includeHiddenAssets = true
    options.includeAllBurstAssets = true
    return options
}

/// The IDs among `ids` that still exist in the library.
func existingAssetIDs(_ ids: [String]) -> Set<String> {
    var found = Set<String>()
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: allAssetsOptions()).enumerateObjects { asset, _, _ in
        found.insert(asset.localIdentifier)
    }
    return found
}

/// Photos in albums the user made (not smart albums or shared albums). Protected from pre-marking in v3.
private func photosInUserAlbums() -> Set<String> {
    var ids = Set<String>()
    PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { album, _, _ in
        PHAsset.fetchAssets(in: album, options: allAssetsOptions()).enumerateObjects { asset, _, _ in
            ids.insert(asset.localIdentifier)
        }
    }
    return ids
}

/// Local ~224px thumbnail (works for iCloud-only photos); network only as a fallback. Videos give their poster frame.
private func thumbnail(_ asset: PHAsset) -> CGImage? {
    for network in [false, true] {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = network
        var image: UIImage?
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: 224, height: 224), contentMode: .aspectFill, options: options
        ) { result, _ in image = result }
        if let image { return normalized(image, maxSide: 512).cgImage }
    }
    return nil
}

private func normalize(_ v: [Float]) -> [Float] {
    let norm = max(vDSP.sumOfSquares(v).squareRoot(), 1e-12)
    return vDSP.divide(v, norm)
}

// MARK: - Embedding cache

struct CachedEmbedding: Codable {
    var modified: Date?  // PHAsset.modificationDate when embedded: a change means the photo was edited
    var cls: Data        // L2-normalized CLS embedding as Float16
    var aesthetic: Float?  // AestheticHead score of the raw CLS; nil in caches written before it existed

    init(modified: Date?, cls: [Float], aesthetic: Float) {
        self.modified = modified
        self.cls = cls.map { Float16($0) }.withUnsafeBufferPointer { Data(buffer: $0) }
        self.aesthetic = aesthetic
    }

    var vector: [Float] {
        var halves = [Float16](repeating: 0, count: cls.count / MemoryLayout<Float16>.size)
        _ = halves.withUnsafeMutableBytes { cls.copyBytes(to: $0) }
        return halves.map { Float($0) }
    }
}

/// One binary plist in Application Support, keyed by PHAsset.localIdentifier (~800 bytes per photo).
private final class EmbeddingCache {
    private var entries: [String: CachedEmbedding] = [:]
    private let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("embeddings.plist")

    init() {
        if let data = try? Data(contentsOf: url),
           let saved = try? PropertyListDecoder().decode([String: CachedEmbedding].self, from: data) {
            entries = saved
        }
    }

    /// nil if the photo was edited since, or the entry has no aesthetic score yet (it gets re-embedded).
    func entry(for asset: PHAsset) -> CachedEmbedding? {
        guard let e = entries[asset.localIdentifier], e.modified == asset.modificationDate, e.aesthetic != nil else { return nil }
        return e
    }

    func set(_ entry: CachedEmbedding, for id: String) {
        entries[id] = entry
    }

    /// Drops entries for photos that no longer exist in the library.
    func prune() {
        let keep = existingAssetIDs(Array(entries.keys))
        entries = entries.filter { keep.contains($0.key) }
    }

    func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
