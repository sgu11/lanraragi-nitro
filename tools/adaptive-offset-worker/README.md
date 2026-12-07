# Internal adaptive offset worker

The user selected one internal worker for LANraragi and Suwayomi after the
K-lrr candidate passed 29/38 pilot and 15/15 extension pair constraints. JVM
preprocessing changed UNKNOWN into wrong automatic decisions despite equal
pair totals. This worker retains the original LRR/libvips preprocessing.

`PageSideDetector` contains the extracted pixel kernel. It loads neither app
configuration nor Redis. `AdaptiveOffsetVote` implements the preregistered
logical-slot vote: valid side, strength >= .25, at least two observations,
relative vote gap >= .25. Scores are not calibrated probabilities. The old
`PageSide` runtime remains in place until final adoption gates pass.

Protocol version 1 uses algorithm `lrr-vips320-v1-vote1` with the reviewed
portrait-prefix policy `lrr-vips320-v1-vote1-margin1`:

- `GET /health`: source revision, algorithm and native libvips version.
- `POST /v1/pages`: clients send `application/vnd.adaptive-offset.pages-v1`.
  Body: ASCII `AOW1`, a 4-byte unsigned big-endian metadata length, UTF-8 JSON
  `{schema_version,content_revision,pages:[{index,sha256,bytes_count}]}`, then the
  exact image bytes concatenated in metadata order. Metadata is at most 64 KiB.
  Lengths, trailing data, per-image SHA256 and indices are checked. The reply's
  `request_sha256` hashes the exact metadata bytes, binding all image identities,
  lengths and the content revision without hashing a second base64 copy.
  Returns page index/hash, side, confidence, reason and original dimensions.
  The initial JSON transport with `{index,sha256,content}` base64 entries remains
  accepted for compatibility; its request digest covers the entire JSON body.
- `POST /v1/vote`: `{schema_version,content_revision,groups:[{id,observations}]}`,
  each observation `{index,slot,side,strength,sha256}`. Returns groups with side,
  score/gap and evidence indices. The worker receives explicit logical slots;
  it neither acquires pages nor decides chapter/archive relationships.
- `POST /v1/pages-margin`: opt-in page evidence with the identical framing and
  bounds as `/v1/pages`, plus response `blank_margin_version: 1` and each page's
  `blank_margin: {left,right}`. Fractions measure contiguous white columns from
  each image edge on the same decoded 320px raster: vertical 10–90%, step
  `max(1,int(height/128))`, luminance below .90 counts as ink, and a blank column
  has ink fraction below .015. Native side/confidence/reason remain identical.
  This endpoint does not turn margins into votes or infer chapter phase.
  LANraragi requests `/v1/pages-margin` for every prefix and votes a companion
  `margin` group alongside the native `global` group in one worker vote request.
  A decided margin vote takes precedence; otherwise the native vote is retained.
  Any wide page in the acquired prefix keeps the native policy without a margin
  ballot, and missing/unusable margins never become a silent UNKNOWN.
- `POST /v1/pages-layout`: the same page and white-margin evidence plus
  `layout_version: 1`. Each page returns optional measured light-gray margin
  widths (`neutral_margin`), left and right 3 × 192 edge samples, and two
  28 × 10 header patches. The profiles are base64-encoded unsigned bytes
  ordered outside-in by column and top-to-bottom by row. Header patches are
  row-major from the outer edge inward. These are bounded features from the
  same decoded raster. The caller decides adjacency and confidence.
- `POST /v1/pages-folios`: the same image envelope and `folio_version: 1`.
  Returns only page index/hash and up to eight recognized numeric candidates
  with normalized center/height. Tesseract runs in-process in the bounded
  request child on the two bottom corner crops. The caller requests this route
  only after finding conflicting layout evidence and repeated header marks.
  The worker has no policy for reading direction, number families, or layout
  changes. Current LANraragi callers continue to use the earlier routes.

Binary framing avoids measured base64/JSON validation and duplicate bulk digest
costs. Both clients use it directly; they do not retry with another transport.
The request schema and pixel/vote algorithm remain unchanged. Vote request
digests cover their exact small JSON body. JSON uses the installed Mojo native
backend rather than pure Perl serialization.

Clients validate algorithm, request/revision/image identities and completeness.
Error, timeout, invalid output and cancellation never become cached UNKNOWN or
a silent legacy fallback. Manual corrections and stale-result rejection remain
in the apps. The Perl transport is `AdaptiveOffsetClient`; the Kotlin transport
lives in the Server repository. Neither changes the reader by being installed.

Bounds: 12 pages, 8 MiB per image, 48 MiB request, 100 million source pixels,
32 vote groups of at most 12 observations, 64 KiB vote request, 1 MiB client
response. Larger batches must be split by acquisition callers. Only raster
magic is accepted; no paths, URLs, PDF, SVG, app DB or human eval labels.
Each image batch runs in a killable child with a 15s deadline; two prefork
workers bound concurrency. Failed image batches return 422, native process
failure 503, deadline 504. Responses use no-store. Submitted bytes and native
decoder diagnostics are not logged or persisted.

The source build reuses the exact verified LRR runtime image solely for its
native/Perl dependencies. The Dockerfile copies only the pure modules and worker
launcher, overrides the original entrypoint, and runs UID/GID 10001. The base
image must be audited for host-owned files before reuse. Source SHA, base image
ID, built image ID and native version belong in the release receipt.
The build adds Alpine's Tesseract runtime and English model. Runtime OCR uses
neither remote services nor model downloads. Track the selected APK packages
and exact image ID in the release receipt.

The owning Compose/runbook is under Suwayomi-LocalDev
`services/adaptive-offset-worker/`. It publishes no host port, mounts no app
data, uses a dedicated internal Docker network, and masks inherited image
volumes with empty tmpfs mounts. Do not start the LRR launcher or Valkey in this
service. Watchtower is disabled. Removing the new service is its initial
rollback; existing app artifacts and human judgments are separate.

Tests: `prove -l tests/LANraragi/Utils/AdaptiveOffsetWorker.t`. To compare the
extracted core with independently captured original traces, pass the Server's
`adaptive-offset-lrr-core-v1/inputs.json` to `conformance.pl` and compare its
output with that fixture's `expected.json` using trace-diff. Do not regenerate
gold from this extracted implementation. Owner-local real-image HTTP evaluation
must additionally match all 622 frozen original-page observations.

Production adoption still requires the app adapters, sealed human evaluation,
reader transition traces and cost gates. Do not configure a reader to use the
candidate merely because the worker health check passes.
