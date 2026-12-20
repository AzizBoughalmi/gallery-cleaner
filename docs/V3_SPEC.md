# v3 spec: review groups and delete photos

Status: **implemented** (`Decisions.swift`, `ScanView.swift`, `GroupDetailView.swift`, `BasketView.swift`), tested on an iPhone.

## Goal

Let the user go through the groups found by v2 as fast as possible and delete the photos they don't want. The app saves time by suggesting a choice for each group. **The user makes every decision**: nothing goes into the basket, and nothing is deleted, without their action.

Principles:
- **One tap per obvious group.** The suggestion is shown up front and accepted with one tap from the list.
- **Look closer only when needed.** Any group can be opened in a large view, in any order. Groups don't have to be reviewed one after the other.
- **Decide first, delete once.** Decisions go into a basket. The basket is deleted in one batch, so iOS shows one confirmation.
- **Recoverable.** Deleted photos go to Recently Deleted for 30 days.

## Decisions

State is stored **per photo**, not per group, because groups change when the threshold or time window changes.

| Per photo | Values | Meaning |
|---|---|---|
| mark | keep / delete / none | `none` = follow the suggestion |
| reviewed | yes / no | the user confirmed the group this photo was in |

- A photo's **effective mark** is its explicit mark, or the suggestion if it has none: the keeper is *keep*, the others are *delete*, except protected photos (see below), which are *keep*.
- A group is **done** when all its members are reviewed, otherwise it is **to review**.
- **Accepting** a group (✓ on the list, or Confirm in the large view) writes the effective mark of every member as an explicit mark and sets them all to reviewed.
- **Keep all** marks every member *keep* and reviewed. The group then shows as done ("kept all") and doesn't come back as to review on later scans.
- **The basket** = photos that are reviewed and marked *delete*. Groups that haven't been reviewed add nothing to it.
- Changes made in the large view without confirming (toggling a photo, changing the keeper) are saved as explicit marks, but the group stays to review.
- If a regroup adds an unreviewed photo to a done group, the group goes back to to review. Its reviewed photos keep their marks, and the new photo follows the suggestion.

Decisions are saved in `Application Support/decisions.plist` (`localIdentifier → { mark, reviewed }`), written on every change. They survive app restarts and rescans. Entries for photos that no longer exist are dropped at the end of a scan.

### Protected photos

These are never pre-marked *delete*. They are pre-marked *keep* even when they aren't the keeper, so a group can have several pre-marked keepers:
- favorites (`isFavorite`)
- edited photos (`hasAdjustments`)
- photos in an album the user made (`.album` / `.albumRegular` collections, so not smart or shared albums). The scan lists these albums' photos once per scan.

The user can still mark them *delete* by hand.

## Screens

### 1. Group list (Scan tab results)

Replaces v2's results list. Settings and the scan controls stay on top, as in v2.

```
┌─────────────────────────────────────┐
│ Scan                  12 / 38 done  │
│─────────────────────────────────────│
│ Oct 12, 14:03 · 4 photos            │
│ ┌──────┐┌────┐┌────┐┌────┐          │
│ │★KEEP ││ 🗑 ││ 🗑 ││ 🗑 │    ( ✓ ) │
│ └──────┘└────┘└────┘└────┘          │
│─────────────────────────────────────│
│ ✓ Oct 11 · 3 photos · 2 in basket   │
│─────────────────────────────────────│
│ ⊘ Oct 10 · 2 photos · kept all      │
│─────────────────────────────────────│
│ 🗑 Basket: 87 photos · 512 MB    ›  │
└─────────────────────────────────────┘
```

- **Group order:** newest first, as in v2. Done groups stay where they are, shrunk to one line: "✓ date · N photos · K in basket" or "⊘ date · N photos · kept all".
- **Group row (to review):** header with date, photo count and lowest similarity. Then the thumbnails, with the effective marks shown on them: the keeper(s) larger (~110 pt) with a green check, the others smaller (~72 pt) with a trash badge and dimmed. The row **never scrolls sideways**, so the swipe actions work anywhere on it: at most 4 tiles, shrunk if needed to fit the screen. Groups of 5+ photos show 3 photos (kept ones first) and a "+N" tile that opens the large view on the first hidden photo.
- **Tap a thumbnail:** opens the large view on that photo. Thumbnails never toggle marks on the list, so a tap while scrolling can't change a decision.
- **✓ button** (or swipe the row right): accepts the group. The row shrinks with a haptic.
- **Swipe the row left:** Keep all.
- **Tap a done row:** shows the full row again, with "✓ Done" in its header. This changes no decision: the group stays done and its photos stay in the basket. Its thumbnails open the large view as usual. ✓ or a right swipe collapses it again, and a left swipe keeps all and collapses it. Which rows are expanded isn't saved.
- **Progress:** "12 / 38 done" in the navigation bar.
- **Basket bar:** pinned at the bottom whenever the basket isn't empty, with "🗑 Basket: N photos · size ›". Tapping it opens the basket.
- Changing the threshold or window regroups live as in v2. Decisions are kept because they are stored per photo.

### 2. Large view of a group

Opens as a full-screen sheet on top of the list. It's a vertical pager with **one group per page**, in list order: swipe up for the next group, down for the previous one.

```
┌─────────────────────────────────────┐
│ ‹ List        Group 5 / 38    ⌃  ⌄  │
│ ┌─────────────────────────────────┐ │
│ │                                 │ │
│ │          large photo            │ │
│ │                                 │ │
│ └─────────────────────────────────┘ │
│ 14:03:12 · 4032×3024 · 3.1 MB · ★   │
│ [✓ Keep | 🗑 Delete] [Keep only this]│
│  [ ✓ ] [ 🗑 ] [ 🗑 ] [ 🗑 ]           │
│  [ Keep all ]   [ Confirm: delete 3 ]│
└─────────────────────────────────────┘
```

