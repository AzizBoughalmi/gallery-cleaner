# Image Similarity (DINOv2)

Experimental tool: upload two images, get DINOv2 similarity scores plus patch-level heatmaps in a Gradio UI. Priority is **simple and easy to evolve** — prefer small, readable changes over abstractions.

## Run

```bash
.venv/bin/python app.py        # UI at http://127.0.0.1:7860
.venv/bin/pip install -r requirements.txt
```

Always use `.venv/bin/python` (Python 3.14, torch with MPS on Apple Silicon). Git repo (public on GitHub as `gallery-cleaner`), no test suite.

**Goal:** an on-device iPhone photo cleaner (v1 = pick two photos and compare, done; v2 = scan and group, per `docs/V2_SPEC.md`; v3 = review and delete, per `docs/V3_SPEC.md`; tested on an iPhone). The Python app is the prototype/reference. See `README.md` and `docs/TECHNICAL.md`.

## iPhone app

- `ios/` SwiftUI + Core ML, iOS 17. Xcode project is **generated** by XcodeGen from `ios/project.yml` (`cd ios && xcodegen`); don't hand-edit the `.pbxproj`.
- `export_coreml.py` builds `ios/PhotoCleaner/DINOv2Small.mlpackage` and checks it against PyTorch. Run it with `.venv-export/bin/python` (Python 3.12; coremltools has no 3.14 wheels), **not** `.venv`.
- Model I/O contract: input `image` (RGB 224×224), outputs `cls` (1,384) and `patches` (1,256,384), float32. Normalization is inside the model.
- Type-check Swift without Xcode: see "Verifying changes" in `docs/TECHNICAL.md`.
- **No iPhone at hand** (no cable, phone not reachable, or iOS platform not downloaded): build and run it as a Mac Catalyst app. It scans the Mac's Photos library, which is the iPhone's library if iCloud Photos is on. Build from a copy so `ios/` stays iPhone-only, and keep `ios/project.yml` unchanged:
  ```bash
  S=<scratchpad>/macapp; rm -rf $S && mkdir -p $S && cp -R ios/project.yml ios/PhotoCleaner $S && cd $S
  sed -i '' 's/        SWIFT_VERSION: "5.0"/        SWIFT_VERSION: "5.0"\n        SUPPORTS_MACCATALYST: YES\n        CODE_SIGN_IDENTITY: "-"\n        CODE_SIGN_STYLE: Manual/; /CODE_SIGN_STYLE: Automatic/d' project.yml
  xcodegen && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project PhotoCleaner.xcodeproj \
    -scheme PhotoCleaner -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath $S/build build
  open $S/build/Build/Products/Debug-maccatalyst/PhotoCleaner.app
  ```
  `xcode-select` points to the Command Line Tools, hence `DEVELOPER_DIR`. Passing `SUPPORTS_MACCATALYST=YES` on the xcodebuild command line doesn't work: Xcode rejects the destination before it applies overrides. The Mac build doesn't cover background scanning (the iOS 26 code is excluded on Catalyst), phone speed, or the phone layout.

## Layout

- `similarity.py` — all model/scoring logic, no UI imports. Public API: `embed(image, model_name, resolution)` → `Embedding(cls, patches)`; `compare(img_a, img_b, model_name, resolution)` → `Comparison`. Usable from scripts/notebooks.
- `app.py` — Gradio Blocks UI only: inputs, `run()` handler, heatmap `overlay()`.
- `explo/` — one folder per experiment that validates a decision (Mac only, not the phone). Each has a README (question, how to run, findings, decision), its own `.venv` if it needs extra packages, and a git-ignored `out/`. Index in `explo/README.md`.

## Decisions

- **DINOv2, not DINOv3.** DINOv3 weights are gated on Hugging Face; the user chose DINOv2 (ungated, no login). Don't switch back unless asked. Models load via `transformers.AutoModel`, so any HF id or local path typed into the model dropdown works.
- Three scores: CLS cosine (main/global), mean-pooled patch cosine, and patch matching (mean of each patch's best-match cosine, averaged over both directions). Heatmaps show per-patch best-match similarity on a fixed [-1, 1] → colormap scale so images are comparable.
- **Keeper = aesthetic head** (user's choice, 2026-10-20). In a group, the suggested photo to keep is the one with the best score from `grantmwilkinson/dinov2-small-mlphead-aesthetic`, an MLP on the dinov2-small CLS (after favorite / edited / burst pick). It replaced Laplacian sharpness. Weights for the app: `.venv/bin/python export_aesthetic_head.py` → `ios/PhotoCleaner/AestheticHead.bin`. The head needs the **raw** CLS (`pooler_output`), not the L2-normalized one. See `explo/dinov2_aesthetic`.
- Preprocessing is done by hand (square resize to a multiple of the patch size, ImageNet normalization) rather than with `AutoImageProcessor`, so the patch grid is predictable.

## Gotchas

- DINOv2 patch size is 14 (not 16). Resolution is snapped down to a multiple of `config.patch_size`.
- `last_hidden_state` is `[CLS, registers..., patches...]`; skip `1 + config.num_register_tokens` (0 for plain dinov2, >0 for `dinov2-with-registers-*`).
- iPhone photos are HEIC: `app.py` calls `pillow_heif.register_heif_opener()` at import time so Gradio's PIL can open them. Keep it when refactoring.
- Models are cached in-process with `lru_cache(maxsize=2)`; first use of a model downloads it to `~/.cache/huggingface`.

## Quick check after changes

```bash
.venv/bin/python -c "
from PIL import Image, ImageOps; import urllib.request, io
img = Image.open(io.BytesIO(urllib.request.urlopen('http://images.cocodataset.org/val2017/000000039769.jpg').read()))
from similarity import compare
r = compare(img, ImageOps.mirror(img)); print(r.cls_cosine, r.mean_patch_cosine, r.patch_match)
"
```

Expected with `dinov2-small` @224: same image → 1.0 everywhere; mirrored ≈ 0.96 / 0.97 / 0.90; unrelated photo ≈ 0.0 CLS.
