# Face Similar Search — Technical Plan

> Status: proposal (no code yet). Written 2026-12-10.
>
> Goal: add face-aware "find similar" to DigUp — both "find the same person across
> photos" and "find who a person looks most like" (e.g. "which actor, among the movie
> posters on my disk, does this person resemble"). This fills the clearest gap next to
> full album apps (QNAP QuMagie, Google/Apple Photos): their dedicated face recognition
> (ArcFace/InsightFace + CLIP-style object search) vs DigUp's general-purpose multimodal
> embedding.

---

## 1. Why the current embedding isn't enough for faces

DigUp's "Find Similar / Search by a file" uses **EmbeddingGemma 2**'s multimodal vector.
It relates **content by meaning and scene** — two beach photos, two clauses about a lease —
because the vector is dominated by the *whole* image: layout, colors, objects, background.

A face is usually a small part of the frame. Two photos of the same person, one in a
kitchen and one at the beach, can land far apart in that space because the background
change outweighs the similar face. So:

- **Same person, cross-scene** → general embedding underperforms a dedicated face model.
- **"Looks like actor X"** → needs face *identity* similarity (is this face close to that
  poster's face), which is exactly what a face-embedding model measures and a general
  multimodal vector does not.

Conclusion: this needs a **dedicated face model**, not a cleverer use of EmbeddingGemma 2.

## 2. The two capabilities, and why they share one model

| Capability | What it answers | Scale | Typical use |
|---|---|---|---|
| **Same person** | "show every photo of this person" | 1:N within your disk | group/recall |
| **Looks like** | "who does this person resemble" | 1:N across *different people* | the actor-poster game |

Both reduce to one primitive: **face → vector**, then nearest-neighbour over stored face
vectors. "Same person" and "looks like" differ only in thresholds and post-filtering
(same-person wants tight clusters + temporal/quality de-dupe; looks-like wants top-k with
no identity assumption), not in the model.

So one model serves both. This is the key design point that keeps the feature small.

## 3. Model choice

### Detection (find faces in an image)
- **RetinaFace** or **MTCNN** (or SCRFD) — outputs face bounding boxes + five landmarks
  (eyes, nose, mouth corners). Lightweight, ONNX-friendly, permissive licenses.
- We need landmarks because **alignment** (rotate/scale/crop the face to a canonical pose)
  is what makes the subsequent embedding robust across angles.

### Embedding (face → vector)
- **ArcFace** (insightface's `w600k`-family MobileFaceNet / IR-SE50) or **FaceNet** —
  a trained CNN that maps an aligned face to a 128–512-d vector where cosine distance ≈
  "how much the same person". These are the models behind QNAP/Google/Apple's face
  features. **License caveat:** the widely-used InsightFace `buffalo_l` weights
  (`w600k_r50.onnx` + `det_10g.onnx`) are **non-commercial research only**, and the
  training data (WebFace600K / MS1M) is too — see §3.1. The *code* is MIT, the *weights*
  are not.
- Vector dim is the only part our index stores verbatim (see §5): typical 128 or 512 floats.

### Why not YOLO
YOLO is a general object detector, not a face *recognizer*. It can find "a face" but does
not produce an identity/similarity vector. We might use it (or RetinaFace/SCRFD) for the
*detection* step, but the embedding step needs ArcFace/FaceNet/InsightFace, not YOLO.

### Runtime
These run as ONNX. DigUp already ships an inference layer (llama.cpp for the embedding
model) — the face models would run through a small ONNX runtime we vendor (e.g.
`onnxruntime`) rather than llama.cpp, since llama.cpp doesn't host these CNN face models.
This is the main *new* dependency.

### 3.1 Model download source (huggingface / hf-mirror)

The face models must ride DigUp's existing download-source mechanism (already present for
EmbeddingGemma 2: Settings → General → huggingface.co or hf-mirror.com), **not** a separate
download path. hf-mirror mirrors `huggingface.co` path-for-path (`https://hf-mirror.com/<repo>/resolve/main/<file>`),
so the *candidate* repos below work there in principle.

Concrete candidates (as of 2026-12):

- [`public-data/insightface`](https://huggingface.co/public-data/insightface) — the full
  `buffalo_l` pack: `models/buffalo_l/det_10g.onnx` (16.9 MB detector) and
  `models/buffalo_l/w600k_r50.onnx` (174 MB ArcFace recognizer).
- [`globalnebula/insightface-buffalo-l-onnx`](https://huggingface.co/globalnebula/insightface-buffalo-l-onnx) —
  a repackaged mirror of just those two ONNX files (renamed `scrfd_10g.onnx` /
  `arcface_w600k_r50.onnx`) with a one-zip `buffalo_l.zip`.

**Not guaranteed:** a repo existing on huggingface.co does not guarantee hf-mirror has it
warm/cached until someone requests it. So before committing to a source, verify both URLs
from the target region (curl each `resolve` URL against hf-mirror.com). If neither mirror has
a clean copy, we self-host the two ONNX files on our own release assets (38 MB-ish for the
detector + 174 MB for the recognizer is well within release-asset limits) and treat them as
part of the model download step.

Also reuse DigUp's existing **verification** step: the download is SHA-256 checked against a
pinned checksum (the main model already does this), so the face model too must be pinned —
never fetched blind.

### 3.2 License / redistribution — decide before bundling

The InsightFace `buffalo_l` **weights are non-commercial research only** (and WebFace600K /
MS1M training data likewise). Shipping them inside DigUp-Enhanced — even free-of-charge —
sits in a grey area. Three options, in order of cleanliness:

1. **Let the user fetch the face model on first use** (like the main 865 MB model):
   DigUp prompts to download `det_10g.onnx` + `w600k_r50.onnx` from the chosen source, rather
   than bundling the weights in the installer. The *code* stays MIT; the *weights* are the
   user's own download, which keeps the repo/installer clean.
2. **Pick a permissively-licensed recognizer instead of ArcFace.** The model landscape
   changes fast; there may be Apache/MIT face-embedding weights (e.g. FaceNet variants or
   newer open-license models) that clear this entirely. Since ArcFace here is *not* the only
   option, this is worth a deliberate search before committing.
3. **Self-host a non-commercial pack**, clearly labeled, optional, default-off. Worst of both
   worlds legally (still non-commercial weights, now redistributed) — avoid unless 1 and 2
   fail.

Recommendation: **default to (1)**, keep (2) as a standing decision to revisit — the whole
point of the "find similar" thread is that the exact recognizer model is swappable, so pick
one whose license doesn't hand us a problem.

## 4. Where it hooks into DigUp

Face indexing is a **new segment kind** alongside the existing `image` segment:

- `SegmentKind` gains `case face` (and the vector's `Modality` stays `image`, or a new
  `Modality.face` if we want independent z-normalization — see §7).
- In `Indexer.images(...)` (where an image is embedded today), after the existing
  `addSegment(.image, ...)`, we additionally:
  1. detect faces in the decoded image,
  2. align and crop each face,
  3. embed each face to a `face` vector,
  4. `addSegment(file:, kind: .face, modality: .image, vector: faceVec, loc: ...)` per face.
- "Find similar" (right-click `Find Similar` and the search-bar `Search by a file`) gains a
  **face mode**: instead of the whole-image vector, it takes the *faces in the query image*
  and searches only `kind == .face` segments.

This reuses the existing store (segments + vectors + FTS) and query path almost unchanged —
the only genuinely new parts are: (a) the face detector/embedder runtime, (b) a `face`
segment kind, (c) "faces in query image" extraction at search time.

## 5. Storage

- One `face` segment per detected face, carrying a `float[]` vector (128/512 dims).
- `loc` = face index within the image (0, 1, 2, …) so a hit can open to the right photo
  (and eventually draw the face box).
- Face vectors must **never mix** with EmbeddingGemma vectors (different model, dimensions,
  meaning). Two options:
  - separate `vectors` table/column for faces, or
  - a `face`-scoped search that filters `kind = 'face'` and uses a separate in-memory
    matrix exactly like the main one but from the face column.
  The second reuses `Searcher`'s matrix machinery; a separate column is the cleanest.

## 6. Query paths (UX)

1. **Right-click a hit → "Find similar faces"** — extract faces from that file, search the
   face-index, return photos of the same person (or, with a toggle, "look-alikes").
2. **Search-bar file button, face mode** — pick any photo, get "who looks like this".
3. Result rows show the matched photo + a small "matched face" thumbnail when the box is
   known.

## 7. Open design questions (decide before coding)

- **Normalization**: should `face` vectors get their own `Modality.face` scale, or share
  `image`? ArcFace cosine scale differs from EmbeddingGemma's, so a separate modality is
  cleaner.
- **Same-person vs look-alike threshold**: one is a cluster (needs a similarity cutoff +
  dedupe), the other is top-k with no cutoff. Expose both, or just "top-k similar faces"
  and let clusters fall out of it?
- **Privacy**: face vectors are biometric-ish. They stay local (DigUp's whole premise), but
  this is worth calling out in the PR/README, and maybe gating the feature behind a toggle.
- **Cost**: detection+embedding per image is extra CPU/GPU during the first pass. For a
  photo library this can double the image-indexing time. Mitigate with an estimate step
  (setup already shows first-pass time) and a "index faces" toggle.

## 8. Backfilling images that are already indexed

Existing users have `image` segments but no `face` segments. Turning the feature on only
affects *newly indexed* images unless we explicitly backfill, so this is a day-one concern,
not an afterthought.

Three strategies, in increasing subtlety:

### (a) Ride the existing fingerprint/reset path (simplest, most expensive)
DigUp already resets the whole index when anything that changes vectors does (`options.
fingerprint` → `Indexer.checkModel()` → `store.resetAll()`). If enabling faces (and the face
model's version) is folded into `options.fingerprint`, flipping the toggle re-queues
**everything**: image vectors, text, PDF pages, audio — *plus* the new faces. Correct, zero
new backfill machinery, but for a large existing library it re-embeds the entire index just
to add faces. Unacceptable as the *only* path for big libraries.

### (b) Incremental face-only backfill (recommended)
Keep the existing `image` segments untouched and add only the missing `face` segments:

- A stored per-file flag / an "indexed faces to revision N" marker distinguishes
  "face-scanned" from "not yet".
- On first enable, mark every `done` image as "needs faces" and re-queue them for a
  *face-only* pass: detect + embed faces, write `face` segments, leave the `image` segment
  as-is.
- This maps cleanly onto the existing scheduler (it already has a "pending" list and a
  backfill); the new pass is just "pending = images without faces".

This is the middle path: no redundant image re-embedding, reuses the scheduler, bounded by
the photo-subset of the library rather than the whole library.

### (c) Lazy / on-demand
Only face-index a photo the first time a face query touches it (or when it's opened). Lowest
upfront cost, but "find who resembles this actor" is incomplete until the whole photo set is
scanned — hurts the exact 1:N use case the feature is for. Useful as a *fallback* when the
library is huge, not as the default.

### Other correctness notes
- **Videos** store `frame` segments, not `image`. Decide whether frame faces count: a face in
  a video keyframe is rare and noisy, so phase 1 should probably be **stills only**; add
  frame faces later if wanted.
- Whatever the strategy, a **face-model version change** must re-embed faces (fingerprint the
  face model separately from the main embedding fingerprint). The main model and the face
  model are two orthogonal fingerprints that should reset independently.

## 9. Build order (smallest useful first)

1. **Vendor the face runtime + model** (detector + ArcFace/FaceNet ONNX + onnxruntime),
   wire into `Indexer.images`.
2. **`face` segment + storage column**, detection/embedding during indexing, behind a flag.
3. **Backfill** existing images (strategy (b), incremental face-only).
4. **"Find similar faces" query path** (right-click + file button).
5. **Polish**: face-box thumbnail on hits, same-person vs look-alike toggle, estimates,
   privacy toggle.

Step 4 is where the two capabilities both light up, so it's the milestone to aim for.

## 10. Risks / honesty

- New native dependency (onnxruntime + model weights) grows the installer and build matrix
  (Windows Vulkan/CPU + Linux + macOS CI).
- Accuracy is only as good as the bundled model; "looks like actor" is intrinsically
  fuzzy and subjective — set expectations (it ranks *similarity*, not identity ground truth).
- Face vectors are biometric-ish data; even fully local, flag it in the README/PR and gate
  the feature behind a toggle.
