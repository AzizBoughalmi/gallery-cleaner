// Aesthetic score used to suggest which photo of a group to keep (docs/V2_SPEC.md § "Suggest a keeper").
// A small MLP trained on the frozen dinov2-small CLS token (grantmwilkinson/dinov2-small-mlphead-aesthetic):
// Linear(384->256) -> GELU -> Linear(256->1). Weights in AestheticHead.bin, from export_aesthetic_head.py.
// No fixed scale (roughly -4…+7, higher = better): only compare photos with each other.

import Accelerate
import Foundation

final class AestheticHead: Sendable {
    private let w1: [Float]  // (hidden, dim) row-major
    private let b1: [Float]  // (hidden)
    private let w2: [Float]  // (hidden)
    private let b2: Float
    private let dim = 384, hidden = 256

    init() throws {
        guard let url = Bundle.main.url(forResource: "AestheticHead", withExtension: "bin") else {
            throw NSError(domain: "PhotoCleaner", code: 2, userInfo: [NSLocalizedDescriptionKey: "AestheticHead.bin not found in app bundle"])
        }
        let data = try Data(contentsOf: url)
        var all = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = all.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        guard all.count == hidden * dim + hidden + hidden + 1 else {
            throw NSError(domain: "PhotoCleaner", code: 3, userInfo: [NSLocalizedDescriptionKey: "AestheticHead.bin has the wrong size"])
        }
        w1 = Array(all[0 ..< hidden * dim])
        b1 = Array(all[hidden * dim ..< hidden * dim + hidden])
        w2 = Array(all[hidden * dim + hidden ..< hidden * dim + 2 * hidden])
        b2 = all[hidden * dim + 2 * hidden]
    }

    /// `cls` is the model's raw `cls` output (not L2-normalized).
    func score(_ cls: [Float]) -> Float {
        var h = [Float](repeating: 0, count: hidden)
        vDSP_mmul(w1, 1, cls, 1, &h, 1, vDSP_Length(hidden), 1, vDSP_Length(dim))  // W1 · cls
        h = vDSP.add(h, b1).map { 0.5 * $0 * (1 + erff($0 / Float(2).squareRoot())) }  // exact GELU, as nn.GELU()
        return vDSP.dot(h, w2) + b2
    }
}
