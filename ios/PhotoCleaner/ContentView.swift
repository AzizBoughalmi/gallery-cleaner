// v1 UI: pick two photos from the gallery, compare them, show scores + patch heatmaps.

import PhotosUI
import SwiftUI

struct ContentView: View {
    @State private var itemA: PhotosPickerItem?
    @State private var itemB: PhotosPickerItem?
    @State private var imageA: UIImage?
    @State private var imageB: UIImage?
    @State private var result: Comparison?
    @State private var isRunning = false
    @State private var error: String?
    @State private var showHeatmaps = true
    @State private var opacity = 0.5

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    HStack(spacing: 12) {
                        PhotoSlot(title: "Photo A", item: $itemA, image: imageA, heat: overlay(\.heatA), opacity: opacity)
                        PhotoSlot(title: "Photo B", item: $itemB, image: imageB, heat: overlay(\.heatB), opacity: opacity)
                    }

                    Button {
                        Task { await compare() }
                    } label: {
                        Group {
                            if isRunning { ProgressView() } else { Text("Compare") }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(imageA == nil || imageB == nil || isRunning)

                    if let error {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }

                    if let r = result {
                        ScoresView(result: r)
                        Toggle("Show heatmaps", isOn: $showHeatmaps)
                        if showHeatmaps {
                            HStack {
                                Text("Opacity")
                                Slider(value: $opacity, in: 0...1)
                            }
                            Text("Brighter = that region has a close match somewhere in the other photo.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Photo Cleaner")
        }
        .onChange(of: itemA) { Task { imageA = await load(itemA) } }
        .onChange(of: itemB) { Task { imageB = await load(itemB) } }
    }

    private func overlay(_ heat: KeyPath<Comparison, [Float]>) -> CGImage? {
        guard showHeatmaps, let r = result else { return nil }
        return heatmapImage(r[keyPath: heat], grid: r.grid)
    }

    private func load(_ item: PhotosPickerItem?) async -> UIImage? {
        result = nil
        guard let item, let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else { return nil }  // UIImage reads HEIC natively
        return normalized(image)
    }

    private func compare() async {
        guard let a = imageA?.cgImage, let b = imageB?.cgImage else { return }
        isRunning = true
        error = nil
        defer { isRunning = false }
        do {
            result = try await Task.detached(priority: .userInitiated) {
                try sharedModel.get().compare(a, b)
            }.value
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// Loaded once, on first compare (takes a second or two the very first time).
private let sharedModel = Result { try SimilarityModel() }

/// Bakes in the EXIF orientation and downsizes big camera photos (the model only sees 224px anyway).
func normalized(_ image: UIImage, maxSide: CGFloat = 1024) -> UIImage {
    let scale = min(1, maxSide / max(image.size.width, image.size.height))
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard  // plain 8-bit sRGB
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
    }
}

struct PhotoSlot: View {
    let title: String
    @Binding var item: PhotosPickerItem?
    let image: UIImage?
    let heat: CGImage?
    let opacity: Double

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground))
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .overlay {
                            if let heat {
                                // The model sees the photo squashed to a square, so stretch the grid over the whole photo.
                                Image(decorative: heat, scale: 1).resizable().interpolation(.none).opacity(opacity)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.plus").font(.largeTitle)
                        Text(title).font(.headline)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(height: 220)
        }
        .buttonStyle(.plain)
    }
}

struct ScoresView: View {
    let result: Comparison

    var body: some View {
        VStack(spacing: 8) {
            row("Global (CLS cosine)", result.clsCosine, bold: true)
            row("Mean-pooled patches", result.meanPatchCosine)
            row("Patch matching", result.patchMatch)
            Text("Patch grid \(result.grid)×\(result.grid) · range [-1, 1] · \(Int(result.seconds * 1000)) ms")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ label: String, _ value: Float, bold: Bool = false) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(String(format: "%.4f", value)).monospacedDigit()
        }
        .fontWeight(bold ? .bold : .regular)
    }
}

/// Patch similarities in [-1, 1] -> small RGBA image using an inferno-like colormap (fixed scale, like the Python app).
func heatmapImage(_ values: [Float], grid: Int) -> CGImage? {
    let stops: [(Float, Float, Float)] = [(0, 0, 4), (87, 16, 110), (188, 55, 84), (249, 142, 9), (252, 255, 164)]
    var pixels = [UInt8]()
    pixels.reserveCapacity(values.count * 4)
    for v in values {
        let t = min(max((v + 1) / 2, 0), 1) * Float(stops.count - 1)
        let i = min(Int(t), stops.count - 2)
        let f = t - Float(i)
        let (a, b) = (stops[i], stops[i + 1])
        pixels += [UInt8(a.0 + (b.0 - a.0) * f), UInt8(a.1 + (b.1 - a.1) * f), UInt8(a.2 + (b.2 - a.2) * f), 255]
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(
        width: grid, height: grid, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: grid * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}
