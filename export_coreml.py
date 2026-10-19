"""Convert DINOv2 to a Core ML model for the iPhone app, then check it matches PyTorch.

Run with the export venv (coremltools has no Python 3.14 wheels):
    .venv-export/bin/python export_coreml.py                      # dinov2-small @224
    .venv-export/bin/python export_coreml.py --check photos/*.HEIC # also compare real photos

The Core ML model takes a 224x224 RGB image (0-255) and returns:
    cls     (1, D)       pooler_output (layer-normed CLS token)
    patches (1, N, D)    patch tokens, N = (224/14)^2 = 256, row-major grid
ImageNet normalization happens inside the model, so the app only has to resize.
"""

import argparse
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from PIL import Image, ImageOps
from pillow_heif import register_heif_opener
from transformers import AutoModel

register_heif_opener()

IMAGENET_MEAN = (0.485, 0.456, 0.406)
IMAGENET_STD = (0.229, 0.224, 0.225)


class Wrapper(torch.nn.Module):
    """pixels in [0, 1] -> (cls, patches). Bakes in normalization and the fixed-size position embeddings."""

    def __init__(self, model, side: int):
        super().__init__()
        self.model = model
        self.n_prefix = 1 + getattr(model.config, "num_register_tokens", 0)
        self.register_buffer("mean", torch.tensor(IMAGENET_MEAN).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor(IMAGENET_STD).view(1, 3, 1, 1))
        # Input size is fixed, so precompute the interpolated position embeddings once
        # (avoids a bicubic interpolate op in the traced graph).
        emb = model.embeddings
        with torch.no_grad():
            dummy = torch.zeros(1, 1 + (side // model.config.patch_size) ** 2, model.config.hidden_size)
            pos = emb.interpolate_pos_encoding(dummy, side, side)
        emb.interpolate_pos_encoding = lambda embeddings, height, width: pos

    def forward(self, pixels):
        out = self.model(pixel_values=(pixels - self.mean) / self.std)
        return out.pooler_output, out.last_hidden_state[:, self.n_prefix :]


def load_rgb(path_or_img, side: int) -> Image.Image:
    img = path_or_img if isinstance(path_or_img, Image.Image) else Image.open(path_or_img)
    return ImageOps.exif_transpose(img).convert("RGB").resize((side, side), Image.BICUBIC)


def scores(a, b):
    """Same three scores as similarity.compare, on numpy (cls, patches) pairs."""
    cos = lambda x, y: float(x @ y / (np.linalg.norm(x) * np.linalg.norm(y)))
    pa = a[1] / np.linalg.norm(a[1], axis=1, keepdims=True)
    pb = b[1] / np.linalg.norm(b[1], axis=1, keepdims=True)
    sim = pa @ pb.T
    return cos(a[0], b[0]), cos(a[1].mean(0), b[1].mean(0)), float((sim.max(1).mean() + sim.max(0).mean()) / 2)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--model", default="facebook/dinov2-small")
    p.add_argument("--resolution", type=int, default=224)
    p.add_argument("--out", default="ios/PhotoCleaner/DINOv2Small.mlpackage")
    p.add_argument("--check", nargs="*", default=[], help="extra image paths to compare PyTorch vs Core ML")
    args = p.parse_args()

    model = AutoModel.from_pretrained(args.model, attn_implementation="eager").eval()
    side = args.resolution // model.config.patch_size * model.config.patch_size
    wrapper = Wrapper(model, side).eval()

    example = torch.rand(1, 3, side, side)
    traced = torch.jit.trace(wrapper, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="cls", dtype=np.float32), ct.TensorType(name="patches", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = f"{args.model} @ {side}px: CLS + patch embeddings (patch size {model.config.patch_size})"
    mlmodel.user_defined_metadata["patch_size"] = str(model.config.patch_size)
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(args.out)
    print(f"saved {args.out}")

    # --- Check: Core ML (fp16) vs PyTorch (fp32) on the same resized pixels ---
    def run_torch(img):
        x = torch.from_numpy(np.asarray(img, dtype=np.float32) / 255.0).permute(2, 0, 1)[None]
        with torch.no_grad():
            c, pt = wrapper(x)
        return c[0].numpy(), pt[0].numpy()

    def run_coreml(img):
        out = mlmodel.predict({"image": img})
        return np.asarray(out["cls"], dtype=np.float32)[0], np.asarray(out["patches"], dtype=np.float32)[0]

    import io
    import urllib.request

    cat = Image.open(io.BytesIO(urllib.request.urlopen("http://images.cocodataset.org/val2017/000000039769.jpg").read()))
    pairs = [("same", cat, cat), ("mirrored", cat, ImageOps.mirror(cat))]
    paths = args.check
    pairs += [(f"{Path(a).name} vs {Path(b).name}", a, b) for a, b in zip(paths, paths[1:])]

    print(f"{'pair':40s} {'backend':8s} {'cls':>7s} {'mean':>7s} {'match':>7s}")
    for name, a, b in pairs:
        ia, ib = load_rgb(a, side), load_rgb(b, side)
        for backend, fn in (("torch", run_torch), ("coreml", run_coreml)):
            s = scores(fn(ia), fn(ib))
            print(f"{name[:40]:40s} {backend:8s} {s[0]:7.4f} {s[1]:7.4f} {s[2]:7.4f}")


if __name__ == "__main__":
    main()
