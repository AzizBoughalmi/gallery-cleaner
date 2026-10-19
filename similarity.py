"""DINOv2 embedding + similarity logic. UI-agnostic so it can be reused from scripts/notebooks."""

from dataclasses import dataclass
from functools import lru_cache

import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image
from transformers import AutoModel

# Any Hugging Face model id or local path works.
MODELS = [
    "facebook/dinov2-small",
    "facebook/dinov2-base",
    "facebook/dinov2-large",
    "facebook/dinov2-with-registers-small",
    "facebook/dinov2-with-registers-base",
]
DEFAULT_MODEL = MODELS[0]

IMAGENET_MEAN = (0.485, 0.456, 0.406)
IMAGENET_STD = (0.229, 0.224, 0.225)

DEVICE = "cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu"


@lru_cache(maxsize=2)
def load_model(name: str):
    return AutoModel.from_pretrained(name).to(DEVICE).eval()


def preprocess(image: Image.Image, resolution: int, patch_size: int) -> torch.Tensor:
    side = max(patch_size, resolution // patch_size * patch_size)
    img = image.convert("RGB").resize((side, side), Image.BICUBIC)
    x = torch.from_numpy(np.asarray(img, dtype=np.float32) / 255.0).permute(2, 0, 1)
    mean = torch.tensor(IMAGENET_MEAN).view(3, 1, 1)
    std = torch.tensor(IMAGENET_STD).view(3, 1, 1)
    return ((x - mean) / std).unsqueeze(0)


@dataclass
class Embedding:
    cls: torch.Tensor  # (D,)
    patches: torch.Tensor  # (H, W, D)


@torch.inference_mode()
def embed(image: Image.Image, model_name: str = DEFAULT_MODEL, resolution: int = 224) -> Embedding:
    model = load_model(model_name)
    cfg = model.config
    x = preprocess(image, resolution, cfg.patch_size).to(DEVICE)
    out = model(pixel_values=x)
    tokens = out.last_hidden_state[0]  # [CLS, registers..., patches...]
    n_prefix = 1 + getattr(cfg, "num_register_tokens", 0)
    grid = x.shape[-1] // cfg.patch_size
    patches = tokens[n_prefix:].reshape(grid, grid, -1)
    return Embedding(cls=out.pooler_output[0].float().cpu(), patches=patches.float().cpu())


@dataclass
class Comparison:
    cls_cosine: float  # global similarity from the CLS token
    mean_patch_cosine: float  # similarity of average-pooled patch features
    patch_match: float  # avg best-match patch similarity, both directions
    heat_a: np.ndarray  # (H, W) best-match similarity of each patch of A against B
    heat_b: np.ndarray  # (H, W) same for B against A


def compare(img_a: Image.Image, img_b: Image.Image, model_name: str = DEFAULT_MODEL, resolution: int = 224) -> Comparison:
    a = embed(img_a, model_name, resolution)
    b = embed(img_b, model_name, resolution)

    cls_cos = F.cosine_similarity(a.cls, b.cls, dim=0).item()
    mean_cos = F.cosine_similarity(a.patches.mean((0, 1)), b.patches.mean((0, 1)), dim=0).item()

    pa = F.normalize(a.patches.flatten(0, 1), dim=-1)
    pb = F.normalize(b.patches.flatten(0, 1), dim=-1)
    sim = pa @ pb.T  # (Na, Nb)
    best_a = sim.max(dim=1).values
    best_b = sim.max(dim=0).values

    return Comparison(
        cls_cosine=cls_cos,
        mean_patch_cosine=mean_cos,
        patch_match=((best_a.mean() + best_b.mean()) / 2).item(),
        heat_a=best_a.reshape(a.patches.shape[:2]).numpy(),
        heat_b=best_b.reshape(b.patches.shape[:2]).numpy(),
    )
