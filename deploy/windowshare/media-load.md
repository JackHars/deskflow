<!--
SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
SPDX-License-Identifier: MIT
-->
# Reproducible media load (P7)

`windowshare-media-load` exercises production `Channel`, FFmpeg decoder and
`Viewer` objects with disposable pinned TLS identities on loopback. It forces
Qt offscreen before constructing QApplication and does not pass platform
arguments to Qt. It creates no NativeHost, source capture, input tap or input
permit. Automatic Viewer focus requests receive explicit denial.

The default source is one generated 64×48 independent H.264 image, repeated
at the chosen rate. This is synthetic workload evidence, not actual Mac capture,
WAN/LAN throughput, display presentation or H11 acceptance. The fixture commits
its own Viewers after their painted Ready; it does not run the Bridge or native
source scheduler. CPU/RSS measured for this process includes its loopback sender,
all decoder threads and Qt; it cannot be split into production host/viewer costs.

## Run

With the existing application dependencies:

```sh
cmake -S src/apps/windowshare -B build/media-load -DWINDOWSHARE_APP=ON
cmake --build build/media-load --target windowshare-media-load windowshare-viewer-tests --parallel 3
ctest --test-dir build/media-load --output-on-failure -R '^windowshare-(media-load-.*|viewer)$'
build/media-load/windowshare-media-load --duration 30 --streams 4 --fps 30 --scenario steady
build/media-load/windowshare-media-load --duration 30 --streams 4 --fps 30 --scenario mixed
```

Use separately signed copies on a Mac requiring ad-hoc code signing; keep the
copy next to the built binary so its dependency paths remain valid. CTest alone
does not sign binaries. The normal root build places executables in `bin/`.

To use a larger generated source, predeclare the dimensions and retain this
command with the resulting frame and report:

```sh
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=1 \
  -frames:v 1 -c:v libx264 -preset ultrafast -tune zerolatency \
  -pix_fmt yuv420p -f h264 /absolute/private/new-frame.h264
build/media-load/windowshare-media-load --frame /absolute/private/new-frame.h264 \
  --duration 30 --streams 2 --fps 60 --scenario steady
```

The tool validates an independent SPS/PPS/IDR and decodes its actual dimensions;
it never labels the small default image 1080p. Limits are 1–16 streams for
steady load, 2–16 for mixed, 1–60 fps, 2–3660 seconds, one bounded access
unit and at most 3840×2160 decoded pixels (2160×3840 in portrait).
The source frame SHA-256, dimensions and requested workload appear in the report.
Record the tested executable's SHA-256 separately. Retain failed reports too.

For an hour of steady resource sampling, run `--duration 3630 --progress`.
The optional JSON `workload-started` line on stderr is emitted only after all
streams have painted their warm-up frame. Observe that line, wait ten seconds,
then start the existing resource sampler for 3600 seconds against this exact
process. The workload must remain alive throughout collection and then finish
with its own complete report. This leaves a startup margin and a drain tail;
do not silently shorten sampling if either fails. The extra 60-second maximum
permits this collection envelope without turning startup growth into a claimed
steady-state memory leak. Raw RSS and the fixed resource limits are unchanged.
The combined fixture still cannot be interpreted as separate host/viewer costs.
Keep local builds, other test suites, debuggers and memory-inspection probes
outside the declared steady collection. Retain any interference in the run
record; do not discard a resulting failure or attribute it to a probe without
evidence. Passive resource sampling remains part of the declared workload.

## Wired video checks without a cable

On a Mac, build `windowshare-encoder-tests` with the application tests.
The default test sends generated moving bars through the production
VideoToolbox settings, H.264 Annex B conversion and FFmpeg decoder. It
checks output dimensions, two reference patches and forced recovery frames.
Neither this test nor the optional commands below capture desktop pixels.

