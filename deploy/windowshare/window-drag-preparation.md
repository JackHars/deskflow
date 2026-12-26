<!--
SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
SPDX-License-Identifier: MIT
-->
# Ordinary window dragging

P5's ordinary-titlebar paths are connected in both directions through real-release
drop and ordinary Core cursor transfer. The original native press and its real up
retain their owner throughout. A painted remote preview is an internal part of
that same drag; no separate selection or thumbnail interaction is required.
Attended acceptance remains open. Obtain permission before a human test,
reading background pixels or changing the user’s active input session.

## Split preview on the vertical link

The peers negotiate `window-drag-split-v1` in addition to motion and
native-move observation. The Mac also requires the explicit local opt-in
described in [the user guide](../../docs/seamless-windows.md#continuous-preview-at-the-shared-edge).
A supported top-edge export binds the two configured screen rectangles,
the session and geometry, and the original title-bar grip.

* On upward motion close to the edge, prepare the selected window’s
  ScreenCaptureKit stream. Stage at most one independently decodable
  frame locally. No video leaves the Mac until the original press, native
  window, edge and authenticated session have joined. A fresh Screen
  Recording check can run alongside the live title-bar and display
  reads inside this same preparation. Never reuse its result. Discard
  a late result or a superseded request. Invalidate the
  previous capture generation and request a fresh keyframe on promotion.
  On a cold start, a single image of that same admitted Mac window can
  seed the preview. It cannot replace the live stream at release.
* While capture starts, the Host can report the original title bar
  position to Core using the retained Accessibility window. Keeping
  the local pointer over that title bar avoids pushing it against the
  menu bar while waiting for the viewer. A second, independent check
  must agree with the first. Only an explicit Accessibility busy
  response permits a second read of the same retained window within
  one 150 ms observation. Recheck the process birth, native identifier,
  size, visibility and permission. Discard partial reads and permanently
  retire on a mismatch, timeout or second busy response. Preserve the
  original refusal reason without including a title or input data.
* Build the background patch locally from one or two disjoint crops.
  The lower crop can start on approach, entirely within the current
  window and shadow and the intended patch. Wait for the exact pinned
  frame before filling in the top rows. A different window, position
  or display invalidates the earlier crop. Exclude the source and
  cursor. Exclude the preview’s process when reading the upper rows.
  Without that exclusion, finish both reads before showing the overlay.
  Weak references feed only a passive nonactivating Mac panel.
  Its background has no path into the stream or encoder. A
  separate layer displays the selected window. Tear down both layers
  and balance cursor visibility when the presentation retires.
* On an unobstructed screen with a fixed menu bar up to 64 points
  high, the passive surface may draw over the menu strip. Follow the
  verified grip while macOS clamps the real title bar. On the way
  back project the visible slice using the same inset. Drop and restore
  still require a normal physical work area.
* Peers can separately negotiate `window-drag-surface-v1` to hide
  the compositor’s initial zoom and fade. During an eligible approach,
  send only a connection-scoped `WindowDrag` message containing
  `{"kind":"prepare-surface"}`. The idle Wayland viewer may map a
  transparent 2 × 2 surface with an empty input region. It has no session,
  pixels, input authority or viewport association. Keep at most one for
  650 ms, accept at most one hint every 1.5 seconds, and clear on loss
  of the connection. Only the first split `Opened` can bind a surface.
  Any other open, close, expiration or incompatible geometry falls back
  to regular creation. There is no change to GNOME settings.
* On a verified split open, give the bound window its normal Wayland
  input region **before placement**. If the cursor is already inside,
  waiting until commit can leave Mutter targeting the underlying app
  until the pointer exits the window. Keep the same mapped surface and
  the no-focus flags. Block content input, Mac controls and title-bar
  actions until the host commits. An unbound surface stays transparent.
* After a configured top-edge crossing, run the Mac capture permission
  check alongside the initial native grip inspection. A result belongs
  to one binding and title-bar observation, expires after 120 ms and
  can only be consumed once. The pending early check is discarded on
  return to the event loop. The check itself cannot export a window.
* The GNOME viewer can map transparently before the first video image.
  A registered surface with a Wayland frame callback may start its
  first native placement while decoding. Its compositor callback and
  later Qt paints schedule a single wakeup to re-read the latest surface.
  The callback itself has no authority. A transparent map has paint
  serial zero and cannot acknowledge anything. Verify a new actual image
  paint on the very same surface before arming the drag.
  An empty surface cannot advance the painted frame serial. Shift the
  painted pixels within the compositor’s clamped frame using the latest
  pointer and grip. Keep dimensions in compositor units and convert only
  the visible fraction across displays. Always verify the exact native
  placement and fresh paint before completing the drop. On a diagonal
  drag, a pending sideways placement can still use the previously
  confirmed vertical clamp while the grip stays inside the surface.
  Only the window layer moves sideways on the Mac. The size and
  location of the background image stay fixed. While the placement and
  recovery checks finish, draw the cursor at the release coordinates
  within the client, even during a work-area adjustment. Commit restores
  normal interaction immediately. If the native cursor is still outside,
  keep the stationary indicator until the first pointer event or 50 ms,
  whichever comes first.
* On release, check twice that the exact source remains visible and
  unchanged, once on each side of the journal write. Skip redundant
  unminimize and size writes. If the verified holding display is
  smaller, still resize first. Keep the fresh authority checks around
  each write and the final placement, frame and containment readbacks.
  The last move's post-write check also opens the geometry probe.
  Its final check reads the full window again, including both permissions,
  and delivers that observation directly to the containment test. If
  AX is at the destination while WindowServer lags, a later matching
  WindowServer observation may wake one more probe within the original
  two seconds. Only a new successful probe can finish placement.
* On the return path a passive Mac viewer can show just the portion
  extending past the bottom of Ubuntu before the pointer itself crosses.
  Reuse it only for the same remote press, session, connection, native
  grab, surface and geometry. A short-lived offset lets the last title
  strip follow an already dispatched pointer while Mutter pins the frame.
  The native grab stays alive until release. A cancelled, expired or
  superseded approach cannot take ownership. For up to 1280 × 720
  encoded pixels, both directions use software decoding to avoid opening
  a hardware decoder during the gesture. Larger frames retain the normal
  hardware preference.
* On a matching vertical return, use the existing preview for motion
  while a worker inspects the actual Mac window. A previously observed
  rectangle can guide the pixels only. Before acknowledging, match the
  fresh inspection to this same return and verify the passive surface.
  If the frame changed, require a new paint at the corrected position.
* During acknowledged return motion, move the passive preview directly.
  A bounded worker reads the same native owner, display and permissions
  without blocking AppKit. Ignore superseded replies. On release require
  fresh paint, the current native surface, the same grab and a new source
  inspection. Verify the source app’s exact AX frame and identity after
  moving. Retry a busy AX read once within 300 ms without repeating
  native writes. Mismatches or lost authority prevent transfer.
  WindowServer may still report the old location for a composition cycle.

Private v11 capability `localInputWindowProgressCapability` (64)
requires window dragging (16). Outbound `Progress` uses message 20,
a separate sequence gate and no acknowledgements. For a return, capability
32 is also required. Message 23 is 40 bytes from Core to Host. It carries
the offer, capture epoch, press sequence and routed motion sequence as
four 64-bit integers followed by signed 32-bit x and y. Both directions
are for display only. Neither refreshes a hold, admits input, supplies
a release, changes the pending placement sequence or commits a move.

## Outbound production path

The paired Mac Host with holding enabled prepares its **empty** private
display when the negotiated drag connection and local code admission are
ready. No window is selected or captured by that step. Both helper and Host
must observe the requested layout. On macOS a transitional display can report
the correct size one point above the requested origin for longer than the
whole release budget. Stop and disconnect retire the idle display as well.
The Mac backend compares the physical outputs individually, so adding the
private display alone cannot invalidate an otherwise unchanged edge.

1. The existing sole raw consumer joins the annotated native press to the
   Server's configured boundary. `LocalWindowDragCore` requires live capture,
   the exact press, Core TLS continuity, companion code admission and the
   immutable explicit Core-pin → WindowShare-pin policy.
2. Private protocol **v11** negotiates `localInputWindowDragCapability` (16),
   which requires pointer observation (8). Message **20** is **232 bytes**,
   Core → Host for Begin, Motion, Hold, Cancel, Drop, Finish or Progress. Message **21** is
   **240 bytes**, Host → Core with TopGrip, Ready, Committed, Cancelled or
   Finished and the exact command binding. TopGrip alone uses byte 1 for a
   positive native grip offset from the top of the physical source. It is
   valid only for an outbound top-edge Begin. The remaining six reserved
   bytes are zero. These messages have independent replay state and never
   prepare an input lease or advance original-input delivery counters.
3. Host independently matches the prior joined down, both configured pins and
   its current authenticated WindowShare connection. NativeHost retains the
   exact AX/native window, process birth, ordinary titlebar hit, unchanged
   window extent and physical layout before starting provisional capture.
   A window opened after connection can resolve its exact ScreenCaptureKit
   object without refreshing the user's picker. Stream construction runs on
   the capture queue. The Host continues consuming cancellations and checks
   the live entry, press and native window again before starting the stream.
   During this single-window preview the watchdog still checks source identity,
   geometry, screen layout, permissions and capture. It defers the full scan
   of other windows until the released frame can be committed. At that point
   Host checks the associated surfaces before reserving any source mutation.
4. Bridge requires negotiated `window-drag-preview-v1` and
   `window-drag-motion-v1`. The Viewer paints with provisional no-focus/show
   hints and denies all input before commit. Its grip offset comes from the
   original native titlebar observation. Placement uses the inherited provider
   socket and exact owned Wayland association. An acknowledgement requires
   native placement, an actual later Qt paint and an exact native frame/revision
   recheck. No peer-supplied PID or unrelated window can be addressed.
   The lower edge of Ubuntu can lie in a gap between mixed-scale outputs.
   Choose the nearest available screen rectangle that fits the decorated
   window and constrain the request before asking Mutter to move it.
5. Core arms the original capture adapter's movement-only gate after Ready.
   During startup, Begin and Hold name the same initial position so continued
   movement cannot supersede the first paint. Core retains one latest mapped
   position. At the top edge the native cursor stops advancing vertically.
   Core also retains one vertical position and sequence from the continuing
   original deltas, including events with no legacy translation. It combines
   that height with the mapped horizontal position once, within the capture
   prefix returned at arming. Reversal before paint cancels preparation.
   Only held left-button movement for that exact press is withheld before
   native/legacy dispatch. The preserved raw deltas still reach the sole
   consumer and move the preview. Every original button transition passes.
   The gate has a 350 ms deadman; Core polls every 25 ms and sends Hold at most
   every 100 ms. The absolute drag budget is 30 seconds. Crossing back over the
   entry edge cancels the preview and resumes the original native drag.
   AppKit keeps a dragged title bar below the Mac menu bar. After TopGrip,
   Core moves the cursor from the edge to that exact local grip and keeps
   the vertical coordinate of the native drag there while preview startup
   continues. The original motion is captured first. AppKit still receives
   the drag and Deskflow sees the configured edge. This constraint expires
   after 350 ms without renewal and cannot be revived by a late paint.
   After paint the Host revalidates the live native grip. Buttons are never
   posted or rewritten. The release must still identify the original window.
6. Real up ends motion holding. Core joins that exact raw release to the
   independently annotated window up and Server's Local button dispatch.
   Server retains a bounded release reservation whose producer-sequence fence
   revokes it on any later raw input. No timer or empty queue manufactures a
   release. Drop has an absolute 1,500 ms budget.
7. The remote Viewer finishes and verifies the final native placement/paint.
   NativeHost additionally requires the matching retained real up, HID left-up,
   current exact window/process/layout and unchanged extent. It journals the
   source's latest frame before moving it to the holding display. Failure to
   create the holding display cannot silently leave two active copies.
8. Only after native commit does Core request ordinary Server cursor transfer.
   Server rechecks the producer fence, exact peer/layout, no held inputs and no
   pending dispatch, then performs its normal switch. Finish retires only the
   drag coordinator; the exported window and recovery record remain alive.
   Failed transfer cancels and restores the source.

The post-release native query is not advertised as a fabricated native-grab
completion receipt. This design preserves native button ownership and observes
both the real release and HID-up state; physical behavior still needs H07.
The Viewer commit changes the focus hint on the existing QWindow and mirrors
QWidget's stored flags. Calling QWidget::setWindowFlag here recreates the
Wayland surface and loses the compositor's placement; the actual GNOME
regression explicitly checks that neither identity nor frame changes.

Escape, another press, lost capture/annotation, topology/peer/admission loss,
private-channel loss, stale paint, resize, cancellation and shutdown all retire
the exact attempt. Callbacks are rechecked after reentrancy. Untouched
preparation cancellation does not move or raise the source. Durable recovery
covers attempted native mutations.

### Capture boundary at arming

`armWithPrefix` returns the capture epoch and sequence through which native
movement can already be queued. The producer publishes its sequence before its
suppression decision; the request and that sequence use a shared sequentially
consistent atomic order. Thus an unheld decision made before arming cannot
escape the returned prefix. The producer remains lock-free, with no allocation,
native query, additional consumer or posted input.

The coordinator validates that receipt against the acknowledged preview and
the current owner. Queued raw deltas inside the prefix advance only the preview,
once per original sequence. Mac primary-screen legacy translation samples the
live cursor, marks itself uncertain and may emit zero parts at a clamped edge;
those facts do not invalidate the original raw movement inside this exact prefix.
Wrong stamps, modifiers, other drag buttons or multiple translated parts still
cancel. Later movement must carry actual suppression evidence with zero certain
translation parts. Native motion outside the prefix cancels instead of being
silently ignored. Every real up retains the existing independent release joins.

`drag.motion.arm` records the initial acknowledged sequence, latest forwarded
sequence and returned native prefix, or failed admission. `drag.motion.capture`
records an unexpected native movement beyond that prefix. These are lifecycle
diagnostics, not per-motion logging or a new input-authority mechanism.

For a supervised diagnostic run, set
`DESKFLOW_WINDOWSHARE_DRAG_DIAGNOSTICS=1` before starting Mac Core. This
also forwards Host diagnostics into the private session log. Follow
`drag.display`, `drag.top`, `drag.preview`, `drag.motion.arm`, `drag.release`,
`drag.drop`, `source.commit`, the ordinary Server switch and `source.restore`.
A second routing annotation with a later timestamp cannot create another raw
button. An exact duplicate of a joined event still revokes pointer identity.
Count actual deliveries separately at the receiving application.

## Return production path

The GNOME provider observes the exact owned Viewer's normal native move grab,
with ordered begin/motion/end/cancel metadata and the actual released state.
`WindowDragWatcher` joins this to a committed painted Viewer and sends a strict
`window-drag-move-observation-v1` message through the existing authenticated
session/epoch envelope. Replaced geometry/surface, native denial, missing reply,
retirement, replay and late callbacks cannot revive the retained observation.
This metadata establishes the owned moving window, not the originating physical
device or an original-input delivery permit. The provider and endpoint retain
at most 16 concurrent watches; retiring windows releases capacity. Late events
cannot revive a retired watch, and late successful Watch replies are cleaned up.

1. Host resolves the exported native Mac ID locally, binds the authenticated
   WindowShare pin and assigns a monotonic move offer. Private v10 capability
   `localInputWindowMoveCapability` (32, requiring 16) carries message **22**:
   **112 bytes**, Host → Core, Begin/Motion/End/Cancel plus exact session, epoch,
   geometry, native grab/sequence, source frame and point. It is observation
   metadata with independent replay state; it acquires no input lease.
2. Core joins the native move to its independently retained original left down,
   actual Server dispatch to the exact authenticated Ubuntu recipient, the
   starting native frame, explicit dual-pin policy and a configured edge back
   to the primary computer. It first waits for Session to enqueue that down's
   private metadata. The command's nonzero `returnOffer` binds the direction.
   Remote input is consumed at the HID tap, so the existing bounded pointer
   join may expire without an application annotation and report window=0.
   Return does not invent a Mac window-under-pointer: GNOME supplies the owned
   Viewer identity, Host resolves its Mac source, and Core supplies the press.
3. NativeHost revalidates the retained source identity, process birth, holding
   frame, capture geometry, lifecycle and physical outputs. Bridge paints a
   frameless, non-activating, input-transparent Mac preview using that source's
   current capture. Ready requires a fresh Qt paint and the actual owned Cocoa
   content view's exact visible WindowServer frame. Held raw deltas move this
   preview; normal buttons still go to their original Ubuntu recipient.
4. Drop requires the original Core release and its Server dispatch, the same
   bounded raw-producer fence, and GNOME's matching native End with released
   state. Both release orderings are supported. Missing release, new input,
   native cancellation, lost preview, changed layout/identity or timeout cancels.
5. NativeHost independently requires HID left-up and the exact destination,
   persists the destination in the recovery journal, restores the retained
   source and focuses its application, then retires its capture/remote session.
   An attempted restoration failure retains recovery. Only after this commit
   may Server transfer the cursor back to the Mac with no held inputs. If that
   last transfer fails, the source remains available locally; no second press
   is generated and no failed transfer is reported as successful.

The return preview is an internal visual part of ordinary titlebar dragging.
It requires no source-selection step and cannot emit keyboard or pointer input.
A destroyed QWidget can emit its destruction signal before QPointer clears;
cleanup explicitly retires that pointer before invoking any Viewer methods.

## Automated verification

Build the enabled Mac Core/WindowShare application and the disabled Core.
Relevant test targets are `ServerTests`, `windowshare-drag-coordinator-tests`,
`windowshare-local-input-tests`, `windowshare-window-drag-edge-tests`,
`windowshare-window-drag-motion-gate-tests`, `windowshare-drag-preview-tests`,
`windowshare-drag-watcher-tests`, `windowshare-viewer-tests`,
`windowshare-bridge-tests` and `windowshare-native-tests`.
Viewer/Bridge tests use `QT_QPA_PLATFORM=offscreen`; they post no desktop input.
Use a separately ad-hoc-signed copy when macOS refuses an unsigned executable.

The private-channel coordinator suite exercises separate child processes for
preparation/ownership/lifetime failures plus normal drop, raw-up/Server ordering,
wrong annotated window, wrong route, newer input, native denial, transfer failure
and missing commit. Return cases also cover both native/Core release orderings,
missing native release, native cancellation, original-route mismatch, newer input,
failed final transfer and unannotated remote pointer metadata. Continuous
preparation covers right/top edges, clamped vertical travel, reversal,
mismatched stamps, latest-position coalescing, queued native
motion (including zero-part legacy translation), exact capture prefixes,
interrupted arming, early release and rejection after actual suppression loss.
The motion-gate suite also races the producer and coordinator 2,000 times, with
no sleep statements or native input. Native callbacks in this suite are explicit fixtures;
separate native tests establish their platform behavior.

For native Viewer continuity, build Linux target
`windowshare-gnome-drag-surface-fixture` and run:

```sh
python3 deploy/windowshare/gnome-window-drag-tests.py \
  --fixture /absolute/build/windowshare-gnome-drag-surface-fixture \
  --output /absolute/new-evidence-directory
```

Use only the isolated GNOME 50 container described by
`gnome-provider-container.sh`: private session/system buses, private settings,
headless monitor and software rendering, with no user display or input mounts.
The harness places the production Viewer at an interior position, then at
the bottom edge using its actual Qt decorations and monitor geometry. It
requires a new paint, an unchanged placement revision and the same native
window and surface across commit. Its synthetic EI events remain inside that
owned compositor. Results and exact source/binary hashes are in `TESTING.md`.

For a frameless Mac preview, repeat with `--retina --scale 1`,
`--retina --scale 1.25` and `--retina --scale 1.3333333333333333`, each
with a fresh output directory. A 1120×668 video must keep its 560×334
logical client and have zero top margin. The harness varies Qt UI scaling
on a fixed 1280×720 virtual monitor and compares the requested anchor and
bottom edge to GNOME's measured frame. This checks the coordinate conversion.
It does not change the physical monitor or exercise its real hardware scale.

Repeat at the same scales with `--split` in place of `--retina`. This
starts with the empty surface, binds the synthetic Mac window and parks
the isolated pointer inside the future preview. After commit it grabs
the title bar without leaving that rectangle. The test requires a native
grab, downward movement and a single release on the same window and
Wayland surface. A visible preview alone cannot pass.

With `--ultrawide` in place of `--retina`, a 2517×1048-point Mac source
sends a capped 3840×1598 frame on a private 3440×1440 GNOME monitor. Let
the production Viewer choose the initial preview size, including its 85%
limit. After the drop the harness maximizes that same GNOME window. It
checks the resize request against the native work area at the selected
scale. No Mac resize or physical pointer event occurs in this fixture.

## Remaining acceptance

- [x] Ordinary Ubuntu-to-Mac edge return, source pose/focus and remote retirement code.
- [x] Connected coordinator/Bridge/Server release, failure, timeout and topology regressions.
- [ ] H07 physical Mac → Ubuntu → Mac, canceled drag, output/connection changes,
      delayed first frame and exact original down/up counts.
- [ ] Arbitrary native/browser/Electron application titlebar compatibility.

Follow [h07-edge-drag.md](h07-edge-drag.md) for attended verification.
The automated outbound drops exercised the native hold, preview and release
on the real desktops. Record human input and interactive drag-back separately.
