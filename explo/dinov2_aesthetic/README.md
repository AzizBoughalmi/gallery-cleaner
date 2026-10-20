# DINOv2 aesthetic head: a free keeper score?

**Question.** [`grantmwilkinson/dinov2-small-mlphead-aesthetic`](https://huggingface.co/grantmwilkinson/dinov2-small-mlphead-aesthetic) is a tiny MLP (384→256→1, ~100k params, 400 KB) trained on a frozen `dinov2-small` CLS token, which the app already computes for every photo. If it picked good keepers, the phone would get an aesthetic score at almost no cost, with no second model. Does it beat sharpness or match TOPIQ-IAA (see [`../topiq_iaa`](../topiq_iaa/))?

**What it does.** `rank.py` groups photos **like the app** (port of `groupSimilar` in `ios/PhotoCleaner/Grouping.swift`: date order from EXIF, time window, complete linkage), then scores each photo with the head and with Laplacian sharpness. TOPIQ-IAA/NR scores are copied from `../topiq_iaa/out/exported.csv` by file name, not recomputed. Writes `out/*.html` (groups sorted by the head, a badge on each method's pick) and `out/*.csv`.

The head gets our CLS (`similarity.embed`, whole photo squashed to 224×224, as on the phone), not the model card's resize 256 + center-crop 224. Scores shift by up to ~1 point between the two; the ranking on a test image didn't change.

## Run

Uses the root `.venv` (no extra packages). First run downloads the 400 KB head.

```bash
cd explo/dinov2_aesthetic
../../.venv/bin/python rank.py ~/"images exported" --threshold 0.95 --window 1440 --out out/exported_095_1day.html
open out/exported_095_1day.html
```

## Findings

Photos export (446 JPEGs), threshold 0.95, window 1 day: 36 groups, 79 photos (32 pairs, 3 triples, one group of 6).

- **Within groups, barely better than chance.** Head picks the same keeper as sharpness 21/36, TOPIQ-NR 21/36, TOPIQ-IAA 19/36. Random would match ~17/36. For reference, TOPIQ-NR = sharpness 24/36, IAA = sharpness 18/36. All four agree in 9 groups.
- **Not correlated with TOPIQ-IAA** across all 446 photos (Spearman −0.07; vs NR 0.18, vs sharpness 0.19).
- **It mostly scores content, not quality.** Highest (≈ +6): landscapes, sky, beach, and also iPhone lock-screen screenshots. Lowest (≈ −3): mirror selfies, people indoors, FaceTime screenshots. Range −3.5 to +6.6 over the library, but within a near-duplicate group the spread is small (median 0.21, max 1.0), since the CLS of near-duplicates is almost identical.
- That last point is structural: the head only sees the CLS, and grouping at 0.95 means the CLS vectors in a group are nearly the same, so the head can hardly separate them. A blur-sensitive head would need patch tokens or a technical-quality training set.

**Decision (2026-10-20): use it.** After looking at the report, the user prefers this head's picks and chose it to suggest the keeper in the app, despite the numbers above. It replaces sharpness in the keeper rules (`docs/V2_SPEC.md` § 6), after favorite / edited / burst pick. Implemented in `ios/PhotoCleaner/Aesthetic.swift`, weights from `export_aesthetic_head.py`.
