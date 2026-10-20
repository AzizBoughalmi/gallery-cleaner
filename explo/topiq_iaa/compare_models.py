"""Can a smaller aesthetic model replace TOPIQ-IAA (Swin)? Needs a CSV from rank.py (for the groups).

For each candidate: size on the phone (params, fp16 MB), Mac speed, how often it picks the same keeper
as topiq_iaa in groups, and rank correlation with topiq_iaa over all photos.

    .venv/bin/python compare_models.py ~/"images exported" out/exported_090.csv
"""

import csv
import sys
import time
from collections import defaultdict
from pathlib import Path

import numpy as np
import pyiqa
import torch

from PIL import Image

from rank import DEVICE, crop32, load

CANDIDATES = ["topiq_iaa", "topiq_iaa_res50", "nima"]


def short384(img: Image.Image) -> Image.Image:
    """topiq_iaa_res50 resizes the short side to 384; pre-size so the long side is a multiple of 32 (MPS crash otherwise)."""
    k = 384 / min(img.size)
    w, h = (round(img.width * k / 32) * 32, 384) if img.width >= img.height else (384, round(img.height * k / 32) * 32)
    return img.resize((w, h), Image.BICUBIC)


PREP = {"topiq_iaa_res50": short384}


def spearman(a, b):
    ra, rb = np.argsort(np.argsort(a)), np.argsort(np.argsort(b))
    return float(np.corrcoef(ra, rb)[0, 1])


def main():
    folder, groups_csv = Path(sys.argv[1]), Path(sys.argv[2])
    rows = list(csv.DictReader(open(groups_csv)))
    files = [r["file"] for r in rows]
    groups = defaultdict(list)
    for i, r in enumerate(rows):
        if r["group"]:
            groups[r["group"]].append(i)
    groups = list(groups.values())
    imgs = [crop32(load(next(folder.rglob(f)))) for f in files]  # crop32: res50 crashes on MPS otherwise

    scores, stats = {}, {}
    for name in CANDIDATES:
        m = pyiqa.create_metric(name, device=DEVICE)
        params = sum(p.numel() for p in m.net.parameters())
        with torch.inference_mode():
            prep = PREP.get(name, lambda im: im)
            for im in imgs[:3]:
                m(prep(im))  # warm-up
            torch.mps.synchronize() if DEVICE == "mps" else None
            t = time.time()
            scores[name] = np.array([m(prep(im)).item() for im in imgs])
            torch.mps.synchronize() if DEVICE == "mps" else None
        stats[name] = (params, (time.time() - t) / len(imgs) * 1000)
        del m

    ref = scores["topiq_iaa"]
    ref_pick = [max(g, key=lambda i: ref[i]) for g in groups]
    print(f"{len(imgs)} photos, {len(groups)} groups\n")
    print(f"{'model':18} {'params':>8} {'fp16 MB':>8} {'ms/photo':>9} {'same keeper':>12} {'spearman':>9}")
    for name in CANDIDATES:
        s = scores[name]
        same = sum(max(g, key=lambda i: s[i]) == p for g, p in zip(groups, ref_pick))
        params, ms = stats[name]
        print(f"{name:18} {params / 1e6:7.1f}M {params * 2 / 1e6:8.0f} {ms:9.0f} {same:>5}/{len(groups):<6} {spearman(s, ref):9.2f}")


if __name__ == "__main__":
    main()
