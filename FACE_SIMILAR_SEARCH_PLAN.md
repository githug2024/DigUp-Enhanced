# Face Similar Search — Technical Plan

> Status: proposal, partly started (see Progress below). Written 2026-12-10.
> Model decision done (2026-12-10): InsightFace `buffalo_l`, user-fetched (see §3.2).
>
> Goal: a **full people feature** for DigUp, in the shape of QNAP QuMagie / Synology Photos /
> Apple & Google Photos "People" — automatic face clustering into people, a people browser
> (cover wall), naming / merging / splitting, a per-person timeline, and "find same / find
> similar people" from any photo. This is the clearest gap next to dedicated album apps, which
> pair a face-recognition model (ArcFace/InsightFace) with CLIP-style object search that
> DigUp's general-purpose multimodal embedding can't match for faces.

---

## Progress (resume here)

✅ **Done (2026-12-10):**
- **Task 0.1 — onnxruntime integration verified.** Added `Sources/COrt` (systemLibrary),
  wired `Vendor/onnxruntime` into `Package.swift`, `swift build` links it, and a probe loads
  `onnxruntime.dll` 1.32.0 and calls `OrtGetApiBase()`. Gotcha found: the DLL must sit **in the
  helper dir beside `digup.exe`** (not just on PATH) — otherwise Windows loads some other
  app's older onnxruntime (saw Edge/Quark's 1.17.1).
- **Models pinned.** `det_10g.onnx` + `w600k_r50.onnx` extracted from the verified
  `buffalo_l.zip`, sha256s recorded in §3.1. `Vendor/onnxruntime` (dll/lib/headers) is in place
  locally (gitignored; add its download to `fetch-vendor.sh` as llama/pdfium do — TODO).

⬜ **Next (Task 0.2 code + 0.3):**
1. Define `FaceModels` in Swift — the two `File` entries (name + bytes + sha256), reusing
   `ModelFiles`'s download/verify path; models live under `Models/face/`.
2. Wrap onnxruntime C API in a small Swift `OrtSession` helper (load model → run).
3. SCRFD preprocess (resize/normalize) + read det output (boxes + 5 landmarks), filter by
   confidence.
4. ArcFace alignment (affine from 5 landmarks → 112×112 crop) + embed to a `face` vector.
5. Hook into `Indexer.images` → `SegmentKind.face` + a separate face vector column (§4/§5).

⬜ **Then (per §9):** backfill (§8b) → find same/similar query path → people page (clustering
→ cover wall → naming → timeline) → merge/split, %, profile filtering, estimates, privacy.

---

## 1. Why the current embedding isn't enough for faces

DigUp's "Find Similar / Search by a file" uses **EmbeddingGemma 2**'s multimodal vector. It
relates **content by meaning and scene** — two beach photos, two clauses about a lease —
because the vector is dominated by the *whole* image: layout, colors, objects, background.

A face is usually a small part of the frame. Two photos of the same person, one in a kitchen
and one at the beach, can land far apart in that space because the background change
outweighs the similar face. So:

