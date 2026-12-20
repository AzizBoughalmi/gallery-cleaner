# Photo Cleaner: technical documentation

## Overview

```
 Gallery ──PhotosPicker──▶ UIImage ──normalize──▶ CGImage (≤1024px, upright, sRGB)
                                                      │
                                       Core ML resizes to 224×224 (square, stretched)
                                                      ▼
                                   DINOv2Small.mlpackage (Neural Engine / GPU / CPU)
                                     ├── cls     (1, 384)        global embedding
                                     └── patches (1, 256, 384)   16×16 grid of local embeddings
                                                      │
                                Similarity.swift (Accelerate / vDSP)
                                     ├── CLS cosine
                                     ├── mean-pooled patch cosine
                                     ├── patch matching (+ two 16×16 heatmaps)
                                                      ▼
                                       ContentView.swift (SwiftUI)
```

Everything runs on the device. The app makes no network calls.

## Components

### `export_coreml.py`: PyTorch → Core ML

- Loads `facebook/dinov2-small` with Hugging Face `transformers` and wraps it in a small module that:
  - takes pixels in `[0, 1]` and applies **ImageNet normalization inside the model**, so the app only has to resize the photo;
  - returns `pooler_output` (the layer-normed CLS token) and the patch tokens, skipping `1 + num_register_tokens` prefix tokens;
  - **precomputes the position embeddings** for the fixed 224×224 input. DINOv2's position embeddings are trained at 518px and resized with bicubic interpolation at runtime. Because the input size is fixed, the resized embeddings are computed once and baked in, which keeps the interpolation step out of the exported model.
- Converts with `coremltools` to an ML Program (`.mlpackage`): image input `image` (RGB, 224×224, scale 1/255), float32 outputs `cls` and `patches`, fp16 internal precision, minimum iOS 17.
- **Self-check:** runs PyTorch (fp32) and Core ML (fp16) on the same images and prints the three scores for each. Reference results:

  | Pair | Backend | CLS | Mean | Match |
  |---|---|---|---|---|
  | COCO cats, same | both | 1.0000 | 1.0000 | 1.0000 |
  | COCO cats, mirrored | torch | 0.9575 | 0.9755 | 0.9013 |
  | COCO cats, mirrored | coreml | 0.9575 | 0.9756 | 0.9015 |

- Needs Python ≤ 3.13 because `coremltools` has no 3.14 wheels; see the README for the `.venv-export` setup. The prototype's `.venv` stays on 3.14.

### `ios/PhotoCleaner/Similarity.swift`: scoring (Swift port of `similarity.py`)

- `SimilarityModel()` loads `DINOv2Small.mlmodelc` from the app bundle, which Xcode compiles from the `.mlpackage` at build time. If only the raw `.mlpackage` is found, it compiles it at runtime instead. `computeUnits = .all` lets iOS use the Neural Engine.
- `embed(CGImage) -> Embedding` builds the input with `MLFeatureValue(cgImage:constraint:options:)` and `.scaleFill`, so **Core ML does the square resize** (same as the Python `resize((side, side))`).
- `compare(a, b) -> Comparison` computes:
  - **CLS cosine**: the main, global score.
  - **Mean-patch cosine**: cosine of the average patch embedding.
  - **Patch matching**: L2-normalize every patch, compute `sim = A · Bᵀ` (256×256, `vDSP_mmul`), take each patch's best match in the other image, and average both directions. The per-patch best-match values are the heatmaps.
- `Comparison.seconds` records the time spent, to help size v2's library scan.

### `ios/PhotoCleaner/LibraryScanner.swift`: v2 library scan

Implements [V2_SPEC.md](V2_SPEC.md) steps 1–3.
- `LibraryScanner` (main actor, `ObservableObject`) asks for `.readWrite` photo access, runs `scanLibrary()` in a detached task, and publishes progress and the resulting `items: [ScanItem]`.
- `scanLibrary()` fetches every asset in the date range (hidden photos and all burst frames included), gets a ~224px thumbnail from `PHImageManager` (local first, network as fallback), embeds it, and scores the raw CLS with `AestheticHead` (see below). It uses its own model instance with `computeUnits = .cpuAndNeuralEngine`, because iOS doesn't allow GPU work in the background.
- `EmbeddingCache`: a binary plist at `Application Support/embeddings.plist`, keyed by `localIdentifier`, with Float16 CLS vectors and the aesthetic score. An entry is reused while the asset's `modificationDate` is unchanged and it has an aesthetic score (entries from older caches get re-embedded once). The cache is saved every 500 new embeddings and at the end. Entries for deleted photos are pruned after a full scan.
- Background: every scan takes a `beginBackgroundTask` (~30 s). On iOS 26+ it also submits a `BGContinuedProcessingTask` (identifier `<bundle id>.scan.<uuid>`, allowed by `BGTaskSchedulerPermittedIdentifiers` in `Info.plist`), which mirrors the progress in the system UI. Once that task launches, the UIKit one is ended; until then it covers the gap, so leaving the app right after tapping Scan doesn't suspend it. When either one expires, the scan is cancelled, the reason is shown in red, and the scan restarts automatically when the app comes back to the foreground. Cached photos are skipped, so it continues where it stopped. Events are logged to Console.app (category `scan`): `Continued task submitted / launched / expired`, `submit failed`, `Background time ran out`.

