# TOPIQ-IAA: which photo to keep?

**Question.** In a group of similar photos, the app suggests a keeper using Laplacian sharpness (see `docs/V2_SPEC.md` § "Suggest a keeper", rule 4). Would an aesthetic model, [TOPIQ](https://github.com/chaofengc/IQA-PyTorch) IAA, pick the photo a human would keep more often?

**What it does.** `rank.py` takes a folder of photos, groups them with DINOv2 (CLS cosine ≥ threshold, same idea as the app's scan, without the time window), and scores each photo three ways:

| Score | Model | Range | Measures |
|---|---|---|---|
| `topiq_iaa` | TOPIQ, Swin backbone, trained on AVA | 1–10 | Aesthetics (composition, subject, light) |
| `topiq_nr` | TOPIQ, ResNet50, trained on KonIQ | 0–1 | Technical quality (blur, noise, exposure) |
| `sharpness` | Variance of the Laplacian | unbounded | What the app uses today |

Higher is better for all three. Photos are downscaled to 1024 px on the long side before scoring.
It writes `out/report.html` (each group's thumbnails sorted by IAA, with a badge on each method's pick) and `out/report.csv`.

## Run

```bash
cd explo/topiq_iaa
uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python -r requirements.txt   # once
.venv/bin/python rank.py ../../photos                  # or any folder of exported photos (HEIC ok)
open out/report.html
```

Options: `--threshold 0.9` to only group near-duplicates (the app's default), `0.7` (default here) to also group different shots of one scene.
First run downloads ~600 MB of weights to `~/.cache/torch/hub`. Runs on MPS, about 1 s per photo.

It imports `similarity.py` from the repo root for DINOv2. The root `.venv` (Python 3.14) isn't used; pyiqa gets its own Python 3.12 venv.

## Findings

First run on `photos/` (13 photos, 5 groups at 0.7):

- The three methods agree on 2 groups and disagree on 3.
- Within a group, IAA scores differ by only 0.04–0.4 on a 1–10 scale. They're useful for ranking, but there's no clear threshold for "much better".
- Sharpness and IAA often disagree, e.g. group 5 (`IMG_4054`/`4055`): sharpness strongly prefers 4055 (1025 vs 744), IAA prefers 4054 by a hair (4.61 vs 4.57).

Second run on a Photos export (446 compressed JPEGs, 51 groups at 0.7, `out/exported.html`):

- Each method's pick: all three agree in 13 groups, IAA = NR in 11, NR = sharpness in 7, IAA = sharpness in 5, and all three differ in 15.
- Within a group, IAA differs by 0.40 (median) to 2.0 (max). Across all photos IAA only spans 3.4–6.0.
- At 0.7 without a time window, some groups get huge (80, 36, 32 photos). Use `--threshold 0.85` or `0.9` for groups closer to what the app makes.
- Time per photo on the Mac (M-series GPU): TOPIQ-IAA 91 ms, TOPIQ-NR 158 ms, DINOv2-small 15 ms, sharpness 2 ms. A group of n photos costs n × that. IAA is ~6× DINOv2, so on the phone it would likely be expensive at scan time but fine if run only on grouped photos.

Third run, same export at `--threshold 0.9` (the app's default, `out/exported_090.html`): 59 groups, 203 photos, mostly pairs (40 groups of 2, largest 26).
All three agree in 20 groups, NR = sharpness in 17, IAA = NR in 11, IAA = sharpness in 6, all differ in 5. IAA spread within a group: median 0.22, max 1.5. Near-duplicates score almost the same on aesthetics; technical quality (NR, sharpness) separates them more.

### Smaller models (`compare_models.py`)

The 800 MB downloaded isn't what would ship: it's the Swin ImageNet backbone (365 MB, only used to build the model) plus the TOPIQ checkpoint (508 MB, fp32). What counts on the phone is params × bytes per weight.

```bash
.venv/bin/python compare_models.py ~/"images exported" out/exported_090.csv
```

| Model | Params | fp16 | int8 (est.) | Mac ms/photo | Same keeper as topiq_iaa (59 groups @0.9) | Spearman vs topiq_iaa (446 photos) |
|---|---|---|---|---|---|---|
| topiq_iaa (Swin) | 123.5 M | 247 MB | ~125 MB | 92 | 59/59 | 1.00 |
| topiq_iaa_res50 | 73.4 M | 147 MB | ~75 MB | 69 | 31/59 | 0.71 |
| nima (InceptionResNetV2) | 54.3 M | 109 MB | ~55 MB | 54 | 29/59 | 0.66 |

Picking at random would match topiq_iaa's keeper in ~25/59 groups (most groups are pairs). So the smaller models roughly agree with Swin on which photo looks better overall, but within near-duplicate groups they barely beat chance. That's expected: the Swin scores inside a group differ by only ~0.2, which is close to noise. Agreeing with Swin isn't ground truth either; the user's own picks are.

**To do:** look at the report and note, for each group, which photo you would keep, then count how often each method matches. Try it on a larger export (a few hundred photos with bursts and near-duplicates) before deciding.

**Decision:** pending.
