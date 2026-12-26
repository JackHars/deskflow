/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "WindowDragTransaction.h"
#include <future>
#include <utility>

namespace deskflow::windowshare::native {
// One permission read for an exact authenticated edge. Its worker only
// receives a promise. A second request cannot use even a successful result.
class NativeDragPreflight
{
public:
  using Clock = WindowDragTransaction::Clock;
  NativeDragPreflight(
      WindowDragBinding binding, std::uint64_t revision, std::future<bool> result,
      Clock::time_point started = Clock::now()
  )
      : m_binding(binding),
        m_revision(revision),
        m_result(std::move(result)),
        m_due(started + std::chrono::milliseconds(120))
  {
  }
  bool consume(const WindowDragBinding &binding, std::uint64_t revision)
  {
    auto result = std::move(m_result);
    if (!result.valid() || !validWindowDragBinding(binding) || binding.direction != WindowDragDirection::Export ||
        binding != m_binding || revision != m_revision || Clock::now() >= m_due)
      return false;
    try {
      return result.wait_until(m_due) == std::future_status::ready && result.get() && Clock::now() < m_due;
    } catch (...) {
      return false;
    }
  }

private:
  WindowDragBinding m_binding;
  std::uint64_t m_revision;
  std::future<bool> m_result;
  Clock::time_point m_due;
};
} // namespace deskflow::windowshare::native
