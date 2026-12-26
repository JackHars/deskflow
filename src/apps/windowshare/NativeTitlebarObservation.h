/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "Core.h"
#include <ApplicationServices/ApplicationServices.h>
#include <QString>
#include <functional>
#include <memory>

namespace deskflow::windowshare::native {

// Read-only native eligibility observation for an event-time window ID. The
// caller must obtain that ID from the verified HID/annotation join. This does
// not select a foreground window, claim a native grab, post input or move it.
// Only ordinary AX standard-window titlebars with an exact hit are supported.
class NativeTitlebarObservation final
{
public:
  static std::unique_ptr<NativeTitlebarObservation> begin(
      std::uint32_t window, Point press, QString *diagnostic = nullptr, const std::function<void()> &lookupMetadata = {}
  );
  ~NativeTitlebarObservation();
  NativeTitlebarObservation(const NativeTitlebarObservation &) = delete;
  NativeTitlebarObservation &operator=(const NativeTitlebarObservation &) = delete;
  struct Snapshot
  {
    std::uint32_t window;
    std::int64_t process;
    std::uint64_t processBirth;
    Rect initial, current;
    bool moved;
  };
  // Recheck the retained AX object, native ID, process birth and size. An
  // explicit busy AX response allows one fresh read within this call. Any
  // failed observation permanently retires the object, even if an ID is reused.
  std::optional<Snapshot> read(QString *diagnostic = nullptr);
  bool matchesNativeWindow(AXUIElementRef window) const noexcept;
  // Retain the originally hit AX object, without a second scan of an
  // application's window list. The caller must revalidate with read().
  AXUIElementRef copyRetainedWindow() const noexcept CF_RETURNS_RETAINED;

private:
  NativeTitlebarObservation();
  struct Impl;
  std::unique_ptr<Impl> m_impl;
};
} // namespace deskflow::windowshare::native
