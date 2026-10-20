"""Which photo to keep? Groups similar photos with DINOv2, then ranks each group three ways:

- topiq_iaa  : aesthetic quality (TOPIQ trained on AVA), 1-10, higher is better
- topiq_nr   : technical quality (TOPIQ trained on KonIQ: blur, noise, exposure), 0-1, higher is better
- sharpness  : variance of the Laplacian, the heuristic the iPhone app uses today

Writes an HTML report (thumbnails + scores + each method's pick) and a CSV.

    .venv/bin/python rank.py ../../photos
    .venv/bin/python rank.py ~/Desktop/export --threshold 0.8 --out report.html
"""

import argparse
import base64
import csv
import html
import io
import sys
from pathlib import Path

import numpy as np
import pillow_heif
import pyiqa
import torch
import torch.nn.functional as F
from PIL import Image, ImageOps

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))  # repo root, for similarity.py
from similarity import DEVICE, embed  # noqa: E402

pillow_heif.register_heif_opener()

EXTS = {".jpg", ".jpeg", ".png", ".heic", ".heif"}
METHODS = ["topiq_iaa", "topiq_nr", "sharpness"]
MAX_SIDE = 1024  # photos are downscaled before scoring (12 MP is slow and the models weren't trained on it)


def load(path: Path) -> Image.Image:
    img = ImageOps.exif_transpose(Image.open(path)).convert("RGB")
    img.thumbnail((MAX_SIDE, MAX_SIDE), Image.BICUBIC)
    return img


def crop32(img: Image.Image) -> Image.Image:
    """Center-crop to multiples of 32: topiq_nr's pooling crashes on MPS otherwise."""
    w, h = img.width // 32 * 32, img.height // 32 * 32
    left, top = (img.width - w) // 2, (img.height - h) // 2
    return img.crop((left, top, left + w, top + h))


def sharpness(img: Image.Image) -> float:
    g = np.asarray(img.convert("L"), dtype=np.float32)
    lap = g[:-2, 1:-1] + g[2:, 1:-1] + g[1:-1, :-2] + g[1:-1, 2:] - 4 * g[1:-1, 1:-1]
    return float(lap.var())


def group(cls: torch.Tensor, threshold: float) -> list[list[int]]:
    """Connected components of the 'CLS cosine >= threshold' graph (same idea as the app's scan)."""
    sim = (F.normalize(cls, dim=-1) @ F.normalize(cls, dim=-1).T).numpy()
    parent = list(range(len(cls)))

    def find(i):
        while parent[i] != i:
            i = parent[i]
        return i

    for i, j in zip(*np.nonzero(np.triu(sim >= threshold, k=1))):
        parent[find(j)] = find(i)
    groups: dict[int, list[int]] = {}
    for i in range(len(cls)):
        groups.setdefault(find(i), []).append(i)
    return sorted(groups.values(), key=lambda g: (-len(g), g[0]))


def thumb(img: Image.Image) -> Image.Image:
    t = img.copy()
    t.thumbnail((320, 320))
    return t


def thumb_uri(t: Image.Image) -> str:
    buf = io.BytesIO()
    t.save(buf, "JPEG", quality=80)
    return "data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode()


def report(rows: list[dict], groups: list[list[int]], thumbs: list[str], threshold: float) -> str:
    def card(i: int, picks: list[str]) -> str:
        r = rows[i]
        badges = "".join(f'<span class="pick">{m}</span>' for m in picks)
        return (
            f'<figure><img src="{thumbs[i]}"><figcaption><b>{html.escape(r["file"])}</b><br>'
            f'IAA {r["topiq_iaa"]:.2f} · NR {r["topiq_nr"]:.3f} · sharp {r["sharpness"]:.0f}<br>{badges}</figcaption></figure>'
        )

    sections = []
    for n, g in enumerate(groups, 1):
        if len(g) < 2:
            continue
        best = {m: max(g, key=lambda i: rows[i][m]) for m in METHODS}
        agree = "all agree" if len(set(best.values())) == 1 else "methods disagree"
        cards = "".join(card(i, [m for m in METHODS if best[m] == i]) for i in sorted(g, key=lambda i: -rows[i]["topiq_iaa"]))
        sections.append(f"<h2>Group {n} · {len(g)} photos · {agree}</h2><div class=row>{cards}</div>")
    singles = [g[0] for g in groups if len(g) == 1]
    if singles:  # no thumbnails: on a full library they'd make the report huge
        sections.append(f"<h2>Ungrouped · {len(singles)} photos</h2><p>Scores in the CSV.</p>")

    return f"""<!doctype html><meta charset=utf-8><title>TOPIQ-IAA explo</title>
<style>
body{{font:14px system-ui;margin:24px;background:#fafafa}} .row{{display:flex;flex-wrap:wrap;gap:12px}}
figure{{margin:0;background:#fff;padding:8px;border-radius:8px;box-shadow:0 1px 3px #0002;width:320px}}
img{{max-width:320px;max-height:320px;display:block;margin:auto}} figcaption{{margin-top:6px;line-height:1.5}}
.pick{{background:#2563eb;color:#fff;border-radius:4px;padding:1px 6px;margin-right:4px;font-size:12px}}
</style>
<h1>Which photo to keep?</h1>
<p>Grouped by DINOv2 CLS cosine ≥ {threshold}. Sorted by TOPIQ-IAA. Badges show which photo each method would keep.</p>
{''.join(sections)}"""


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder", type=Path)
    ap.add_argument("--threshold", type=float, default=0.7, help="DINOv2 CLS cosine to group photos (default 0.7: different shots of a scene)")
    ap.add_argument("--out", type=Path, default=Path(__file__).parent / "out" / "report.html")
    args = ap.parse_args()

    paths = sorted(p for p in args.folder.rglob("*") if p.suffix.lower() in EXTS)  # recursive: Photos libraries nest originals
    if not paths:
        sys.exit(f"no photos in {args.folder}")

    iaa = pyiqa.create_metric("topiq_iaa", device=DEVICE)
    nr = pyiqa.create_metric("topiq_nr", device=DEVICE)

    rows, thumbs, cls = [], [], []
    with torch.inference_mode():
        for k, p in enumerate(paths, 1):
            img = load(p)
            rows.append({
                "file": p.name,
                "topiq_iaa": iaa(img).item(),
                "topiq_nr": nr(crop32(img)).item(),
                "sharpness": sharpness(img),
            })
            cls.append(embed(img).cls)
            thumbs.append(thumb(img))
            print(f"[{k}/{len(paths)}] {p.name}  IAA {rows[-1]['topiq_iaa']:.2f}  NR {rows[-1]['topiq_nr']:.3f}  sharp {rows[-1]['sharpness']:.0f}")

    groups = group(torch.stack(cls), args.threshold)

    args.out.parent.mkdir(parents=True, exist_ok=True)
    grouped = {i for g in groups if len(g) > 1 for i in g}
    thumbs = [thumb_uri(t) if i in grouped else "" for i, t in enumerate(thumbs)]
    args.out.write_text(report(rows, groups, thumbs, args.threshold))
    with open(args.out.with_suffix(".csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["group", *rows[0].keys()])
        w.writeheader()
        for n, g in enumerate(groups, 1):
            for i in g:
                w.writerow({"group": n if len(g) > 1 else "", **rows[i]})
    print(f"\n{sum(len(g) > 1 for g in groups)} groups → {args.out}")


if __name__ == "__main__":
    main()