- **Same person, cross-scene** → general embedding underperforms a dedicated face model.
- **"Looks like actor X"** → needs face *identity* similarity (is this face close to that
  poster's face), which is exactly what a face-embedding model measures and a general
  multimodal vector does not.

Conclusion: this needs a **dedicated face model**, not a cleverer use of EmbeddingGemma 2.

## 2. What "people" actually is — the full surface, not just search

The feature is **not** "a search mode". It's five layers, of which "find similar" is only one:

| Layer | What it does | Depends on |
|---|---|---|
| **1. Face detection & embedding** | per image, every face → a box + landmarks + a vector | the face model (§3) |
| **2. Clustering into people** | group face vectors into "this is the same person" clusters | 1 + a clustering pass |
| **3. People browser** | a cover wall; each person = cover + name ("Who is this?" if unnamed) + photo count | 2 |
| **4. Person timeline** | click a person → all their photos, chronologically | 2 + existing mtime sort |
| **5. Find same / similar people** | from any face, "same person" (recall) or "looks like" (cross-identity similarity %, e.g. "which actor") | 1, on top of the cluster |

"Same person" (layer 4/5-recall) and "looks like" (layer 5-similar) are **two distinct
algorithms**, not one:

- **Same person** = intra-cluster recall — "this face is in cluster X, show cluster X". It
  needs the cluster (layer 2), not a similarity ranking.
- **Looks like** = cross-cluster nearest-neighbour over face vectors, scored and ranked, with
  no identity assumption.

Both share one model (§3) and one storage shape (§5), but they must not be conflated in UX.

## 3. Model choice

### Detection (find faces in an image)
- **RetinaFace** / **MTCNN** / **SCRFD** — output face boxes + five landmarks (eyes, nose,
  mouth corners). Needed for two reasons: (a) **alignment** (rotate/scale/crop to a canonical
  pose) makes embedding robust across angles; (b) **multi-face selection** — a group photo has
  N faces, and "find similar" must know *which* face the user means (§6).

### Embedding (face → vector)
- **ArcFace** (insightface `w600k`-family MobileFaceNet / IR-SE50) or **FaceNet** — maps an
  aligned face to a 128–512-d vector where cosine distance ≈ "same person". This is the
  recognition layer behind QNAP/Google/Apple. **License caveat:** the widely-used InsightFace
  `buffalo_l` weights (`w600k_r50.onnx` + `det_10g.onnx`) are **non-commercial research only**
  (WebFace600K / MS1M training data too) — see §3.2. *Code* is MIT, *weights* are not.
- Vector dim is all the index stores verbatim (see §5): typical 128 or 512 floats.

### Why not YOLO
YOLO is a general object detector, not a face *recognizer*. It can find "a face" but produces
no identity/similarity vector. It could serve the *detection* step, but the embedding step
needs ArcFace/FaceNet/InsightFace, not YOLO.

### Runtime
These run as ONNX. DigUp already ships an inference layer (llama.cpp for EmbeddingGemma), but
llama.cpp doesn't host these CNN face models, so we vendor a small ONNX runtime (e.g.
`onnxruntime`). This is the main *new* native dependency.

### 3.1 Model download source — VERIFIED (2026-12-10)

Both binaries ship as **official GitHub release assets** — more reliable than huggingface in
the target region, and reachable now (verified via the GitHub API):

- **onnxruntime v1.32.0, Windows x64 (CPU)** — `onnxruntime-win-x64-1.32.0.zip` (96.9 MB,
  contains `onnxruntime.dll` + headers + `onnxruntime.lib`).
  URL: `https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-win-x64-1.32.0.zip`
  sha256: `aaa1d04fcf86bd31e84b90bc0cbde80e632bd0720dcc5d8ba05c4fe45c09d127`
- **InsightFace buffalo_l** — `buffalo_l.zip` (288.6 MB) from `deepinsight/insightface`'s
  `model-zoo` release. We extract just two files; the two individual `.onnx` sha256s are now
  pinned (computed from the verified zip):
  - `det_10g.onnx` (detector, 16.14 MB) — `5838f7fe053675b1c7a08b633df49e7af5495cee0493c7dcf6697200b85b5b91`
  - `w600k_r50.onnx` (ArcFace recognizer, 166.31 MB) — `4c06341c33c2ca1f86781dab0e829f88ad5b64be9fba56e56bc9ebdefc619e43`
  (The other three files in the zip — `genderage.onnx`, `2d106det.onnx`, `1k3d68.onnx` — are
  unused and not fetched.)
  URL: `https://github.com/deepinsight/insightface/releases/download/model-zoo/buffalo_l.zip`
  sha256 (zip): `80ffe37d8a5940d59a7384c201a2a38d4741f2f3c51eef46ebb28218a7b0ca2f`

Decision: **download from these GitHub release URLs** (a new `FaceModels` set with its own
pinned URLs + sha256), rather than forcing the face models through the huggingface/hf-mirror
`ModelFiles` path. Both are still **user-fetched on first use**, never bundled (§3.2). The
onnxruntime native lib is a *build/runtime* dependency vendored into the repo, not a
user-downloaded model.

Notes:
- onnxruntime release notes say it will switch to Swift Package Manager in a future release;
  until then the C API + the MSVC `.lib`/`.dll` from the zip is the integration path.
- Reuse the existing **verification** step: SHA-256 pinned, never fetched blind.

### 3.2 License / redistribution — DECIDED: user-fetched buffalo_l

InsightFace `buffalo_l` weights are **non-commercial research only** (code is MIT, weights
are not), so we do **not** bundle them. Decision:

