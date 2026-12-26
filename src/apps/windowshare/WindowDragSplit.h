/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include <QPointF>
#include <QRect>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>

namespace deskflow::windowshare {

// Native placement stays inside a compositor's work area. Slide the painted
// content inside that surface so the title bar follows the actual grip.
// Heights are compositor units, independent of backing scale. Only the
// fraction crosses between a native frame and a Qt client.
struct WindowDragSplit
{
  // Start with the part of a pinned background that is already covered
  // by the actual rising window. Never request a future location. The
  // remaining top rows can be read only after the native window arrives.
  static QRect coveredTail(QRect pinned, QRect current)
  {
    if (!pinned.isValid() || !current.isValid())
      return {};
    const auto area = pinned.intersected(current);
    if (area.width() != pinned.width() || area.bottom() != pinned.bottom() ||
        area.height() < (pinned.height() + 1) / 2 || area.height() >= pinned.height())
      return {};
    return area;
  }

  // The interactive path is sensitive to cold GPU context creation. Use
  // actual encoded pixels (including the backing scale), never UI points.
  static bool smallVideo(int width, int height)
  {
    return width > 0 && height > 0 && std::int64_t(width) * height <= 1280 * 720;
  }

  static std::optional<double> below(const QRect &placed, QPointF grip, QPoint pointer)
  {
    if (!placed.isValid() || !(grip.x() >= 0 && grip.x() <= 1 && grip.y() >= 0 && grip.y() <= 1))
      return {};
    const auto top = std::int64_t(pointer.y()) - std::llround(grip.y() * placed.height());
    const auto clipped = top - placed.y();
    if (clipped >= placed.height() || pointer.x() < placed.left() || pointer.x() > placed.right())
      return {}; // Disjoint outputs or a pointer in an unmapped desktop gap.
    return std::max(0., double(clipped) / placed.height());
  }

  // The compositor can clamp the frame when a window is released
  // partway across. Keep the visible pointer at its actual position
  // inside that frame, independently of the moving title bar.
  static std::optional<QPointF> dropGrip(const QRect &placed, QPoint pointer)
  {
    if (!placed.isValid() || !placed.contains(pointer))
      return {};
    const auto local = pointer - placed.topLeft();
    return QPointF(double(local.x()) / placed.width(), double(local.y()) / placed.height());
  }

  // The passive return surface stays on the display. Until the grip
  // clears the physical edge, slide only the part above it out of view.
  // On release always ask the system for a normal work-area frame.
  struct TopProjection
  {
    int origin;
    double offset;
  };
  static TopProjection fromTop(int pointer, int top, int height, double anchor)
  {
    if (height <= 0 || !(anchor >= 0 && anchor <= 1) || pointer < top)
      return {top, 0};
    const auto y = std::int64_t(pointer) - qRound(anchor * height);
    return {int(std::max(std::int64_t(top), y)), std::min(0., double(y - top) / height)};
  }

  // When moving back from Ubuntu, the bottom of the window can cross
  // hundreds of points before the pointer does. Show only that bottom part.
  static double overflow(const QRect &window, const QRect &screen)
  {
    if (!window.isValid() || !screen.isValid() || window.left() > screen.right() || window.right() < screen.left())
      return 0;
    return std::clamp(double(std::int64_t(window.bottom()) - screen.bottom()) / window.height(), 0., 1.);
  }

  // During the final part of a native return, Mutter keeps a strip of
  // title bar on screen. Translate only that strip, never an entire
  // unmapped surface or a pointer on another output.
  static double returnOffset(const QRect &placed, const QRect &screen, QPointF grip, QPoint pointer)
  {
    const auto visible = overflow(placed, screen);
    if (visible <= 0 || visible >= 1 || !screen.contains(pointer))
      return 0;
    const auto remaining = std::int64_t(screen.bottom()) + 1 - placed.top();
    if (remaining > std::min(128, placed.height() / 2))
      return 0;
    const auto delta = below(placed, grip, pointer);
    return delta ? std::min(*delta, 1. - visible) : 0.;
  }

  // Lateral movement is relative to the crossing point, in fractions
  // of the placed window. Screen widths and pixel scales may differ.
  static double lateral(int entryX, int pointerX, int placedWidth)
  {
    return placedWidth > 0 ? std::clamp((double(pointerX) - entryX) / placedWidth, -1., 1.) : 0.;
  }
  static std::optional<int> across(int x, const QRect &from, const QRect &to)
  {
    if (!from.isValid() || !to.isValid() || x < from.left() || x > from.right())
      return {};
    const auto delta = std::int64_t(x) - from.left();
    return int(std::min(std::int64_t(to.right()), to.left() + (delta * to.width() + from.width() / 2) / from.width()));
  }

  // Never queue pointer samples. Small motions appear immediately, while
  // the retained distance from a cold start is consumed over a few refreshes.
  static double advance(double current, double target, double seconds)
  {
    // A nearly caught-up edge should not fly through a short remaining
    // distance at full speed. Keep enough headroom for a fast pull and
    // bound even a stalled compositor to a single short step.
    const auto rate = std::clamp(1.5 + 4 * std::abs(target - current), 1.8, 3.);
    const auto step = std::clamp(seconds, 0., .025) * rate;
    return std::clamp(target, current - step, current + step);
  }
};
} // namespace deskflow::windowshare
