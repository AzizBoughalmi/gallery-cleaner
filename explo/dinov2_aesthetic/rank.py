"""Which photo to keep? Same question as ../topiq_iaa, with an aesthetic head that runs on the DINOv2 CLS
embedding we already compute (grantmwilkinson/dinov2-small-mlphead-aesthetic) instead of a second model.

Groups photos like the app (docs/V2_SPEC.md: date order, time window, complete linkage), then ranks each group:

- aesthetic  : MLP head on the DINOv2-small CLS token, unknown scale (centred near 0), higher is better
- sharpness  : variance of the Laplacian, the heuristic the iPhone app uses today
- topiq_iaa, topiq_nr : copied from ../topiq_iaa/out/exported.csv when the file name matches (not recomputed)

    ../../.venv/bin/python rank.py ~/"images exported" --threshold 0.95 --window 1440
"""

import argparse
import base64
import csv
import html
import io
import sys
from datetime import datetime
from pathlib import Path

import numpy as np
import pillow_heif
import torch
import torch.nn as nn
from huggingface_hub import hf_hub_download
from PIL import Image, ImageOps

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))  # repo root, for similarity.py
from similarity import embed  # noqa: E402

pillow_heif.register_heif_opener()

EXTS = {".jpg", ".jpeg", ".png", ".heic", ".heif"}
MAX_SIDE = 1024
TOPIQ_CSV = Path(__file__).parent.parent / "topiq_iaa" / "out" / "exported.csv"


def load_head() -> nn.Module:
    """Linear(384->256) -> GELU -> Dropout -> Linear(256->1), trained on a frozen dinov2-small CLS."""
    path = hf_hub_download("grantmwilkinson/dinov2-small-mlphead-aesthetic", "dinov2-small_MLPHead_best.pt")
    sd = torch.load(path, map_location="cpu", weights_only=True)
    head = nn.Sequential(nn.Linear(384, 256), nn.GELU(), nn.Dropout(0.3), nn.Linear(256, 1))
    head.load_state_dict({k.removeprefix("net."): v for k, v in sd.items()})
    return head.eval()


def taken_at(path: Path, img: Image.Image) -> datetime:
    """EXIF DateTimeOriginal, else DateTime, else the file's modification time."""
    exif = img.getexif()
    for value in (exif.get_ifd(0x8769).get(36867), exif.get(306)):
        try:
            return datetime.strptime(value, "%Y:%m:%d %H:%M:%S")
        except (TypeError, ValueError):
            pass
    return datetime.fromtimestamp(path.stat().st_mtime)


def sharpness(img: Image.Image) -> float:
    g = np.asarray(img.convert("L"), dtype=np.float32)
    lap = g[:-2, 1:-1] + g[2:, 1:-1] + g[1:-1, :-2] + g[1:-1, 2:] - 4 * g[1:-1, 1:-1]
    return float(lap.var())


def group(cls: np.ndarray, dates: list[datetime], threshold: float, window_s: float) -> list[list[int]]:
    """Port of groupSimilar in ios/PhotoCleaner/Grouping.swift. Indices must be in date order."""
    open_, closed = [], []  # each: {"members": [...], "last": datetime}
    for i, d in enumerate(dates):
        closed += [g for g in open_ if (d - g["last"]).total_seconds() >= window_s]
        open_ = [g for g in open_ if (d - g["last"]).total_seconds() < window_s]
        best, best_mean = None, -np.inf
        for g in open_:
            sims = cls[g["members"]] @ cls[i]
            if sims.min() >= threshold and sims.mean() > best_mean:
                best, best_mean = g, sims.mean()
        if best:
            best["members"].append(i)
            best["last"] = d
        else:
            open_.append({"members": [i], "last": d})
    groups = [g["members"] for g in closed + open_ if len(g["members"]) > 1]
    return sorted(groups, key=lambda g: dates[g[0]], reverse=True)  # newest first, like the app


def thumb_uri(img: Image.Image) -> str:
    t = img.copy()
    t.thumbnail((320, 320))
    buf = io.BytesIO()
    t.save(buf, "JPEG", quality=80)
    return "data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode()


