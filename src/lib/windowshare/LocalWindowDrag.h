/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "WindowDragEdge.h"
#include <algorithm>
#include <array>

namespace deskflow::windowshare {
// Private Core -> Host drag coordination. No command transfers a held press or
// posts input. Drop names the real release joined by the sole Core consumer;
// preview readiness alone never grants source mutation. Core TLS counters are scoped
// by the authenticated private process incarnation, never by a screen name.
struct LocalWindowDrag
{
  enum class Kind : std::uint8_t
  {
    Begin = 1,
    Motion,
    Hold,
    Cancel,
    Drop,
    Finish,
    // Passive vertical progress only. This is never a command the Host
    // may acknowledge, a heartbeat or a candidate for release.
    Progress
  };
  Kind kind = Kind::Begin;
  WindowDragEdgeSide side = WindowDragEdgeSide::Left;
  std::uint64_t drag = 0, server = 0, recipient = 0, boundary = 0, captureEpoch = 0;
  std::uint64_t pressSequence = 0, pressTime = 0, sequence = 0, coreConnection = 0;
  std::uint32_t window = 0;
  std::int64_t eventNumber = 0;
  std::array<std::uint8_t, 32> corePin{}, windowSharePin{};
  WindowDragScreen source, destination;
  std::int32_t sourceX = 0, sourceY = 0, destinationX = 0, destinationY = 0;
  std::uint64_t releaseSequence = 0, releaseTime = 0;
  // Nonzero only for a return; names a Host-issued native move observation.
  std::uint64_t returnOffer = 0;
  bool operator==(const LocalWindowDrag &) const = default;