```sh
# Mac, using an integrated build
build/integrated/bin/windowshare-encoder-tests --measure
build/integrated/bin/windowshare-encoder-tests --samples /absolute/private/new-directory

# Ubuntu, using the generated sample and the standalone media tool
QT_SCALE_FACTOR=1.33333333333333 build/media-load/windowshare-media-load \
  --duration 30 --streams 1 --fps 60 --scenario steady --retina \
  --frame /absolute/private/new-directory/3840x2160.h264
```

`--measure` offers five seconds of precomputed synthetic frames at each
target rate with the host's limit of three in flight. Compare completed
frames with the total slots offered. Median and p95 times run from
submission through conversion of the compressed output to Annex B. They
exclude source capture, the network, decoding and presentation.

`--samples` saves one independent keyframe per size for the viewer
workload. Copy only the generated sample files to the receiver. The
viewer repeats a selected keyframe over local TLS. This does not measure
the throughput of a real cable or the cost of a live interframe stream.

`--retina` adds synthetic Mac controls, rounded corners and a full-size
client with two video pixels per logical source point. Its default fixture
is 800×600 pixels. For other inputs use even dimensions of at least
640×360. Verify the reported `viewer` dimensions and device pixel ratio.
A UHD source becomes a 1920×1080-point window. At scale 4/3 the offscreen
paint surface is 2560×1440. Repeat with `QT_SCALE_FACTOR=1` for 100%.

For a source that hits the capture limit, supply the original size with
`--source-size`. The harness checks the decoded dimensions against the
Mac capture preset. For example, the Mac encoder's `3840x1598.h264` sample
represents a 2517×1048-point client on a fractional-scale ultrawide.

```sh
QT_SCALE_FACTOR=1.33333333333333 build/media-load/windowshare-media-load \
  --duration 35 --streams 1 --fps 60 --scenario steady --retina \
  --source-size 2517x1048 --frame /absolute/private/new-directory/3840x1598.h264
```

To stress the receiver with more detail at about 64 Mbit/s, use the
following independent test frame on the 32-thread Ubuntu fixture.
The size varies with the x264 build and thread count. Multiply the
reported `frameBytes` by 8 and the actual transmitted frame rate to
calculate H.264 payload bits per second before TLS overhead.

```sh
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi \
  -i testsrc2=size=3840x2160:rate=1 -frames:v 1 -c:v libx264 -preset veryfast \
  -tune zerolatency -crf 30 -pix_fmt yuv420p -f h264 /absolute/private/detail.h264
QT_SCALE_FACTOR=1.33333333333333 build/media-load/windowshare-media-load \
  --duration 35 --streams 1 --fps 60 --scenario steady --retina \
  --frame /absolute/private/detail.h264
```

