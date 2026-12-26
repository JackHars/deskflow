/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "WindowDragPreviewController.h"
#include "WindowDragSplit.h"
#include <QCoreApplication>
#include <QElapsedTimer>
#include <QThread>
#include <cstdio>
#include <deque>
#include <memory>
#include <stdexcept>
#include <vector>

using namespace deskflow::windowshare;
namespace {
void check(bool condition, const char *message)
{
  if (!condition)
    throw std::runtime_error(message);
}
bool wait(const std::function<bool()> &done, int budget = 1500)
{
  QElapsedTimer elapsed;
  elapsed.start();
  while (!done() && elapsed.elapsed() < budget) {
    QCoreApplication::processEvents(QEventLoop::AllEvents, 5);
    QThread::msleep(1);
  }
  return done();
}
struct Fixture
{
  WindowDragPreviewController::Paint paint{QStringLiteral("org.deskflow.window.") + QString(64, 'a'),
                                           4,
                                           1,
                                           8,
                                           {640, 480},
                                           {650, 510},
                                           {{-800, 0, 1600, 900}}};
  bool visible = true, repaints = true, defer = false, wrongFrame = false, transparent = false;
  QRect frame;
  std::uint32_t revision = 0;
  std::deque<std::function<void()>> pending;
  std::vector<GnomeWindowDragAction> operations;
  std::vector<WindowDragPreviewReply> replies;
  std::vector<WindowDragPreviewCommand> visiblePositions;
  std::unique_ptr<WindowDragPreviewController> controller;
  Fixture()
  {
    controller = std::make_unique<WindowDragPreviewController>(WindowDragPreviewController::Providers{
        [this]() -> std::optional<WindowDragPreviewController::Paint> {
          return visible ? std::optional(paint) : std::nullopt;
        },
        [this] {
          if (repaints)
            ++paint.serial;
        },
        [this](GnomeWindowDragRequest request, auto complete) {
          operations.push_back(request.action);
          if (request.action == GnomeWindowDragAction::Cancel)
            return true;
          auto operation = [this, request, complete] {
            if (request.action == GnomeWindowDragAction::Place) {
              frame = QRect(request.x, request.y, 650, 510);
              ++revision;
            }
            auto actual = frame;
            if (wrongFrame && request.action != GnomeWindowDragAction::Place)
              actual.translate(1, 0);
            complete(
                GnomeWindowDragReply{
                    request, true, actual, request.action == GnomeWindowDragAction::Finish ? 0 : revision
                }
            );
          };
          if (defer)
            pending.push_back(std::move(operation));
          else
            operation();
          return true;
        },
        [this](const auto &reply) { replies.push_back(reply); },
        [this](const auto &command, const auto &) { visiblePositions.push_back(command); },
        {},
        [this]() -> std::optional<WindowDragPreviewController::Paint> {
          if (!transparent)
            return {};
          auto mapped = paint;
          mapped.serial = 0;
          return mapped;
        }
    });
  }
  WindowDragPreviewCommand command(std::uint64_t sequence = 10) const
  {
    return {WindowDragPreviewCommand::Kind::Move, 7, sequence, 4, 220, 75, .5, .025};
  }
  void complete()
  {
    check(!pending.empty(), "Missing native fixture operation");
    const auto operation = std::move(pending.front());
    pending.pop_front();
    operation();
  }
};
void transparentPlacement()
{
  Fixture wake;
  wake.visible = wake.repaints = false;
  check(wake.controller->receive(wake.command()), "Unmapped preview was refused");
  wake.controller->frameAvailable();
  check(wake.operations.empty(), "A wakeup fabricated a mapped surface");
  wake.transparent = true;
  wake.controller->frameAvailable();
  check(
      wake.operations.size() == 1 && wake.operations.front() == GnomeWindowDragAction::Place && wake.replies.empty(),
      "A map did not immediately start a passive placement"
  );
  wake.visible = true;
  wake.controller->frameAvailable();
  wake.controller->frameAvailable();
  check(wake.replies.empty(), "Repeated notifications replaced a distinct post-placement paint");
  ++wake.paint.serial;
  wake.controller->frameAvailable();
  check(
      wake.replies.size() == 1 && wake.replies.front().ok && wake.operations.size() == 2,
      "A verified fresh paint waited for the polling timer"
  );
  wake.controller->stop();
  const auto count = wake.operations.size();
  wake.controller->frameAvailable();
  check(wake.operations.size() == count, "An obsolete notification restarted a stopped preview");
  Fixture fixture;
  fixture.visible = fixture.repaints = false;
  fixture.transparent = true;
  const auto move = fixture.command();
  check(
      fixture.controller->receive(move) && fixture.operations.size() == 1 &&
          fixture.operations.front() == GnomeWindowDragAction::Place && fixture.visiblePositions.size() == 1,
      "A mapped transparent surface could not start placement"
  );
  auto premature = [&] { return !fixture.replies.empty() || fixture.operations.size() != 1; };
  check(!wait(premature, 32), "Transparent surface gained a paint or verification");
  fixture.visible = true;
  check(!wait(premature, 32), "First image alone replaced a fresh post-placement paint");
  ++fixture.paint.serial;
  check(
      wait([&] { return fixture.replies.size() == 1; }) && fixture.replies.back().ok &&
          fixture.replies.back().paint == fixture.paint.serial &&
          fixture.operations.back() == GnomeWindowDragAction::Verify,
      "Mapped preview did not verify the fresh decoded frame"
  );

  Fixture changed;
  changed.visible = false;
  changed.transparent = true;
  check(changed.controller->receive(move), "Transparent fixture was refused");
  ++changed.paint.surface;
  changed.visible = true;
  check(
      wait([&] { return !changed.replies.empty(); }) && !changed.replies.front().ok &&
          changed.operations.back() == GnomeWindowDragAction::Cancel,
      "A replacement surface inherited transparent placement"
  );

  Fixture cancelled;
  cancelled.visible = false;
  cancelled.transparent = cancelled.defer = true;
  check(cancelled.controller->receive(move), "Deferred transparent fixture was refused");
  cancelled.controller->stop();
  cancelled.complete();
  check(
      cancelled.replies.empty() && cancelled.visiblePositions.empty(),
      "A retired transparent placement handled a stale callback"
  );
}
void placementAndDrop()
{
  Fixture fixture;
  auto move = fixture.command();
  check(fixture.controller->receive(move), "Exact first placement refused");
  check(fixture.replies.empty(), "Native position alone acknowledged a preview before paint");
  check(
      wait([&] { return fixture.replies.size() == 1; }) && fixture.replies.back().ok &&
          fixture.replies.back().paint == 2 && fixture.replies.back().frame == QRect(-100, 63, 650, 510),
      "Fresh painted position was not verified"
  );
  auto hold = move;
  hold.kind = WindowDragPreviewCommand::Kind::Hold;
  check(
      fixture.controller->receive(hold) && fixture.operations.back() == GnomeWindowDragAction::Hold,
      "Explicit stationary heartbeat did not verify native placement"
  );
  auto drop = move;
  drop.kind = WindowDragPreviewCommand::Kind::Drop;
  check(
      fixture.controller->receive(drop) && wait([&] { return fixture.replies.size() == 2; }), "Exact drop not completed"
  );
  const auto &reply = fixture.replies.back();
  check(
      reply.command == drop && reply.ok && reply.placement == 1 && reply.paint == 2,
      "Drop lost its current native placement and fresh paint"
  );
  const auto encoded = windowDragPreviewJson(reply);
  check(parseWindowDragPreviewReply(encoded).command == drop, "Network reply binding did not roundtrip");
}
void splitAcrossEdge()
{
  const QRect client(2777, 1426, 560, 334), ubuntu(0, 0, 4500, 1760), mac(0, 0, 1440, 900);
  for (int top : {0, -900, 720}) {
    for (int y = top; y < top + 120; ++y) {
      const auto projected = WindowDragSplit::fromTop(y, top, 334, 11. / 334);
      check(
          projected.origin >= top && projected.offset <= 0 && projected.offset > -1 &&
              projected.origin + qRound(projected.offset * 334) + 11 == y,
          "The returning title bar slipped away from its held pointer at the menu strip"
      );
    }
  }
  check(
      !WindowDragSplit::fromTop(1, 0, 0, .5).offset && !WindowDragSplit::fromTop(1, 0, 334, NAN).offset &&
          !WindowDragSplit::fromTop(-1, 0, 334, .5).offset,
      "Invalid projection exposed a passive window strip"
  );
  const QRect area(-1230, -869, 596, 358);
  for (int shift = -1; shift < area.height(); ++shift) {
    auto current = area.translated(0, shift);
    auto tail = WindowDragSplit::coveredTail(area, current);
    if (shift <= 0 || shift > area.height() / 2) {
      check(tail.isEmpty(), "An absent or insufficient overlap produced a local read");
      continue;
    }
    const auto head = QRect(area.topLeft(), QSize(area.width(), shift));
    check(
        current.contains(tail) && area.contains(head) && !head.intersects(tail) && head.united(tail) == area &&
            head.height() + tail.height() == area.height(),
        "Local background escaped the live window, overlapped, or left a gap"
    );
    check(
        WindowDragSplit::coveredTail(area, current.translated(1, 0)).isEmpty(),
        "A horizontally displaced window supplied background for the old position"
    );
  }
  const QRect clamped(-80, 20, 200, 100);
  check(
      WindowDragSplit::dropGrip(clamped, {20, 59}) == QPointF(.5, .39) &&
          WindowDragSplit::dropGrip(clamped, clamped.bottomRight()) == QPointF(.995, .99) &&
          !WindowDragSplit::dropGrip(clamped, {120, 59}) && !WindowDragSplit::dropGrip(clamped, {-81, 21}) &&
          !WindowDragSplit::dropGrip({}, {}),
      "Release cursor jumped to the title bar or escaped the verified client"
  );
  const QPointF grip(.5, 11. / client.height());
  for (int y = 1759; y >= 1400; --y) {
    auto placed = client;
    placed.moveTop(std::min(client.top(), y - 11));
    const auto shift = WindowDragSplit::below(placed, grip, {3057, y});
    check(shift && *shift >= 0 && *shift < 1, "Pointer escaped the placed window");
    const auto physical = client.translated(0, y - 11 - client.top());
    check(qRound(*shift * client.height()) + placed.top() + 11 == y, "Grip detached at bottom boundary");
    check(*shift == WindowDragSplit::overflow(physical, ubuntu), "Slices failed to cover exactly one window");
  }
  const auto pinned = client.translated(0, 258);
  const auto base = WindowDragSplit::overflow(pinned, ubuntu);
  for (int y = pinned.top() + 11; y <= ubuntu.bottom(); ++y) {
    const auto extra = WindowDragSplit::returnOffset(pinned, ubuntu, grip, {3057, y});
    check(
        qRound((base + extra) * pinned.height()) == y - 11 - client.top(),
        "Clipped title lost the routed pointer at the GNOME work area limit"
    );
  }
  check(
      !WindowDragSplit::returnOffset(pinned, ubuntu, grip, {3057, 1760}) &&
          !WindowDragSplit::returnOffset(pinned, ubuntu, grip, {3057, 1650}) &&
          !WindowDragSplit::returnOffset(pinned, ubuntu, grip, {200, 1750}) &&
          !WindowDragSplit::returnOffset(client, ubuntu, grip, {3057, 1759}),
      "An unpinned frame or unrelated pointer moved the strip"
  );
  check(
      !WindowDragSplit::below(client, grip, {3057, 2050}) && !WindowDragSplit::below(client, grip, {2600, 1759}) &&
          !WindowDragSplit::below(client, {0, NAN}, {3057, 1759}),
      "Invalid split geometry was accepted"
  );
  check(
      WindowDragSplit::lateral(3057, 3113, 560) == .1 && WindowDragSplit::lateral(0, -56, 560) == -.1 &&
          !WindowDragSplit::lateral(1, 5, 0) && WindowDragSplit::lateral(INT32_MIN, INT32_MAX, 560) == 1,
      "Lateral motion lost the original grip or exceeded the window width"
  );
  check(
      WindowDragSplit::across(3057, ubuntu, mac) == 978 && WindowDragSplit::across(4499, ubuntu, mac) == 1439 &&
          !WindowDragSplit::across(4500, ubuntu, mac) &&
          WindowDragSplit::across(-700, {-1400, -900, 1400, 900}, {-1024, 0, 1024, 768}) == -512,
      "Mixed-scale or negative desktop projection lost the grip"
  );
  check(
      WindowDragSplit::smallVideo(560, 334) && WindowDragSplit::smallVideo(1280, 720) &&
          !WindowDragSplit::smallVideo(1920, 1080) && !WindowDragSplit::smallVideo(0, 340) &&
          !WindowDragSplit::smallVideo(INT32_MAX, INT32_MAX),
      "Interactive decoding lost its encoded pixel bound"
  );
  const auto close = WindowDragSplit::advance(0., .10, 1. / 60);
  check(
      close > .025 && close < .035 && WindowDragSplit::advance(0., 1., 1.) <= .0751 &&
          WindowDragSplit::advance(0., .90, 1. / 60) > close && WindowDragSplit::advance(.5, 0., -.1) == .5,
      "Short catch-up jumped at maximum speed or a stalled clock advanced too far"
  );
  double current = 1.;
  for (int i = 0; i < 24; ++i) {
    const auto next = WindowDragSplit::advance(current, 0, 1. / 60);
    check(next <= current && current - next < .08, "Coalesced movement jumped or overshot");
    current = next;
  }
  check(
      !current && WindowDragSplit::advance(current, .01, 1. / 60) == .01,
      "Small movement was delayed behind previous deltas"
  );
}
void bottomEdge()
{
  Fixture fixture;
  auto &paint = fixture.paint;
  paint.client = {560, 334};
  paint.outer = {582, 394};
  paint.workAreas = {{0, 0, 1920, 1080}, {1920, 712, 2517, 1048}};
  auto move = fixture.command();
  move.x = 2250;
  move.y = 1759;
  check(paint.origin(move) == QPoint(1970, 1366), "Bottom edge failed to fit the decorated preview");
  move.x = 100;
  check(paint.origin(move) == QPoint(0, 686), "An output gap was treated as usable desktop");
  move.x = 4440;
  move.y = 680;
  check(paint.origin(move) == QPoint(3855, 712), "Reserved edges were not excluded");
  move.x = 2250;
  move.y = 1759;
  check(
      fixture.controller->receive(move) && wait([&] { return !fixture.replies.empty(); }) &&
          fixture.replies.back().ok && fixture.replies.back().frame.topLeft() == QPoint(1970, 1366) &&
          fixture.replies.back().command == move,
      "Exact placement did not retain the original pointer binding"
  );
  paint.workAreas.clear();
  check(!paint.origin(move), "Missing desktop produced a placement");
  paint.workAreas = {{-1280, -720, 1280, 720}};
  check(paint.origin(move) == QPoint(-582, -394), "Negative work area lost its origin");
  paint.outer = {1500, 750};
  check(!paint.origin(move), "Oversized window was placed outside the output");
}
void coalescedMovement()
{
  Fixture fixture;
  fixture.defer = true;
  auto first = fixture.command(), last = fixture.command(11);
  last.x += 25;
  check(fixture.controller->receive(first) && fixture.controller->receive(last), "Bounded motion coalescing failed");
  auto drop = last;
  drop.kind = WindowDragPreviewCommand::Kind::Drop;
  check(fixture.controller->receive(drop), "Release during outstanding paint was rejected");
  fixture.complete(); // First native placement.
  check(wait([&] { return !fixture.pending.empty(); }), "First paint was not rechecked");
  fixture.complete(); // First placement verified, but not final drop.
  check(
      fixture.replies.size() == 1 && fixture.replies[0].command.sequence == first.sequence,
      "Older coalesced movement was mistaken for final drop"
  );
  check(wait([&] { return !fixture.pending.empty(); }), "Final native placement was not requested");
  fixture.complete();
  check(wait([&] { return !fixture.pending.empty(); }), "Final paint was not verified");
  fixture.complete();
  check(wait([&] { return !fixture.pending.empty(); }), "Drop did not verify exact final native frame");
  fixture.complete();
  check(
      fixture.replies.size() == 3 && fixture.replies.back().ok && fixture.replies.back().command == drop &&
          fixture.replies.back().placement == 2,
      "Drop did not retain the final coalesced placement"
  );
}
void passiveProgress()
{
  Fixture fixture;
  fixture.defer = true;
  auto first = fixture.command();
  first.y = 899;
  auto &controller = *fixture.controller;
  check(!controller.progress(7, 4, 11, 10) && controller.receive(first), "Unbound preview progress");
  check(
      !controller.progress(8, 4, 11, 10) && !controller.progress(7, 5, 11, 10) && !controller.progress(7, 4, 10, 10) &&
          !controller.progress(7, 4, 11, 0),
      "Presentation accepted an invalid binding or offset"
  );
  check(
      controller.progress(7, 4, 11, 24) && controller.progress(7, 4, 12, 60) && !controller.progress(7, 4, 12, 90) &&
          !controller.progress(7, 4, 13, 12) && fixture.visiblePositions.empty() && fixture.operations.size() == 1,
      "Unplaced progress moved a native surface or replayed"
  );
  fixture.complete();
  check(
      fixture.visiblePositions.back().y == first.y - 60 && fixture.replies.empty(),
      "Initial placement did not present the latest passive slice"
  );
  check(wait([&] { return !fixture.pending.empty(); }), "No verification of first placement");
  fixture.complete();
  check(
      fixture.replies.size() == 1 && fixture.replies.front().command == first,
      "Progress changed the actual paint acknowledgement"
  );
  auto authorized = first;
  authorized.sequence = 12;
  authorized.y -= 60;
  check(controller.receive(authorized) && !controller.progress(7, 4, 13, 90), "Late progress superseded armed motion");
  auto diagonal = authorized;
  ++diagonal.sequence;
  diagonal.x += 11;
  diagonal.y -= 8;
  check(
      controller.receive(diagonal) && fixture.visiblePositions.back() == diagonal && fixture.replies.size() == 1,
      "A pending horizontal placement blocked vertical movement or confirmed an unverified frame"
  );
  auto outside = diagonal;
  ++outside.sequence;
  outside.x = 795;
  check(
      controller.receive(outside) && fixture.visiblePositions.back() == diagonal && fixture.replies.size() == 1,
      "A disjoint pointer changed the currently placed slice"
  );
}
void replaceObsoleteMotion()
{
  Fixture fixture;
  check(
      fixture.controller->receive(fixture.command()) && wait([&] { return fixture.replies.size() == 1; }),
      "Initial position was not confirmed"
  );
  fixture.repaints = false;
  auto old = fixture.command(11), latest = fixture.command(12);
  old.y += 20;
  latest.y += 40;
  check(
      fixture.controller->receive(old) && fixture.controller->receive(latest) && fixture.revision == 3,
      "Stale position blocked newer native motion"
  );
  latest.kind = WindowDragPreviewCommand::Kind::Drop;
  check(fixture.controller->receive(latest) && fixture.replies.size() == 1, "An obsolete paint acknowledged a drop");
  ++fixture.paint.serial;
  check(
      wait([&] { return fixture.replies.size() == 3; }) && fixture.replies[1].command.sequence == 12 &&
          fixture.replies[2].ok && fixture.replies[2].command == latest && fixture.replies[2].placement == 3,
      "Final position was not painted and verified after coalescing"
  );
}
void faults()
{
  for (unsigned fault = 0; fault < 5; ++fault) {
    Fixture fixture;
    if (fault == 0)
      fixture.repaints = false;
    if (fault == 1)
      fixture.wrongFrame = true;
    if (fault == 2)
      fixture.visible = false;
    auto command = fixture.command();
    fixture.controller->receive(command);
    if (fault == 3)
      ++fixture.paint.surface;
    if (fault == 4) {
      ++command.x;
      command.kind = WindowDragPreviewCommand::Kind::Hold;
      fixture.controller->receive(command);
    }
    check(
        wait([&] { return !fixture.replies.empty(); }) && !fixture.replies.back().ok,
        "Missing/stale paint, changed native placement/identity or substituted heartbeat was accepted"
    );
    check(!fixture.controller->receive(fixture.command(12)), "Retired drag was revived");
  }
  Fixture canceled;
  canceled.defer = true;
  canceled.controller->receive(canceled.command());
  canceled.controller->stop();
  canceled.complete();
  check(canceled.replies.empty(), "Canceled late native placement acknowledged a preview");
  Fixture destroyed;
  destroyed.defer = true;
  destroyed.controller->receive(destroyed.command());
  destroyed.controller.reset();
  destroyed.complete();
  check(destroyed.replies.empty(), "Destroyed preview handled a late placement");
}
} // namespace
int main(int argc, char **argv)
{
  QCoreApplication application(argc, argv);
  try {
    check(
        !peerSupportsDragSurface({{"capabilities", windowDragSplitCapabilities({}, false, true)}}) &&
            !peerSupportsDragSurface({{"capabilities", windowDragSplitCapabilities({}, true)}}) &&
            !peerSupportsDragSurface({{"capabilities", QJsonArray{"window-drag-surface-v1"}}}) &&
            peerSupportsDragSurface({{"capabilities", windowDragSplitCapabilities({}, true, true)}}),
        "Only split-capable peers can explicitly negotiate preparing an empty surface"
    );
    splitAcrossEdge();
    transparentPlacement();
    placementAndDrop();
    bottomEdge();
    coalescedMovement();
    passiveProgress();
    replaceObsoleteMotion();
    faults();
    std::puts(
        "PASS: exact native placement, fresh paint and recheck; coalesced final drop; timeout, identity, cancellation "
        "and late callbacks"
    );
    return 0;
  } catch (const std::exception &error) {
    std::fprintf(stderr, "FAIL: %s\n", error.what());
    return 1;
  }
}