### `ios/PhotoCleaner/Aesthetic.swift`: keeper score

`AestheticHead` runs the MLP of [`grantmwilkinson/dinov2-small-mlphead-aesthetic`](https://huggingface.co/grantmwilkinson/dinov2-small-mlphead-aesthetic) (`Linear(384→256) → GELU → Linear(256→1)`) on the model's raw `cls` output, with `vDSP_mmul`. Weights are in `AestheticHead.bin` (raw float32, 386 KB), written by `.venv/bin/python export_aesthetic_head.py`. The head isn't part of the Core ML model, so the model's I/O contract is unchanged. Checked against PyTorch on 5 photos: same scores to 4 decimals. Choice and findings: [`explo/dinov2_aesthetic`](../explo/dinov2_aesthetic/).

### `ios/PhotoCleaner/Grouping.swift`: v2 grouping

Pure logic, no UIKit or PhotoKit. `groupSimilar(items, threshold, window)` walks the date-sorted items and does complete-linkage grouping inside the time window. `suggestedKeeper()` applies the keeper rules (favorite, edited, burst pick, aesthetic score, resolution, date). It compiles on macOS on its own, for quick tests with synthetic vectors.

### `ios/PhotoCleaner/Decisions.swift`: v3 review state

Pure logic plus file I/O, no UI. A keep/delete mark (or none = follow the suggestion) and a `reviewed` flag **per photo**, so decisions survive regrouping. A group is done when all its members are reviewed. The basket is every reviewed photo marked delete. Saved to `Application Support/decisions.plist` on every change. `ScanItem.isProtected` (favorite, edited, in a user album) photos are suggested *keep*. Compiles on macOS with `Grouping.swift` for quick tests.

### `ios/PhotoCleaner/ScanView.swift`: scan and review list

One `List`: settings (date range, threshold slider 0.70–1.00, time window stepper 1–60 min), the Scan button or progress bar, then one section per group. Threshold and window are stored with `@AppStorage`. Changing them reruns `groupSimilar` on the cached items (debounced, off the main thread) without rescanning. Groups to review show their marks (at most 4 tiles, the last one "+N" for bigger groups, shrunk with `ViewThatFits` so the row never scrolls and swipes always work) and a ✓ button (swipe right = accept, swipe left = keep all). Done groups shrink to one line, and tapping that line expands them back to a full row (`expanded`, UI-only). Tapping a thumbnail opens `GroupDetailView`. A bar pinned at the bottom opens `BasketView`. File sizes come from `PHAssetResource`'s `fileSize`, which isn't public API. After each scan, decisions for photos that no longer exist are dropped.

### `ios/PhotoCleaner/GroupDetailView.swift`: v3 large view

Full-screen cover. A vertical `ScrollView` with `.scrollTargetBehavior(.paging)` and one `GroupPage` per group (`containerRelativeFrame(.vertical)`, position bound with `scrollPosition(id:)`), so swipe up/down changes group. Each page has a page `TabView` over the group's photos, each a `UIScrollView` wrapped for pinch and double-tap zoom (at 1× it doesn't scroll, so paging still works). Its `layoutSubviews` fits the image view to the bounds while not zoomed: `UIImageView(image:)` alone keeps the image's own 2048 pt size, which showed photos zoomed in. Images load at 2048 px with network access, for iCloud-only photos. A Keep/Delete segmented control and a "Keep only this" button change the shown photo's mark. Filmstrip taps only select the photo. Confirm and Keep all scroll to the next group still to review, or close the view if there's none.

### `ios/PhotoCleaner/BasketView.swift`: v3 basket and delete

