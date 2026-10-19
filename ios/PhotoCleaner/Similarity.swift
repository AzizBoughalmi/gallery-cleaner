// On-device DINOv2 similarity: a Swift port of similarity.py.
// The Core ML model (see export_coreml.py) takes a 224x224 RGB image and returns
// `cls` (1, D) and `patches` (1, N, D); normalization is baked into the model.

import Accelerate
import CoreGraphics
import CoreML
import Vision

struct Embedding {
    let cls: [Float]      // (D)
    let patches: [Float]  // (N * D), row-major, rows = patches in grid order
    let n: Int            // number of patches (grid * grid)
    let d: Int            // embedding size
}

struct Comparison {
    let clsCosine: Float        // global similarity from the CLS token (main score)
    let meanPatchCosine: Float  // similarity of average-pooled patch features
    let patchMatch: Float       // avg best-match patch similarity, both directions
    let heatA: [Float]          // (grid * grid) best-match similarity of each patch of A against B
    let heatB: [Float]          // same for B against A
    let grid: Int
    let seconds: Double         // total time for both embeddings + scoring
}

final class SimilarityModel: @unchecked Sendable {
    private let model: MLModel
    private let constraint: MLImageConstraint

    init(computeUnits: MLComputeUnits = .all) throws {  // .all = Neural Engine when available
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        // Xcode compiles DINOv2Small.mlpackage into DINOv2Small.mlmodelc inside the app bundle.
        var url = Bundle.main.url(forResource: "DINOv2Small", withExtension: "mlmodelc")
        if url == nil, let pkg = Bundle.main.url(forResource: "DINOv2Small", withExtension: "mlpackage") {
            url = try MLModel.compileModel(at: pkg)  // fallback if it was copied uncompiled
        }
        guard let url else { throw NSError(domain: "PhotoCleaner", code: 1, userInfo: [NSLocalizedDescriptionKey: "DINOv2Small model not found in app bundle"]) }
        model = try MLModel(contentsOf: url, configuration: config)
        constraint = model.modelDescription.inputDescriptionsByName["image"]!.imageConstraint!
    }

    /// Square-resizes the image to the model input (like the Python version) and returns its embeddings.
    func embed(_ image: CGImage) throws -> Embedding {
        let input = try MLFeatureValue(
            cgImage: image, constraint: constraint,
            options: [.cropAndScale: VNImageCropAndScaleOption.scaleFill.rawValue])
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": input]))
        let cls = MLShapedArray<Float>(out.featureValue(for: "cls")!.multiArrayValue!)
        let patches = MLShapedArray<Float>(out.featureValue(for: "patches")!.multiArrayValue!)
        return Embedding(cls: cls.scalars, patches: patches.scalars, n: patches.shape[1], d: patches.shape[2])
    }

    func compare(_ a: CGImage, _ b: CGImage) throws -> Comparison {
        let start = Date()
        let ea = try embed(a)
        let eb = try embed(b)

        let clsCos = cosine(ea.cls, eb.cls)
        let meanCos = cosine(meanRow(ea), meanRow(eb))

        // sim = normalize(A) @ normalize(B)^T, shape (Na, Nb)
        let pa = normalizedRows(ea), pb = normalizedRows(eb)
        var pbT = [Float](repeating: 0, count: eb.n * eb.d)
        vDSP_mtrans(pb, 1, &pbT, 1, vDSP_Length(eb.d), vDSP_Length(eb.n))
        var sim = [Float](repeating: 0, count: ea.n * eb.n)
        vDSP_mmul(pa, 1, pbT, 1, &sim, 1, vDSP_Length(ea.n), vDSP_Length(eb.n), vDSP_Length(ea.d))

        var bestA = [Float](repeating: -1, count: ea.n)
        var bestB = [Float](repeating: -1, count: eb.n)
        for i in 0..<ea.n {
            for j in 0..<eb.n {
                let s = sim[i * eb.n + j]
                if s > bestA[i] { bestA[i] = s }
                if s > bestB[j] { bestB[j] = s }
            }
        }

        return Comparison(
            clsCosine: clsCos,
            meanPatchCosine: meanCos,
            patchMatch: (vDSP.mean(bestA) + vDSP.mean(bestB)) / 2,
            heatA: bestA, heatB: bestB,
            grid: Int(Double(ea.n).squareRoot()),
            seconds: Date().timeIntervalSince(start))
    }
}

private func cosine(_ a: [Float], _ b: [Float]) -> Float {
    vDSP.dot(a, b) / (vDSP.sumOfSquares(a).squareRoot() * vDSP.sumOfSquares(b).squareRoot())
}

private func meanRow(_ e: Embedding) -> [Float] {
    var sum = [Float](repeating: 0, count: e.d)
    for i in 0..<e.n { sum = vDSP.add(sum, e.patches[i * e.d ..< (i + 1) * e.d]) }
    return vDSP.divide(sum, Float(e.n))
}

private func normalizedRows(_ e: Embedding) -> [Float] {
    var out = e.patches
    for i in 0..<e.n {
        let row = e.patches[i * e.d ..< (i + 1) * e.d]
        let norm = max(vDSP.sumOfSquares(row).squareRoot(), 1e-12)
        out.replaceSubrange(i * e.d ..< (i + 1) * e.d, with: vDSP.divide(row, norm))
    }
    return out
}