def report(rows: list[dict], groups: list[list[int]], thumbs: dict[int, str], methods: list[str], args) -> str:
    def fmt(r: dict) -> str:
        parts = [f'aesthetic {r["aesthetic"]:.2f}', f'sharp {r["sharpness"]:.0f}']
        if r.get("topiq_iaa") != "":
            parts += [f'IAA {float(r["topiq_iaa"]):.2f}', f'NR {float(r["topiq_nr"]):.3f}']
        return " · ".join(parts)

    def card(i: int, picks: list[str]) -> str:
        r = rows[i]
        badges = "".join(f'<span class="pick {m}">{m}</span>' for m in picks)
        return (
            f'<figure><img src="{thumbs[i]}"><figcaption><b>{html.escape(r["file"])}</b><br>'
            f'{r["date"]}<br>{fmt(r)}<br>{badges}</figcaption></figure>'
        )

    sections = []
    for n, g in enumerate(groups, 1):
        best = {m: max(g, key=lambda i: float(rows[i][m])) for m in methods}
        agree = "all agree" if len(set(best.values())) == 1 else "methods disagree"
        spread = max(rows[i]["aesthetic"] for i in g) - min(rows[i]["aesthetic"] for i in g)
        cards = "".join(card(i, [m for m in methods if best[m] == i]) for i in sorted(g, key=lambda i: -rows[i]["aesthetic"]))
        sections.append(f"<h2>Group {n} · {len(g)} photos · {agree} · aesthetic spread {spread:.2f}</h2><div class=row>{cards}</div>")

    return f"""<!doctype html><meta charset=utf-8><title>DINOv2 aesthetic explo</title>
<style>
body{{font:14px system-ui;margin:24px;background:#fafafa}} .row{{display:flex;flex-wrap:wrap;gap:12px}}
figure{{margin:0;background:#fff;padding:8px;border-radius:8px;box-shadow:0 1px 3px #0002;width:320px}}
img{{max-width:320px;max-height:320px;display:block;margin:auto}} figcaption{{margin-top:6px;line-height:1.5}}
.pick{{background:#64748b;color:#fff;border-radius:4px;padding:1px 6px;margin-right:4px;font-size:12px}} .pick.aesthetic{{background:#2563eb}}
</style>
<h1>Which photo to keep? (DINOv2 aesthetic head)</h1>
<p>Grouped like the app: CLS cosine ≥ {args.threshold} with every member, time window {args.window} min. {len(groups)} groups,
{sum(map(len, groups))} of {len(rows)} photos. Sorted by the aesthetic head. Badges show which photo each method would keep.</p>
{''.join(sections)}"""


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder", type=Path)
    ap.add_argument("--threshold", type=float, default=0.9, help="CLS cosine with every group member (app default 0.9)")
    ap.add_argument("--window", type=float, default=10, help="minutes (app default 10)")
    ap.add_argument("--out", type=Path, default=Path(__file__).parent / "out" / "report.html")
    args = ap.parse_args()

    paths = [p for p in args.folder.rglob("*") if p.suffix.lower() in EXTS]
    if not paths:
        sys.exit(f"no photos in {args.folder}")

    topiq = {}
    if TOPIQ_CSV.exists():
        with open(TOPIQ_CSV) as f:
            topiq = {r["file"]: r for r in csv.DictReader(f)}

    head = load_head()
    rows, imgs, cls = [], [], []
    with torch.inference_mode():
        for k, p in enumerate(paths, 1):
            raw = Image.open(p)
            date = taken_at(p, raw)
            img = ImageOps.exif_transpose(raw).convert("RGB")
            img.thumbnail((MAX_SIDE, MAX_SIDE), Image.BICUBIC)
            c = embed(img).cls
            t = topiq.get(p.name, {})
            rows.append({
                "file": p.name,
                "date": date,
                "aesthetic": head(c[None]).item(),
                "sharpness": sharpness(img),
                "topiq_iaa": t.get("topiq_iaa", ""),
                "topiq_nr": t.get("topiq_nr", ""),
            })
            cls.append(c.numpy())
            imgs.append(img)
            print(f"[{k}/{len(paths)}] {p.name}  {date}  aesthetic {rows[-1]['aesthetic']:.2f}  sharp {rows[-1]['sharpness']:.0f}")

    order = sorted(range(len(rows)), key=lambda i: rows[i]["date"])
    rows, imgs = [rows[i] for i in order], [imgs[i] for i in order]
    cls = np.stack([cls[i] for i in order])
    cls /= np.linalg.norm(cls, axis=1, keepdims=True)
    groups = group(cls, [r["date"] for r in rows], args.threshold, args.window * 60)

    methods = ["aesthetic", "sharpness"]
    if all(rows[i]["topiq_iaa"] != "" for g in groups for i in g):
        methods += ["topiq_iaa", "topiq_nr"]

    args.out.parent.mkdir(parents=True, exist_ok=True)
    thumbs = {i: thumb_uri(imgs[i]) for g in groups for i in g}
    args.out.write_text(report(rows, groups, thumbs, methods, args))
    in_group = {i: n for n, g in enumerate(groups, 1) for i in g}
    with open(args.out.with_suffix(".csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["group", *rows[0].keys()])
        w.writeheader()
        for i, r in enumerate(rows):
            w.writerow({"group": in_group.get(i, ""), **r})

    print(f"\n{len(groups)} groups, {sum(map(len, groups))} photos → {args.out}")
    for m in methods[1:]:
        same = sum(max(g, key=lambda i: float(rows[i]["aesthetic"])) == max(g, key=lambda i: float(rows[i][m])) for g in groups)
        print(f"aesthetic picks the same keeper as {m}: {same}/{len(groups)}")
    rand = sum(1 / len(g) for g in groups)
    print(f"(random would match ~{rand:.0f}/{len(groups)})")


if __name__ == "__main__":
    main()