Snapshot of the basket when opened (so photos you take out stay visible), by day. One `PHAssetChangeRequest.deleteAssets` call in `performChanges` for the whole basket, so iOS asks once. `PHPhotosError.userCancelled` is not an error. **Clear** removes the basket photos' decisions (no deletion), so their groups are to review again. On success the deleted IDs leave the decisions and the scan results (`LibraryScanner.remove`).

`PhotoCleanerApp.swift` shows two tabs: **Scan** (v2) and **Compare** (v1).

### `ios/PhotoCleaner/ContentView.swift`: v1 compare UI

- Two `PhotosPicker` slots (`matching: .images`). Picked items are loaded as `Data` → `UIImage`, which decodes HEIC natively.
- `normalized()` redraws the image at ≤1024px with `scale = 1` and standard range. This applies the EXIF orientation (iPhone photos are often stored rotated) and keeps memory low. The model only sees 224px anyway.
- Comparison runs in a detached task so the UI never freezes. The model is loaded once, lazily (`sharedModel`).
- Heatmaps: `heatmapImage()` maps `[-1, 1]` to an inferno-like colormap on a fixed scale (same as the Python app), as a 16×16 `CGImage`. It's drawn stretched over the photo without smoothing, because the model saw the photo stretched to a square.

### `ios/project.yml`: Xcode project definition

The `.xcodeproj` is generated by [XcodeGen](https://github.com/yonaskolb/XcodeGen) from this file. Edit `project.yml` rather than the project in Xcode when possible, then run `cd ios && xcodegen`. Key settings:

| Setting | Value | Why |
|---|---|---|
| Deployment target | iOS 17 | `onChange` API, Core ML ML Programs; covers iPhone XS and newer |
| Bundle id | `com.aziz.photocleaner` | Must be unique per Apple account |
| Info.plist | generated + `PhotoCleaner/Info.plist` | `NSPhotoLibraryUsageDescription` comes from `INFOPLIST_KEY_*`. `BGTaskSchedulerPermittedIdentifiers` is an array, which `INFOPLIST_KEY_*` can't express, so it goes in the `info:` block, which XcodeGen writes to `PhotoCleaner/Info.plist` |
| Swift version | 5 | Avoids Swift 6 strict-concurrency friction while things are moving fast |
| Device family | iPhone, portrait | Keep the UI simple |

## Design decisions

- **Native SwiftUI + Core ML rather than a web app.** The end goal is a photo cleaner, which needs PhotoKit to read the whole library and delete photos. A web app can do neither.
- **DINOv2-small @ 224.** 22M parameters, a 41 MB model, and about 25–75 ms per pair measured on a Mac. Fast enough to scan thousands of photos on a phone. Larger models or resolutions can be exported with `--model` / `--resolution`, but the app assumes the output names `cls` and `patches`.
- **fp16 weights.** Halves the size compared with fp32. Scores move by less than 0.003 compared with PyTorch.
- **Photo-library permission only for the scan.** The Compare tab uses `PhotosPicker`, which needs none. The Scan tab asks for `.readWrite` access when you first tap Scan. v3 needs write access to delete.

## Verifying changes

1. **Model:** `.venv-export/bin/python export_coreml.py --check <photos...>`. PyTorch and Core ML rows should match.
2. **Swift code without an iPhone:** it type-checks against the Mac Catalyst SDK (works with only the Command Line Tools installed):
   ```bash
   cd ios/PhotoCleaner && SDK=$(xcrun --show-sdk-path)
   swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0-macabi -sdk $SDK \
     -F $SDK/System/iOSSupport/System/Library/Frameworks -I $SDK/System/iOSSupport/usr/lib/swift *.swift
   ```
   The iOS 26 `BGContinuedProcessingTask` code is unavailable on Mac Catalyst, so it sits inside `#if !targetEnvironment(macCatalyst)` and this check skips it. Only an Xcode build checks it.
   `Similarity.swift` has no UIKit dependency, so it can also be compiled into a macOS command-line test together with the `.mlpackage`. Run this way, it matched Python within about 0.02. The small gap comes from Core ML's resize differing from PIL's bicubic.
3. **On the phone:** same photo twice gives 1.0000 everywhere; a photo and a mirrored or cropped copy gives a high score; unrelated photos give a CLS score near 0.

## Known limitations (v1)

- The square resize distorts the aspect ratio. It matches the Python prototype, but a center crop or padding could be tried later.
- Only the first frame of Live Photos is used, and videos can't be picked.
- With a free Apple ID, the installed app expires after 7 days.

## v2 and v3

Specified in [V2_SPEC.md](V2_SPEC.md) (library scan, grouping, background scanning) and [V3_SPEC.md](V3_SPEC.md) (review and delete).