- **Recognizer + detector = InsightFace `buffalo_l`**: `w600k_r50.onnx` (ArcFace, recognizer)
  + `det_10g.onnx` (SCRFD, detector + 5 landmarks). It is the community-standard, most
  accurate, best-documented choice; the other InsightFace packs (`buffalo_s`/`_m`) and
  FaceNet offer no meaningful license or accuracy advantage here.
- **Downloaded by the user, on first use** — exactly like the main 865 MB EmbeddingGemma
  model: when face-indexing is first enabled, DigUp downloads the two ONNX files into the
  model folder from the chosen source, SHA-256-pinned, and never ships them in the installer.
  This keeps the repo/installer MIT-clean and matches the existing `ModelFiles` /
  `ModelDownload` machinery (a new `FaceModels` set riding the same `huggingface` /
  `hf-mirror` source switch and verification path).

No "permissively-licensed recognizer" search is needed unless we later want to *bundle* the
weights for out-of-the-box use — revisit then.

## 4. Where it hooks into DigUp

Face indexing is a **new segment kind** alongside `image`:

- `SegmentKind` gains `case face` (and likely a new `Modality.face` for independent
  z-normalization — see §7).
- In `Indexer.images(...)`, after the existing `addSegment(.image, ...)`, we additionally:
  1. detect faces (boxes + landmarks),
  2. align + crop each face,
  3. embed each face to a `face` vector,
  4. `addSegment(file:, kind: .face, modality: .face, vector: faceVec, loc: ...)` per face,
     storing the box so a hit can point at (and later draw) the exact face.

A **person** (cluster) is *not* a segment — it's a new entity layered on top (see §5.2).

## 5. Storage

### 5.1 Face segments
- One `face` segment per detected face: a `float[]` vector (128/512 dims) + the face box.
- Face vectors must **never mix** with EmbeddingGemma vectors (different model, dims, meaning).
  Reuse `Searcher`'s matrix machinery but from a separate face column/table; a separate column
  is the cleanest.

### 5.2 Person entities (new, separate from the index)
Clustering produces **people**, which are their own data, not index segments:

- `person`: id, name (nullable — the user-assigned label), representative/cover face, photo
  count, timestamps.
- `person_member`: (person id ↔ face segment id) — which faces belong to which person.
- This is a new table (or a side store) beside `index.sqlite`; it is **not** baked into the
  segment/vector schema, so a re-cluster or a rename never touches the vectors.

This separation is what makes naming/merging/splitting cheap and model-agnostic.

## 6. UX — the full interaction model

### 6.1 Product principle: the name is user-assigned, never machine-known
The system can cluster "these faces are the same person", but it **cannot** know the name.
Searching text "张三" must therefore only work **after the user has named a cluster 张三**.
Unnamed clusters show **"Who is this?"** and are still fully usable via find-by-face — just
not via text-name search.

This resolves the trap of "type 张三 into the box and expect results": names are a
user-granted label on top of the face cluster, not a recognition output.

### 6.2 Two entry surfaces

- **Primary — a standalone "People" page** (方案 2), like Apple Photos' People album: the
  cover wall, naming, merging, timeline. `Search bar → a "People"/"人物" jump button` (方案 1)
  opens it — the normal search box is **not** reused for name search.
- **Secondary — right-click on any result** (the existing "Find Similar" context gains a
  people branch).

### 6.3 Right-click → "Find people" (one merged entry, three actions)

Right-click a photo → **Find people** → (if the photo has multiple faces, first pick which
face — see §6.4) → one of:

1. **Find same person** — recall: open that person's timeline (the cluster containing this
   face).
2. **Find similar people** — cross-identity look-alike ranking, sorted by similarity with a
   **percent** shown (e.g. "which actor from my posters").
3. **Name / tag this person…** — optional; only needed to make text-name search work. Naming
   is a convenience for the few people the user cares about, **not** a prerequisite for
   finding (most people will never be named).

### 6.4 Multi-face photos
A group photo has several faces; "find" only makes sense per-face. So before the
same/similar/name choice, show a **face picker**: the original image with each detected face
boxed, clickable (and/or a row of face-crop thumbnails). No new model — it reuses the boxes
already stored per image.

### 6.5 Face boxes in the preview pane
When a photo result is selected, the right-hand preview already shows the image (an `img` in
a `frame`, with an existing `marks`/`place on-image` overlay). Face detection should draw
**boxes around each detected face** on that overlay:

- The engine stores each face's box (relative coordinates) in its `face` segment, and the
  search `hitFields` carries those boxes back (plus the face index `loc`) so the front-end can
  draw them without a second query.
