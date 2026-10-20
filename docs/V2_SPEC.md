# v2 spec: scan the library and group similar photos

Status: **implemented** (`ios/PhotoCleaner/LibraryScanner.swift`, `Grouping.swift`, `ScanView.swift`), not yet tested on a device.

## Goal

Find groups of similar photos in the user's library so that, in each group, one photo can be kept and the rest deleted. v2 **finds and shows** the groups. Deleting them is v3.

## User settings

| Setting | Range | Default | Notes |
|---|---|---|---|
| Date range | any start/end, or none | none (whole library) | Only photos whose `creationDate` falls inside the range are scanned. |
| Similarity threshold | 0.70 – 1.00, step 0.01 | 0.90 | Minimum CLS cosine for two photos to be "similar". Consecutive shots of a scene measured ~0.74, a mirrored copy ~0.95. |
| Time window | 1 – 60 min | 10 min | Only photos taken less than this far apart are compared. |

Changing the threshold or the window **does not require a rescan**: embeddings are cached, and regrouping takes a few seconds. The results screen can therefore show the threshold slider and update the groups live.

## What gets scanned

Everything in the library within the date range. Nothing is excluded:

- photos, screenshots, Live Photos (still image only), bursts (every frame), edited photos (current edited version)
- videos, using their poster frame
- hidden photos (`includeHiddenAssets = true`)
- photos only in iCloud ("Optimize iPhone Storage"): their local thumbnail is enough

Shared albums are not part of the user's library in PhotoKit and can't be deleted, so they don't appear.

If the user granted only **limited** photo access, scan the photos they allowed and show a banner explaining that the scan is partial.

## Pipeline

### 1. Fetch

`PHAsset.fetchAssets` with:
- `predicate`: `creationDate >= start AND creationDate <= end` (omitted if no range)
- `sortDescriptors`: `creationDate` ascending
- `includeHiddenAssets = true`

Assets without a `creationDate` (rare) are sorted using `modificationDate` instead.

### 2. Embed

For each asset not already in the cache:
1. Request a thumbnail with `PHImageManager` (target ~224 px, `isNetworkAccessAllowed = false`). If no local thumbnail exists, retry once with network access allowed. If that fails too, count the asset as **skipped** and show the count at the end.
2. Square-resize to 224×224, as in v1, so scores match the prototype.
3. Run DINOv2-small and keep the **CLS** output (384 floats). The patch output isn't needed for scanning.
4. Compute an **aesthetic** score from the raw CLS with a small MLP head (`AestheticHead`, see § 6). It's used to suggest which photo to keep.

Cost: ~10–20 ms per photo on the Neural Engine, so ~3–6 min for 20,000 photos. Embedding is the slow step. Everything after it takes seconds.

### 3. Cache

One file in Application Support, keyed by `PHAsset.localIdentifier`:

```
localIdentifier → { modificationDate, cls: [Float16 × 384], aesthetic: Float }
```

About 800 bytes per photo, so ~16 MB for 20,000 photos.

- An entry is valid while the asset's `modificationDate` hasn't changed. Editing a photo re-embeds it.
- Entries for assets that no longer exist are dropped at the end of each scan.
- The cache is written every few hundred photos, so an interrupted scan resumes where it stopped.

### 4. Compare

Walk the photos in date order. Compare each photo with every **earlier** photo taken less than *window* minutes before it. Similarity = cosine of the L2-normalized CLS vectors (a dot product).

Comparing only photos inside a time window, instead of only adjacent photos, still catches interleaved shots (sunset, friend, sunset again). A global all-pairs comparison or an ANN index (HNSW) isn't needed: inside a window there are rarely more than a few hundred photos.

### 5. Group

Groups are formed with **complete linkage**: a photo joins a group only if it is similar (≥ threshold) to **every** photo already in it. This avoids chaining, where A≈B and B≈C pulls A and C into the same group even though they look different (e.g. a slow panorama-like sequence).

Algorithm, in date order:
1. A group is *open* while its most recent photo was taken less than *window* ago.
2. For the current photo, find the open groups where its similarity to every member is ≥ threshold. Join the one with the highest mean similarity.
3. If none qualifies, start a new group with this photo.

Only groups of 2 or more photos are shown.

### 6. Suggest a keeper

In each group, one photo is suggested as the keeper. Rules, in order:
1. The user marked it as a favorite (`isFavorite`).
2. It was edited (`hasAdjustments`).
3. It's the burst photo the user picked (`burstSelectionTypes` contains `.userPick`).
4. Highest aesthetic score.
5. Highest resolution (`pixelWidth × pixelHeight`).
6. Most recent.

The aesthetic score comes from [`grantmwilkinson/dinov2-small-mlphead-aesthetic`](https://huggingface.co/grantmwilkinson/dinov2-small-mlphead-aesthetic), an MLP (384→256→1, 400 KB) trained on the frozen dinov2-small CLS token. It reuses the CLS the scan already computes, so it costs nothing extra. **This is the user's choice** (2026-10-20), made after looking at the results of [`explo/dinov2_aesthetic`](../explo/dinov2_aesthetic/), even though it agrees with sharpness or TOPIQ only a bit more often than chance and favours some content (landscapes) over other (people indoors). It replaced the variance of the Laplacian (sharpness), which is no longer computed. The score has no fixed scale: only compare photos with each other.

The other photos in the group are pre-selected as "to delete". The user can change the keeper or keep several. Selection is only stored here. Deleting is v3.

## Scan UX

- **Start screen:** date range (optional), threshold, window, **Scan** button.
- **During the scan:** progress bar with `3,412 / 12,000 photos · ~4 min left`, and a **Cancel** button. Photos already embedded stay cached, so the next scan restarts from there.
- **Background:** the scan continues when the user leaves the app (see below). Returning to the app shows the current progress.
- **Results screen:** list of groups, newest first. Each row shows the group's photos as thumbnails with the suggested keeper marked, the photo count, the date, and the lowest similarity in the group. A summary on top: "38 groups · 112 photos could be deleted · 640 MB". The threshold slider sits on top and updates the list live.

## Running in the background

iOS doesn't allow an app to run indefinitely in the background. The options:

| iOS version | Mechanism | Behavior |
|---|---|---|
| 26+ | `BGContinuedProcessingTask` | Made for this case: a task the user started keeps running after they leave the app, with a progress indicator shown by the system. The user can cancel it from there. |
| 17–25 | `beginBackgroundTask` | Only ~30 seconds after leaving the app. The scan then pauses and resumes when the app is opened again (the cache makes this free). |

Decision: the app keeps targeting iOS 17 and uses `BGContinuedProcessingTask` only when available (`if #available(iOS 26, *)`), falling back to `beginBackgroundTask` otherwise.

## Permissions

- Full library access: `PHPhotoLibrary.requestAuthorization(for: .readWrite)`, with `NSPhotoLibraryUsageDescription` in the Info.plist. `.readWrite` is needed for deletion in v3 anyway.
- v1's "compare two photos" screen keeps working with the photo picker and needs no permission.

## Calibrating before building

The defaults (0.90, 10 min) were chosen by the user. Optionally, a scan mode in the Python prototype can run the same pipeline on a folder of exported photos (with their dates) to check how groups look at different thresholds and windows.

## Out of scope for v2

- Deleting photos (v3). It will use `PHAssetChangeRequest.deleteAssets`: iOS always shows its own confirmation, and photos go to Recently Deleted.
- Detecting duplicates taken far apart in time (e.g. the same image saved twice months apart). Could be added later as a second pass over all pairs with a very high threshold.
- Videos compared on their content (v2 only uses the poster frame).
