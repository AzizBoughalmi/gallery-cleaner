// v3 basket: the photos the user confirmed for deletion, deleted in one PhotoKit call so iOS asks once.
// Deleted photos go to Recently Deleted for 30 days (see docs/V3_SPEC.md).

import Photos
import SwiftUI

struct BasketView: View {
    @Binding var decisions: Decisions
    let fileSizes: [String: Int64]
    let onDeleted: (Set<String>) -> Void

    private struct Deleted { let count: Int; let bytes: Int64 }
    private struct Preview: Identifiable { let id: String }

    @State private var ids: [String] = []  // snapshot when opened, so photos taken out stay visible and can be put back
    @State private var dates: [String: Date] = [:]
    @State private var deleting = false
    @State private var error: String?
    @State private var deleted: Deleted?
    @State private var preview: Preview?
    @State private var confirmClear = false
    @Environment(\.dismiss) private var dismiss

    private var selected: [String] { ids.filter { decisions.isInBasket($0) } }

    var body: some View {
        Group {
            if let deleted { done(deleted) } else { grid }
        }
        .navigationTitle("Basket")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(deleted != nil || deleting)
        .task { load() }
        .toolbar {
            if deleted == nil {
                Button("Clear") { confirmClear = true }
                    .disabled(selected.isEmpty || deleting)
            }
        }
        .confirmationDialog("Clear the basket?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear \(selected.count) photos", role: .destructive, action: clear)
        } message: {
            Text("Undoes your delete choices. No photo is deleted: their groups go back to the list to review.")
        }
        .fullScreenCover(item: $preview) { p in
            NavigationStack {
                ZoomablePhoto(id: p.id)
                    .toolbar { Button("Close") { preview = nil } }
            }
        }
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Tap a photo to keep it, tap again to put it back. Long-press to see it large.")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(days, id: \.day) { section in
                    Text(section.day.formatted(date: .complete, time: .omitted)).font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], spacing: 6) {
                        ForEach(section.ids, id: \.self) { id in
                            MarkedThumbnail(id: id, keep: !decisions.isInBasket(id))
                                .aspectRatio(1, contentMode: .fit)
                                .onLongPressGesture { preview = Preview(id: id) }
                                .onTapGesture { decisions.set(decisions.isInBasket(id) ? .keep : .delete, for: id) }
                        }
                    }
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) { footer }
    }

    private var footer: some View {
        let count = selected.count
        return VStack(spacing: 8) {
            Text("Photos go to Recently Deleted for 30 days. With iCloud Photos, they're also deleted on your other devices.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            Button {
                Task { await delete() }
            } label: {
                Text(deleting ? "Deleting…" : "Delete \(count) photos" + sizeText(selected)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            .disabled(count == 0 || deleting)
        }
        .padding()
        .background(.bar)
    }

    private func done(_ deleted: Deleted) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
            Text("\(deleted.count) photos moved to Recently Deleted").font(.title3.bold())
            Text(deleted.bytes > 0
                 ? "To free \(deleted.bytes.formatted(.byteCount(style: .file))) now, empty Recently Deleted in the Photos app."
                 : "To free the space now, empty Recently Deleted in the Photos app.")
                .foregroundStyle(.secondary)
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent).controlSize(.large)
        }
        .multilineTextAlignment(.center)
        .padding()
    }

    /// Basket photos by day, newest first.
    private var days: [(day: Date, ids: [String])] {
        Dictionary(grouping: ids) { Calendar.current.startOfDay(for: dates[$0] ?? .distantPast) }
            .map { (day: $0.key, ids: $0.value.sorted { (dates[$0] ?? .distantPast) < (dates[$1] ?? .distantPast) }) }
            .sorted { $0.day > $1.day }
    }

    private func sizeText(_ ids: [String]) -> String {
        let bytes = ids.reduce(Int64(0)) { $0 + (fileSizes[$1] ?? 0) }
        return bytes > 0 ? " (\(bytes.formatted(.byteCount(style: .file))))" : ""
    }

    private func load() {
        guard ids.isEmpty, deleted == nil else { return }
        let basket = decisions.basket
        PHAsset.fetchAssets(withLocalIdentifiers: basket, options: allAssetsOptions()).enumerateObjects { asset, _, _ in
            dates[asset.localIdentifier] = asset.creationDate ?? asset.modificationDate
        }
        decisions.remove(basket.filter { dates[$0] == nil })  // deleted outside the app
        ids = basket.filter { dates[$0] != nil }
    }

    /// Forgets the decisions on the basket's photos, so they follow the suggestion again and their groups are
    /// "to review". Photos taken out of the basket here (marked keep) keep that choice.
    private func clear() {
        decisions.remove(selected)
        dismiss()
    }

    /// One `deleteAssets` call for the whole basket, so iOS shows a single confirmation.
    private func delete() async {
        let wanted = selected
        deleting = true
        error = nil
        defer { deleting = false }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: wanted, options: allAssetsOptions())
        var found = Set<String>()
        assets.enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) }
        decisions.remove(Set(wanted).subtracting(found))  // deleted outside the app since the basket was opened
        guard !found.isEmpty else { return }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            let bytes = found.reduce(Int64(0)) { $0 + (fileSizes[$1] ?? 0) }
            decisions.remove(found)
            onDeleted(found)
            deleted = Deleted(count: found.count, bytes: bytes)
        } catch let e as PHPhotosError where e.code == .userCancelled {
            // The user tapped "Don't Allow" in iOS's confirmation: keep the basket as it is.
        } catch {
            self.error = error.localizedDescription
        }
    }
}