For measurements on the actual connection see
[checking live video quality](seamless-profile.md#checking-live-video-quality).

## Workload and result contract

* `steady`: regularly offer one IDR per stream, rotating the first stream.
  The production channel permits one frame until its TLS output drains. The
  fixture retains at most one pending IDR per stream, explicitly counting
  replacements when the source outruns that gate. It never queues an unbounded
  backlog or bypasses transport admission. These are fixture scheduling rules,
  not a measurement of the native capture scheduler.
* `mixed`: at one-quarter duration, inject 64 calls to the actual decoder
  admission entry point for the first Viewer in one event-loop turn. This
  intentional fault bypasses transport only and is separately counted as
  `injectedDecoderBurstFrames`; it is not described as network receipt. The
  production decoder bound must hold, drain, request one fresh IDR and recover.
  At half duration hide the last Viewer, then show it at three-quarter duration.
  Hidden frame admission/paint must stop and a new recovery frame must paint
  after showing. The other streams continue receiving load throughout.

An exit code of zero / `status:PASS` means these **functional workload
invariants** held: every accepted TLS frame reached the intended Viewer,
receive/admit/ignore counts reconcile, admitted work retired, actual queue
peaks stayed within the production capacities, queues drained, no decode error
or unexpected return occurred, and every stream made paint progress. Steady
load requires no overflow/recovery; mixed load must actually exercise overflow
and hidden/resumed recovery. It does not mean a performance target passed.

Reports always retain `h11_complete:false` and, on a successful workload,
`performanceAcceptance:NOT_RUN`. Missed offer slots and source-IDR replacements
are reported, not renumbered away. The workload duration and drain tail are
separate. `workloadQtPaintRateHz` counts distinct images actually painted in the
workload interval; warm-up and drain counters remain in the totals. A positive
rate alone is not a fairness or sustained-fps acceptance test. Failure reports
preserve available partial stream counters.

## Production measurement hook

`Viewer::enableMediaMetrics()` explicitly enables GUI-thread, fixed-storage
counters before the first decoded frame. It cannot reset a running collection.
The ordinary app leaves it disabled. The counter hooks follow actual decoder
queue admission/completion, generation invalidation, recovery requests and Qt
painting; no send, focus or input authority is added.
Retired work is classified as an adopted image (`decoded`), a decode error,
an empty decoder result or a discarded completion after generation/lifetime
invalidation; those four counts must reconcile with the retired total.

Each admitted image carries its local receive time into the existing worker
completion. A paint records it once, after QPainter finishes; unrelated widget
repaints do not manufacture frames. Replaced unpainted images are counted.
Percentiles use nearest rank over fixed upper-bound buckets of 1, 2, 4, …,
65536 ms. `null` means no samples or an unbounded overflow bucket, not zero.
The maximum is measured directly. These values measure **local receiveFrame
entry to completed Qt paint**; they exclude transport before admission,
ScreenCaptureKit and physical/compositor display completion. They do not meet
H11's separate capture-to-visible latency boundary.

Fixed-storage maxima also split the receive-to-completion path into decoder
queue wait, decoder-worker handler time, and completion wait for the GUI.
These are elapsed wall times, including OS descheduling and native calls;
they do not attribute CPU time or prove a GPU cause. Every retired completion
has a checked monotonic timing tuple; a regressed tuple invalidates the check.

Reports retain up to 64 timestamped recovery-counter transitions, including
stream identity and the phase maxima observed so far. Additional transitions
are counted as omitted. `--progress` also writes those bounded records to stderr.
The full per-stream counters, elapsed workload and missed offer slots are
preserved if a final workload invariant fails. `steady` still rejects any
overflow or recovery request; diagnostics do not change admission limits,
recovery deadlines or the workload verdict.

Hardware decoding also retains one private CPU transfer buffer for the same
hardware frames context and display dimensions. Its retained context reference
prevents address reuse from matching a different context. Reset and context or
dimension changes discard it. `hardwareDecoded` and `reusedHardwareTransfers`
count successfully decoded results in the explicitly enabled diagnostics;
software fallback is not counted as hardware. Decoded H.264 images are opaque,
so FFmpeg's native-endian RGB32 maps directly to Qt's RGB32 paint format, avoiding
the extra RGBA conversion observed in the Mac profile. See the
[Qt image-format contract](https://doc.qt.io/qt-6/qimage.html#Format-enum).

The production decoder recycles conversion storage only after the last
reference to a returned image is released. The idle pool retains at most
three images and 32 MiB per decoder. It fits two 2560×1600 buffers or one
UHD buffer. Larger formats bypass the pool. In-flight and displayed frames
remain owned by their consumers. Reset and dimension changes retire the
old pool without invalidating those images. `reusedConversions` counts
decoded results that reused idle storage. The pending-frame allowance is
unchanged.

Use [resource-soak.md](resource-soak.md) for passive per-process samples and
the fixed resource budget report. Use [h11-evidence.md](h11-evidence.md) for the
actual physical input/latency procedure. GPU use, bandwidth, native multi-stream
fairness, full platform/kernel queue coverage and physical H10/H11 remain
separate open checks. Core's configured EventQueue and native-batch processing
limits are documented in [input-queue-budget.md](input-queue-budget.md).
