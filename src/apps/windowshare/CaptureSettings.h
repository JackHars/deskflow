/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "CaptureRate.h"
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace deskflow::windowshare {
inline constexpr std::int64_t convertedImageBudget = 32 * 1024 * 1024;

struct HoldingDisplayMode
{
  unsigned width = 1920, height = 1080; // Logical points used by AX and the restore journal.
  unsigned scale = 1;
  constexpr bool operator==(const HoldingDisplayMode &) const = default;
  constexpr bool valid() const
  {
    return (scale == 1 || scale == 2) && width >= 640 && height >= 480 && width <= 8192 / scale &&
           height <= 8192 / scale && width % 2 == 0 && height % 2 == 0;
  }
};

struct CaptureSize
{
  int width, height;
  constexpr bool operator==(const CaptureSize &) const = default;
};

struct CaptureSettings
{
  unsigned frameRate = defaultCaptureRate;
  bool retina = false;
  static constexpr int maxDimension = 4096;
  static constexpr int retinaLongEdge = 3840, retinaShortEdge = 2160;
  static_assert(std::int64_t(retinaLongEdge) * retinaShortEdge * 4 <= convertedImageBudget);
  constexpr bool operator==(const CaptureSettings &) const = default;

  constexpr HoldingDisplayMode holdingMode() const
  {
    // Do not quadruple the memory of the entire 4096-square desktop.
    // 2880 points accommodates a fractional-scale ultrawide monitor.
    return retina ? HoldingDisplayMode{2880, 1800, 2} : HoldingDisplayMode{4096, 4096, 1};
  }

  CaptureSize holdingResize(int width, int height) const
  {
    // At 100% a maximized ultrawide can request more logical points than
    // our HiDPI display has. Fit the app proportionally before the normal
    // journaled resize. The viewer still gets the actual AX size and can
    // fill the monitor from its higher-resolution video.
    if (!retina || width < 64 || height < 64 || width > 8192 || height > 8192)
      return {width, height};
    const auto mode = holdingMode();
    const auto fit = std::min({1., double(mode.width) / width, double(mode.height) / height});
    return {int(std::lround(width * fit)), int(std::lround(height * fit))};
  }

  CaptureSize pixels(double width, double height, double sourceScale, bool held) const
  {
    // The SCWindow snapshot may predate the move. Once placement on the
    // independently verified HiDPI display commits, use its backing scale.
    const double scale =
        retina && held ? holdingMode().scale : (std::isfinite(sourceScale) ? std::clamp(sourceScale, 1.0, 2.0) : 1.0);
    // Keep a full UHD RGB32 frame within the decoder's reusable image budget.
    const auto longest = retina ? retinaLongEdge : maxDimension;
    double reduction = std::min(1.0, longest / (std::max(width, height) * scale));
    if (retina)
      reduction = std::min(reduction, retinaShortEdge / (std::min(width, height) * scale));
    const auto even = [scale, reduction](double points) {
      return std::max(2, int(std::ceil(points * scale * reduction)) & ~1);
    };
    return {even(width), even(height)};
  }

  constexpr int averageBitRate(int width, int height) const
  {
    const std::int64_t area = std::int64_t(width) * height;
    return retina ? int(std::clamp<std::int64_t>(area * 8, 4'000'000, 64'000'000))
                  : int(std::clamp<std::int64_t>(area * 3, 1'000'000, 16'000'000));
  }
};
} // namespace deskflow::windowshare