- **Large photo:** loaded at screen size (`isNetworkAccessAllowed = true`, with a spinner while it downloads from iCloud). Pinch and double-tap to zoom. Swipe sideways to move between the group's photos.
- **Info line** for the current photo: time (to the second), resolution, file size, and badges for favorite, edited, burst pick, in album, video, and "Suggested" on the suggested keeper.
- **Mark of the photo shown:** a Keep / Delete segmented control, and **Keep only this**, which keeps the photo shown and marks the others *delete* (protected photos stay *keep*). Explicit controls rather than hidden gestures (an earlier tap-again / long-press version didn't work on the phone).
- **Filmstrip:** all photos of the group with their marks. Tapping a thumbnail shows it large.
- **Swipe up / down, or ⌃ ⌄ in the navigation bar:** the next or previous group in list order, whether it's done or not. Unconfirmed changes are kept as described in § Decisions.
- **Confirm: delete N:** accepts the group and moves to the **next group still to review** below it. If there's none, it returns to the list, scrolled to that group. If every photo is marked *delete*, the button becomes "Delete all N" in red, and tapping it asks for confirmation first.
- **Keep all:** marks the group "kept all" and moves on the same way.
- **‹ List:** returns to the list without confirming, scrolled to the group on screen.
- **Videos:** the poster frame is shown with a "Video · 0:12" badge. Playback is out of scope.

### 3. Basket

Opened from the basket bar.

```
┌─────────────────────────────────────┐
│ ‹ Scan          Basket              │
│ 87 photos · 512 MB                  │
│─────────────────────────────────────│
│ Sunday, October 12, 2026            │
│ [🗑][🗑][🗑]                           │
│ Saturday, October 11, 2026          │
│ [🗑][🗑]                              │
│ …                                   │
│─────────────────────────────────────│
│ Photos go to Recently Deleted for   │
│ 30 days. With iCloud Photos, they're│
│ also deleted on your other devices. │
│ [     Delete 87 photos (512 MB)    ]│
└─────────────────────────────────────┘
```

- A grid of the basket's photos, by day (newest first). The basket can hold photos that aren't in a group any more (after a regroup), so it doesn't use groups. Tapping a photo removes it from the basket (marks it *keep*), and tapping again puts it back. Long-press shows it large.
- **Clear** (top right) undoes the delete choices, after a confirmation. No photo is deleted. The basket photos' decisions are forgotten, so they follow the suggestion again and their groups go back to to review. Photos already taken out of the basket keep their *keep* mark. Then it returns to the list.
- The **Delete** button makes one call (see § Deleting). iOS shows its own confirmation.
- **On success:** a screen says "87 photos moved to Recently Deleted. To free 512 MB now, empty Recently Deleted in the Photos app." It has a single **Done** button that returns to the list. The deleted photos are removed from the scan results and the groups are regrouped. Groups left with one photo disappear.
- **If the user cancels the iOS confirmation:** nothing changes and the basket stays as it is.
- **On any other error:** show the error and keep the basket.

## Deleting

```swift
let assets = PHAsset.fetchAssets(withLocalIdentifiers: basketIDs, options: allAssetsOptions())
try await PHPhotoLibrary.shared().performChanges {
    PHAssetChangeRequest.deleteAssets(assets)
}
```

- **One call for the whole basket**, so iOS shows one confirmation. Photos go to Recently Deleted. The app can't empty it.
- The assets are re-fetched just before deleting. Photos that no longer exist (deleted elsewhere) are dropped from the basket silently.
- If the user cancelled (`PHPhotosError.userCancelled`), this isn't an error.
- After success, remove the deleted IDs from the decisions file and from the scan results. The embedding cache drops them at the end of the next scan, as for any photo deleted outside the app.
- With **limited** photo access, only the allowed photos can be deleted. That isn't an issue because only they are scanned.
- The size shown is the sum of `fileSize` over the photos' resources, as in v2's summary. It's the space freed once Recently Deleted is emptied (and, with iCloud Photos and "Optimize iPhone Storage", mostly iCloud space rather than phone space).

## Files

| File | Change |
|---|---|
| `Decisions.swift` (new) | The per-photo store: load, save, effective mark, accept, keep all, basket, prune. Pure logic plus file I/O, no UI. |
| `Grouping.swift` | `ScanItem` gains `isInUserAlbum` and `isProtected`. Protected photos are pre-marked *keep* (in `Decisions`, not in `suggestedKeeper`). |
| `LibraryScanner.swift` | Fills `isInUserAlbum`. `remove(_:)` drops deleted photos from the results. `existingAssetIDs(_:)` is shared by the cache and decision pruning. |
| `ScanView.swift` | New group rows, done rows (collapse/expand), swipe actions, progress, basket bar. Replaces the `toDelete` set with `Decisions`. |
| `GroupDetailView.swift` (new) | The large view. |
| `BasketView.swift` (new) | The basket and the delete call. |


## Out of scope for v3

- Accepting all suggestions with no review, or splitting groups by confidence. The user decided against both (2026-10-20).
- Emptying Recently Deleted: iOS doesn't allow apps to do it.
- Playing videos or Live Photos in the large view.
- Deleting photos that aren't in a group (e.g. all screenshots, blurry photos).
- Duplicates taken far apart in time (as in v2).
