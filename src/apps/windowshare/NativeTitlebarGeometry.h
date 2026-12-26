/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "Core.h"
#include <cmath>

namespace deskflow::windowshare::native {

// Call only after rechecking the retained AX object, CG window ID and process
// birth. AX and WindowServer positions are sampled independently during native
// movement, so equality of their origins is not an identity check. Both sizes
// must still match each other and the original titlebar press. This predicate
// alone cannot select or authenticate a window.
inline bool sameNativeTitlebarExtent(Rect initial, Rect accessibility, Rect windowServer)
{
  const auto same = [](Rect a, Rect b) {
    return std::abs(a.width - b.width) <= 1 && std::abs(a.height - b.height) <= 1;
  };
  return initial.valid() && accessibility.valid() && windowServer.valid() && same(initial, accessibility) &&
         same(initial, windowServer) && same(accessibility, windowServer);
}

// Immediately after mouse-up WindowServer may still report the previous
// origin. This permits another observation only. The caller must still
// verify the exact released drag, native owner, matching frames and deadline.
inline constexpr unsigned maxTitlebarPositionRetries = 6;
inline bool retryTitlebarPosition(Rect source, Rect accessibility, Rect windowServer, unsigned retries)
{
  return retries < maxTitlebarPositionRetries && sameNativeTitlebarExtent(source, accessibility, windowServer) &&
         std::abs(accessibility.width - source.width) < 0.25 && std::abs(accessibility.height - source.height) < 0.25 &&
         (std::abs(accessibility.x - windowServer.x) >= 3 || std::abs(accessibility.y - windowServer.y) >= 3);
}

// A busy application may temporarily fail to answer Accessibility during
// a native drag or after a move. Only that explicit error permits one fresh
// read of the same object. Never retry a mutation or an actual mismatch.
// Check the caller's deadline and authority on both sides of every read.
enum class NativeReadback
{
  Match,
  Busy,
  Rejected
};
template <class Current, class Read> bool verifyNativeReadback(Current current, Read read)
{
  if (!current())
    return false;
  for (unsigned attempt = 0; attempt < 2; ++attempt) {
    const auto result = read();
    if (!current())
      return false;
    if (result != NativeReadback::Busy)
      return result == NativeReadback::Match;
  }
  return false;
}

// The menu bar can be under a pointer at the top edge while AppKit clamps
// the title bar below it. Use only the retained press offset and the current
// frame on this same physical display. Never chase a window to another output.
inline std::optional<Point> topTitlebarGrip(Rect initial, Rect current, Point press, Point cursor, Rect output)
{
  const Point grip{current.x + (press.x - initial.x), current.y + (press.y - initial.y)};
  if (!sameNativeTitlebarExtent(initial, current, current) || !initial.contains(press) || !output.contains(cursor) ||
      (cursor.y >= output.y + 2 && std::abs(cursor.y - grip.y) > 1) || cursor.x < current.x ||
      cursor.x >= current.x + current.width)
    return {};
  return current.contains(grip) && output.contains(grip) ? std::optional(grip) : std::nullopt;
}

} // namespace deskflow::windowshare::native
