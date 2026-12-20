// v3 large view: one group per page. Swipe up/down for the next/previous group, left/right for the group's photos.
// Confirm or Keep all moves on to the next group still to review (see docs/V3_SPEC.md).

import Photos
import SwiftUI

struct GroupDetailView: View {
    let groups: [PhotoGroup]
    let items: [ScanItem]
    @Binding var decisions: Decisions
    let fileSizes: [String: Int64]
    let onClose: (Int) -> Void  // index of the group shown when the view closes, to scroll the list to it

    private let start: OpenedGroup
    @State private var current: Int?  // index of the group on screen (the vertical pager's position)
    @Environment(\.dismiss) private var dismiss

    init(groups: [PhotoGroup], items: [ScanItem], start: OpenedGroup, decisions: Binding<Decisions>,
         fileSizes: [String: Int64], onClose: @escaping (Int) -> Void) {
        self.groups = groups
        self.items = items
        _decisions = decisions
        self.fileSizes = fileSizes
        self.onClose = onClose
        self.start = start
        _current = State(initialValue: start.group)
    }

    private var index: Int { current ?? start.group }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(groups.indices, id: \.self) { i in
                        GroupPage(group: groups[i], items: items, decisions: $decisions, fileSizes: fileSizes,
                                  startPhoto: i == start.group ? start.photo : groups[i].keeper) {
                            next(after: i)
                        }
                        .containerRelativeFrame(.vertical)  // one group per screen
                        .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $current)
            .scrollIndicators(.hidden)
            .navigationTitle("Group \(index + 1) / \(groups.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: close) {
                        HStack(spacing: 4) { Image(systemName: "chevron.left"); Text("List") }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Previous group", systemImage: "chevron.up") { withAnimation { current = index - 1 } }
                        .disabled(index == 0)
                    Button("Next group", systemImage: "chevron.down") { withAnimation { current = index + 1 } }
                        .disabled(index == groups.count - 1)
                }
            }
        }
    }

    /// After Confirm or Keep all: the next group still to review below this one, or back to the list if none.
    private func next(after i: Int) {
        if let j = groups.indices.first(where: { $0 > i && !decisions.isDone(groups[$0], items) }) {
            withAnimation { current = j }
        } else {
            current = i
            close()
        }
    }

    private func close() {
        onClose(index)
        dismiss()
    }
}

/// One group: the photos (swipe sideways, zoom), the mark of the photo shown, the filmstrip, and the group actions.
private struct GroupPage: View {
    let group: PhotoGroup
    let items: [ScanItem]
    @Binding var decisions: Decisions
    let fileSizes: [String: Int64]
    let onDone: () -> Void  // after Confirm or Keep all

    @State private var photo: Int  // item index of the photo shown large
    @State private var confirmDeleteAll = false

    init(group: PhotoGroup, items: [ScanItem], decisions: Binding<Decisions>, fileSizes: [String: Int64],
         startPhoto: Int, onDone: @escaping () -> Void) {
        self.group = group
        self.items = items
        _decisions = decisions
        self.fileSizes = fileSizes
        self.onDone = onDone
        _photo = State(initialValue: startPhoto)
    }

    var body: some View {
        VStack(spacing: 12) {
            TabView(selection: $photo) {
                ForEach(group.members, id: \.self) { m in
                    ZoomablePhoto(id: items[m].id).tag(m)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            PhotoInfo(item: items[photo], suggested: photo == group.keeper, size: fileSizes[items[photo].id])
            markControls
            filmstrip
            actions
        }
        .padding(.bottom)
        .sensoryFeedback(.selection, trigger: decisions)
        .confirmationDialog("Delete every photo of this group?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete all \(group.members.count)", role: .destructive, action: confirm)
        }
    }

    /// Keep or delete the photo shown, or make it the only one kept (protected photos stay kept).
    private var markControls: some View {
        HStack {
            Picker("This photo", selection: Binding(
                get: { decisions.mark(photo, in: group, items) },
                set: { decisions.set($0, for: items[photo].id) }
            )) {
                Label("Keep", systemImage: "checkmark").tag(Decisions.Mark.keep)
                Label("Delete", systemImage: "trash").tag(Decisions.Mark.delete)
            }
            .pickerStyle(.segmented)
            Button("Keep only this") { decisions.makeKeeper(photo, in: group, items) }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal)
    }

    /// Tap a thumbnail to show it large.
    private var filmstrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(group.members, id: \.self) { m in
                    Button { photo = m } label: {
                        MarkedThumbnail(id: items[m].id, keep: decisions.mark(m, in: group, items) == .keep)
                            .frame(width: 64, height: 64)
                            .overlay {
                                RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: m == photo ? 3 : 0)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 3)
        }
    }

    private var actions: some View {
        let deleting = decisions.deleteCount(group, items)
        return HStack {
            Button("Keep all") {
                decisions.keepAll(group, items)
                onDone()
            }
            .buttonStyle(.bordered)
            if deleting == group.members.count {
                Button("Delete all \(deleting)") { confirmDeleteAll = true }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button(deleting == 0 ? "Confirm" : "Confirm: delete \(deleting)", action: confirm)
                    .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.large)
    }

    private func confirm() {
        decisions.accept(group, items)
        onDone()
    }
}

/// Time, resolution, size, and what the keeper rules look at.
private struct PhotoInfo: View {
    let item: ScanItem
    let suggested: Bool
    let size: Int64?
    @State private var asset: PHAsset?

    var body: some View {
        VStack(spacing: 2) {
            Text(details).monospacedDigit()
            if !badges.isEmpty { Text(badges) }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .task(id: item.id) {
            asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: allAssetsOptions()).firstObject
        }
    }

    private var details: String {
        var parts = [item.date.formatted(date: .omitted, time: .standard)]
        if let asset {
            parts.append("\(asset.pixelWidth)×\(asset.pixelHeight)")
            if asset.mediaType == .video {
                parts.append("Video · " + Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
            }
        }
        if let size, size > 0 { parts.append(size.formatted(.byteCount(style: .file))) }
        return parts.joined(separator: " · ")
    }

    private var badges: String {
        var parts: [String] = []
        if suggested { parts.append("Suggested") }
        if item.isFavorite { parts.append("★ Favorite") }
        if item.isEdited { parts.append("Edited") }
        if item.isBurstPick { parts.append("Burst pick") }
        if item.isInUserAlbum { parts.append("In an album") }
        return parts.joined(separator: " · ")
    }
}

/// A photo loaded at screen size (downloaded from iCloud if needed), with pinch and double-tap zoom.
struct ZoomablePhoto: View {
    let id: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image { ZoomableImage(image: image) } else { ProgressView() }
        }
        .task(id: id) { image = await loadImage(id, side: 2048, contentMode: .aspectFit) }
    }
}

/// UIScrollView zoom: at 1× it doesn't scroll, so the page view's swipe still works.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    /// Fits the image view to the visible area while not zoomed. `UIImageView(image:)` alone would keep
    /// the image's own size (2048 pt), which shows the photo zoomed in.
    final class FittingScrollView: UIScrollView {
        weak var imageView: UIImageView?

        override func layoutSubviews() {
            super.layoutSubviews()
            if zoomScale == 1 { imageView?.frame = bounds }
        }
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = FittingScrollView()
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.delegate = context.coordinator
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        scroll.addSubview(imageView)
        scroll.imageView = imageView
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = gesture.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
                scroll.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
            }
        }
    }
}
