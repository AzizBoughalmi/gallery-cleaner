# Explos

Small, throwaway experiments that answer one question to validate a product decision. They run on the Mac, not the phone.

Each explo is a folder with:
- `README.md`: the question, how to run it, and what we found / decided.
- its own `.venv` and `requirements.txt` if it needs extra packages (keeps the root `.venv` clean).
- `out/` for generated reports (git-ignored: it contains thumbnails of personal photos).

| Explo | Question | Status |
|---|---|---|
| [topiq_iaa](topiq_iaa/) | Can TOPIQ-IAA pick the photo to keep in a group of similar shots, better than Laplacian sharpness? | Running, no conclusion yet |
| [dinov2_aesthetic](dinov2_aesthetic/) | Can a tiny aesthetic head on our DINOv2 CLS embedding pick the keeper, for free? | Decided: **yes**, the user chose it to suggest the keeper in the app |