  bool sameDrag(const LocalWindowDrag &other) const noexcept
  {
    auto value = *this;
    value.kind = other.kind;
    value.sequence = other.sequence;
    value.sourceX = other.sourceX;
    value.sourceY = other.sourceY;
    value.destinationX = other.destinationX;
    value.destinationY = other.destinationY;
    value.releaseSequence = other.releaseSequence;
    value.releaseTime = other.releaseTime;
    return value == other;
  }
};
inline bool validLocalWindowDrag(const LocalWindowDrag &value) noexcept
{
  const auto nonzero = [](const auto &pin) {
    return std::any_of(pin.begin(), pin.end(), [](auto byte) { return byte != 0; });
  };
  const bool release = value.releaseSequence > value.sequence && value.releaseTime > value.pressTime;
  const bool releaseValid =
      value.kind == LocalWindowDrag::Kind::Drop || value.kind == LocalWindowDrag::Kind::Finish ? release
      : value.kind == LocalWindowDrag::Kind::Cancel && release                                 ? true
                                                               : !value.releaseSequence && !value.releaseTime;
  return releaseValid && value.returnOffer <= ((std::uint64_t{1} << 53) - 1) &&
         value.kind >= LocalWindowDrag::Kind::Begin && value.kind <= LocalWindowDrag::Kind::Progress &&
         (value.kind != LocalWindowDrag::Kind::Progress ||
          (!value.returnOffer && value.side == WindowDragEdgeSide::Top && value.sourceY == value.source.y)) &&
         value.side >= WindowDragEdgeSide::Left && value.side <= WindowDragEdgeSide::Bottom && value.drag &&
         value.drag <= ((std::uint64_t{1} << 53) - 1) && value.server && value.recipient && value.boundary &&
         value.captureEpoch && value.pressSequence && value.pressTime && value.sequence > value.pressSequence &&
         value.coreConnection && value.window && value.eventNumber >= 0 && nonzero(value.corePin) &&
         nonzero(value.windowSharePin) && value.source.contains(value.sourceX, value.sourceY) &&
         value.destination.contains(value.destinationX, value.destinationY);
}
// Bounded independent replay state. Hold refreshes liveness, never motion or
// the absolute preparation deadline. Cancel must name the exact last update.
class LocalWindowDragGate final
{
public:
  bool accept(const LocalWindowDrag &value) noexcept
  {
    if (!validLocalWindowDrag(value))
      return false;
    if (value.kind == LocalWindowDrag::Kind::Begin) {
      if (m_current || value.drag <= m_last)
        return false;
      m_last = value.drag;
      m_progress = value.sequence;
      m_moved = false;
    } else {
      if (!m_current || !m_current->sameDrag(value))
        return false;
      if (m_current->kind == LocalWindowDrag::Kind::Drop && value.kind != LocalWindowDrag::Kind::Cancel &&
          value.kind != LocalWindowDrag::Kind::Finish)
        return false;
      if (value.kind == LocalWindowDrag::Kind::Finish && m_current->kind != LocalWindowDrag::Kind::Drop)
        return false;
      if (value.kind == LocalWindowDrag::Kind::Progress) {
        auto expected = *m_current;
        expected.kind = value.kind;
        expected.sequence = value.sequence;
        expected.destinationY = value.destinationY;
        if (m_moved || value != expected || value.sequence <= m_progress ||
            value.destinationY > m_current->destinationY)
          return false;
        m_progress = value.sequence;
        return true; // Preserve the entire authoritative command, including its sequence.
      }
      if (value.kind == LocalWindowDrag::Kind::Motion) {
        if (value.sequence <= m_current->sequence || value.sequence < m_progress)
          return false;
        m_moved = true;
      } else {
        auto expected = *m_current;
        expected.kind = value.kind;
        if (value.kind == LocalWindowDrag::Kind::Drop) {
          expected.releaseSequence = value.releaseSequence;
          expected.releaseTime = value.releaseTime;
        }
        if (value != expected)
          return false;
      }
    }
    if (value.kind == LocalWindowDrag::Kind::Cancel || value.kind == LocalWindowDrag::Kind::Finish) {
      m_retired[m_nextRetired] = value;
      m_nextRetired = (m_nextRetired + 1) % m_retired.size();
      m_current.reset();
    } else
      m_current = value;
    return true;
  }
  bool matchesReply(const LocalWindowDrag &value) const noexcept
  {
    if (!validLocalWindowDrag(value) || value.kind == LocalWindowDrag::Kind::Progress)
      return false;
    const auto matches = [&](const LocalWindowDrag &expected) {
      return expected.drag == value.drag && expected.sameDrag(value) && value.sequence <= expected.sequence &&
             (!value.releaseSequence ||
              (value.releaseSequence == expected.releaseSequence && value.releaseTime == expected.releaseTime));
    };
    return (m_current && matches(*m_current)) || std::any_of(m_retired.begin(), m_retired.end(), matches);
  }

private:
  std::optional<LocalWindowDrag> m_current;
  // Several edges can retire while the peer is still resolving the first.
  // This history is for validating late replies only. accept() still admits
  // updates for exactly one current drag and rejects every retired ID.
  std::array<LocalWindowDrag, 8> m_retired{};
  std::size_t m_nextRetired = 0;
  std::uint64_t m_last = 0, m_progress = 0;
  bool m_moved = false;
};
struct LocalWindowDragStatus
{
  enum class Kind : std::uint8_t
  {
    Ready = 1,
    Committed,
    Cancelled,
    Finished,
    TopGrip
  };
  Kind kind = Kind::Cancelled;
  LocalWindowDrag command;
  // Host-observed distance from the top edge to the retained Mac grip.
  // Never supplied by the network Viewer. Only valid on the initial Begin.
  std::uint8_t topInset = 0;
};
inline bool validLocalWindowDragStatus(const LocalWindowDragStatus &value)
{
  return validLocalWindowDrag(value.command) && value.command.kind != LocalWindowDrag::Kind::Progress &&
         value.kind >= LocalWindowDragStatus::Kind::Ready && value.kind <= LocalWindowDragStatus::Kind::TopGrip &&
         (value.kind == LocalWindowDragStatus::Kind::TopGrip
              ? value.topInset && value.command.kind == LocalWindowDrag::Kind::Begin && !value.command.returnOffer &&
                    value.command.side == WindowDragEdgeSide::Top && value.command.sourceY == value.command.source.y &&
                    value.topInset < value.command.source.height &&
                    std::int64_t(value.command.source.y) + value.topInset <= INT32_MAX
              : value.topInset == 0) &&
         (value.kind != LocalWindowDragStatus::Kind::Finished || value.command.kind == LocalWindowDrag::Kind::Finish) &&
         (value.kind != LocalWindowDragStatus::Kind::Committed || value.command.kind == LocalWindowDrag::Kind::Drop) &&
         (value.kind != LocalWindowDragStatus::Kind::Ready ||
          (value.command.kind == LocalWindowDrag::Kind::Begin || value.command.kind == LocalWindowDrag::Kind::Motion ||
           value.command.kind == LocalWindowDrag::Kind::Hold));
}
} // namespace deskflow::windowshare