- Boxes are hover-highlighted; clicking a box jumps to "find same / find similar people" for
  that face — which makes §6.3's face picker and this preview overlay the *same* data, two
  views: a labelled overlay when browsing, the clickable picker when acting.

This is the feature's main **visibility** moment — the user immediately sees "the system
found these people" — so it is worth doing alongside the first end-to-end face path, not as a
later polish step.

### 6.6 Similarity percent
"Similarity %" is a **mapped** number, not raw cosine×100: cosine 0.3 ≈ "not alike" and 0.75+
≈ "same person", non-linearly, and it differs per model. Map cosine to an empirical
human-friendly scale, and suppress below a "clearly not alike" floor. Calibrate during
implementation.

### 6.7 Profile interaction
People must respect the active profile, the same way search does (this fork's core mechanism):

- **Clustering is global and runs once** over all indexed faces — "who is the same person" is
  a property of the whole library, not of a profile. Re-clustering per profile switch would be
  expensive and split one person across profiles.
- **The people page and name search filter by the active profile's folder set** — i.e. a
  profile shows only the people who appear in its folders, and "same person / similar people"
  from a face scopes results to the active profile's folders (same `FolderSelection` filter the
  search path already applies).

This is the "global cluster, profile-filtered view" choice: correctness of identity is global;
what you *see and search* follows the profile.

## 7. Open design questions remaining

- **Normalization** — `Modality.face` (own z-scale) vs reuse `image`. ArcFace cosine scale
  differs from EmbeddingGemma's; a separate modality is cleaner.
- **Clustering algorithm** — threshold-graph connected components vs DBSCAN vs hierarchical.
  This is the main *new* algorithmic work; start with a threshold-graph (simple, predictable,
  matches "merge/split" edits well) and tune the threshold with real photos.
- **Merge/split UX** — drag one person onto another; "remove this face from this person".
  Model as edits to `person_member`, never to vectors.
- **Privacy** — face vectors are biometric-ish. Fully local (DigUp's premise), but flag in
  README/PR and gate behind a toggle.
- **Cost** — detection+embedding per image is extra work in the first pass; can double image
  indexing time. Mitigate with a "index faces" toggle and an estimate in setup.

## 8. Backfilling images that are already indexed

Existing users have `image` segments but no `face` segments. A day-one concern.

- **(a) fingerprint/reset** — fold face-enable + face-model version into `options.fingerprint`
  → `resetAll()` re-queues everything. Correct but re-embeds the *whole* library just for
  faces. Too heavy as the only path.
- **(b) incremental face-only backfill (recommended)** — a per-file "faces done" marker;
  on first enable, re-queue every `done` image for a *face-only* pass (detect + embed faces,
  write `face` segments, leave `image` segments untouched). Reuses the existing
  pending/backfill scheduler; bounded by the photo subset.
- **(c) lazy** — face-index on first face query. Incomplete until fully scanned; fallback only.

Notes:
- **Videos** store `frame` segments, not `image`; phase 1 = stills only, frames later.
- **Face-model version** must fingerprint *separately* from the main model (two orthogonal
  fingerprints, independent resets).

## 9. Build order (smallest useful first)

1. **Vendor the face runtime + model** (detector + recognizer ONNX + onnxruntime), wire into
   `Indexer.images`. This also settles the §3.2 license question — the first real gate.
2. **`face` segment + storage column**, detect/embed during indexing, behind a flag.
3. **Backfill** existing images (strategy (b)).
4. **Find same person / find similar people** query path (right-click, with the face picker).
5. **People page**: clustering → cover wall → naming → timeline (the layer-2/3/4 surface).
6. **Polish**: merge/split, similarity %, face-box thumbnails, profile filtering, estimates,
   privacy toggle.

Step 4 lets the two find-capabilities light up; step 5 delivers the full "People" album. The
milestone to aim for end-to-end is **5**.

## 10. Risks / honesty

- New native dependency (onnxruntime + model weights) grows installer and build matrix.
- "Looks like actor X" is intrinsically fuzzy/subjective — it ranks *similarity*, not identity
  ground truth; set expectations.
- Clustering quality is the make-or-break for the People page: too loose merges strangers, too
  tight fragments one person. Needs real-photo tuning, and merge/split as the safety valve.
- Face vectors are biometric-ish data: local-only, README/PR disclosure, toggle-gated.
