"""Writes the aesthetic head's weights for the iPhone app: ios/PhotoCleaner/AestheticHead.bin.

The head (grantmwilkinson/dinov2-small-mlphead-aesthetic) is a small MLP trained on the frozen
dinov2-small CLS token: Linear(384->256) -> GELU -> Linear(256->1). Higher = better.
It picks the suggested keeper in a group (see explo/dinov2_aesthetic). Swift side: Aesthetic.swift.

File layout, raw little-endian float32, no header:
    W1 (256, 384) row-major | b1 (256) | W2 (256) | b2 (1)

    .venv/bin/python export_aesthetic_head.py
"""

from pathlib import Path

import numpy as np
import torch
from huggingface_hub import hf_hub_download

REPO = "grantmwilkinson/dinov2-small-mlphead-aesthetic"
OUT = Path(__file__).parent / "ios" / "PhotoCleaner" / "AestheticHead.bin"


def main():
    sd = torch.load(hf_hub_download(REPO, "dinov2-small_MLPHead_best.pt"), map_location="cpu", weights_only=True)
    parts = [sd["net.0.weight"], sd["net.0.bias"], sd["net.3.weight"], sd["net.3.bias"]]
    flat = np.concatenate([p.float().numpy().ravel() for p in parts]).astype("<f4")
    OUT.write_bytes(flat.tobytes())
    print(f"{OUT}  {flat.size} floats, {OUT.stat().st_size / 1024:.0f} KB")


if __name__ == "__main__":
    main()
