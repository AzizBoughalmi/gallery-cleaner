"""Gradio UI: upload two images, see DINOv2 similarity scores and patch-match heatmaps."""

import gradio as gr
import numpy as np
from matplotlib import colormaps
from PIL import Image
from pillow_heif import register_heif_opener

from similarity import DEFAULT_MODEL, MODELS, compare

register_heif_opener()  # let PIL (and so Gradio) open iPhone HEIC/HEIF photos


def overlay(image: Image.Image, heat: np.ndarray, alpha: float = 0.5) -> Image.Image:
    """Blend a patch-level heatmap (values in [-1, 1]) over the image."""
    img = image.convert("RGB")
    norm = np.clip((heat + 1) / 2, 0, 1)  # cosine -> [0, 1], fixed scale so images are comparable
    colored = (colormaps["inferno"](norm)[..., :3] * 255).astype(np.uint8)
    heat_img = Image.fromarray(colored).resize(img.size, Image.NEAREST)
    return Image.blend(img, heat_img, alpha)


def run(img_a, img_b, model_name, resolution, alpha):
    if img_a is None or img_b is None:
        raise gr.Error("Upload two images.")
    r = compare(img_a, img_b, model_name, int(resolution))
    scores = (
        f"| Metric | Score |\n|---|---|\n"
        f"| **Global (CLS cosine)** | **{r.cls_cosine:.4f}** |\n"
        f"| Mean-pooled patches cosine | {r.mean_patch_cosine:.4f} |\n"
        f"| Patch matching (avg best match) | {r.patch_match:.4f} |\n\n"
        f"Patch grid: {r.heat_a.shape[0]}×{r.heat_a.shape[1]} · cosine range is [-1, 1]"
    )
    return scores, overlay(img_a, r.heat_a, alpha), overlay(img_b, r.heat_b, alpha)


with gr.Blocks(title="DINOv2 Image Similarity") as demo:
    gr.Markdown("# DINOv2 Image Similarity")
    with gr.Row():
        img_a = gr.Image(type="pil", label="Image A")
        img_b = gr.Image(type="pil", label="Image B")
    with gr.Row():
        model = gr.Dropdown(MODELS, value=DEFAULT_MODEL, label="Model", allow_custom_value=True)
        resolution = gr.Slider(112, 896, value=224, step=14, label="Resolution")
        alpha = gr.Slider(0, 1, value=0.5, step=0.05, label="Heatmap opacity")
    btn = gr.Button("Compare", variant="primary")
    scores = gr.Markdown()
    gr.Markdown("Heatmaps: brighter = that region has a close match somewhere in the other image.")
    with gr.Row():
        heat_a = gr.Image(label="A: best match in B")
        heat_b = gr.Image(label="B: best match in A")

    btn.click(run, [img_a, img_b, model, resolution, alpha], [scores, heat_a, heat_b])

if __name__ == "__main__":
    demo.launch()
