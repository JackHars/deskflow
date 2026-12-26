/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include <QMetaObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QTimer>
#include <chrono>
#include <cstdint>
#include <functional>
#include <utility>
#include <vector>

namespace deskflow::windowshare {

// A successful native write is only a request. A fresh observation, under the
// same authority, must verify it before the absolute deadline. Native events
// and the existing host watchdog request coalesced checks; neither is proof of
// placement. There are no sleeps, recursive event loops or automatic rewrites.
class NativePlacementVerification final : public QObject
{
public:
  enum class Observation
  {
    Pending,
    Verified,
    Invalid
  };
  using Clock = std::chrono::steady_clock;
  static constexpr int maximumAgeMs = 2000;
  using Now = std::function<Clock::time_point()>;
  using Probe = std::function<Observation(QString *)>;
  using ObservationCompletion = std::function<void(Observation, QString)>;
  // Native reads may finish later, but completion must return to this thread.
  using AsyncProbe = std::function<void(ObservationCompletion)>;
  using Completion = std::function<void(bool, QString)>;
  using Preparation = std::vector<std::function<bool()>>;
  using PreparationCompletion = std::function<void(bool)>;
  using AsyncPreparation = std::function<void(PreparationCompletion)>;
  using AsyncPreparations = std::vector<AsyncPreparation>;

  NativePlacementVerification(Probe probe, Completion completion, Now now = Clock::now)
      : NativePlacementVerification(
            AsyncProbe([probe = std::move(probe)](ObservationCompletion complete) {
              QString reason;
              const auto observed = probe(&reason);
              complete(observed, std::move(reason));
            }),
            std::move(completion), std::move(now)
        )
  {
  }
  NativePlacementVerification(AsyncProbe probe, Completion completion, Now now = Clock::now)
      : m_probe(std::move(probe)),
        m_completion(std::move(completion)),
        m_now(std::move(now)),
        m_due(m_now() + std::chrono::milliseconds(maximumAgeMs))
  {
    m_timer.setSingleShot(true);
    m_timer.setTimerType(Qt::PreciseTimer);
    QObject::connect(&m_timer, &QTimer::timeout, this, [this] { expire(); });
    m_timer.start(std::chrono::milliseconds(maximumAgeMs));
  }
  // Each native write returns to Qt before the next operation.
  // The original deadline includes preparation and is never renewed by a step.
  void prepare(Preparation steps)
  {
    prepareAfter([](PreparationCompletion complete) { complete(true); }, std::move(steps));
  }
  // Read-only notification registration may block in another application's
  // AX bridge. It supplies wakeups, never placement authority. Its completion
  // must return to this thread before the separately fenced writes can start.
  // Registration shares the original absolute deadline with all later steps.
  void prepareAfter(AsyncPreparation observe, Preparation steps)
  {
    AsyncPreparations asynchronous;
    asynchronous.reserve(steps.size());
    for (auto &step : steps)
      asynchronous.emplace_back([step = std::move(step)](PreparationCompletion complete) { complete(step()); });
    prepareAsyncAfter(std::move(observe), std::move(asynchronous));
  }
  // Each action may perform its own read-only native observations off-thread,
  // then return here for a separately fenced write. At most one action is
  // outstanding, and duplicate/stale completion cannot advance the sequence.
  void prepareAsyncAfter(AsyncPreparation observe, AsyncPreparations steps)
  {
    if (m_done || m_issued || m_preparing)
      return;
    if (m_now() >= m_due) {
      expire();
      return;
    }
    m_preparing = true;
    m_preparationReading = true;
    m_preparation = std::move(steps);
    const QPointer<NativePlacementVerification> alive(this);
    observe([alive](bool success) {
      if (!alive || alive->m_done || !alive->m_preparationReading)
        return;
      alive->m_preparationReading = false;
      if (alive->m_now() >= alive->m_due) {
        alive->expire();
        return;
      }
      if (!success) {
        alive->fail("Native placement notification preparation failed");
        return;
      }
      alive->queuePreparation();
    });
  }
  void issued()
  {
    if (m_done || m_issued || m_preparing)
      return;
    m_issued = true;
    changed();
  }
  void changed()
  {
    if (m_done || !m_issued || m_scheduled)
      return;
    if (m_reading) {
      m_recheck = true;
      return;
    }
    m_scheduled = true;
    QMetaObject::invokeMethod(this, [this] { check(); }, Qt::QueuedConnection);
  }
  // The post-read identity check can be the first observation of the
  // compositor catching up to AX. Consume that transition once, only
  // during a pending read. It requests a new probe, never success.
  void compositorCaughtUp()
  {
    if (!m_reading || !withinDeadline() || std::exchange(m_compositorNotified, true))
      return;
    changed();
  }
  void expire()
  {
    if (m_done)
      return;
    const auto remaining = m_due - m_now();
    if (remaining > Clock::duration::zero())
      m_timer.start(std::chrono::ceil<std::chrono::milliseconds>(remaining));
    else
      finish(false, "Native placement verification timed out" + (m_reason.isEmpty() ? QString{} : ": " + m_reason));
  }
  void fail(QString reason)
  {
    finish(false, std::move(reason));
  }
  void cancel()
  {
    m_done = true;
    m_timer.stop();
    m_completion = {};
  }
  bool pending() const
  {
    return !m_done;
  }
  bool withinDeadline() const
  {
    return !m_done && m_now() < m_due;
  }
  // Native observations can block. Fence one fresh observation with cheap
  // lifecycle checks, rather than making the native observer its own fence
  // and repeating permission/display IPC around every individual read.
  bool observeAuthority(std::function<bool()> current, std::function<bool()> observe) const
  {
    const QPointer<const NativePlacementVerification> alive(this);
    if (!withinDeadline() || !current() || !alive || !withinDeadline())
      return false;
    const bool observed = observe();
    return alive && observed && current() && alive && withinDeadline();
  }

private:
  void queuePreparation()
  {
    QMetaObject::invokeMethod(this, [this] { prepareNext(); }, Qt::QueuedConnection);
  }
  void prepareNext()
  {
    if (m_done || m_actionReading)
      return;
    if (m_now() >= m_due) {
      expire();
      return;
    }
    if (m_preparationIndex == m_preparation.size()) {
      m_preparing = false;
      issued();
      return;
    }
    const QPointer<NativePlacementVerification> alive(this);
    // Either callback may destroy/cancel its owner. Keep the current action
    // alive independently, and never run another action in this dispatch turn.
    const auto step = m_preparation[m_preparationIndex++];
    m_actionReading = true;
    const auto serial = ++m_actionSerial;
    step([alive, serial](bool success) {
      if (!alive || alive->m_done || !alive->m_actionReading || alive->m_actionSerial != serial)
        return;
      alive->m_actionReading = false;
      if (alive->m_now() >= alive->m_due) {
        alive->expire();
        return;
      }
      if (!success) {
        alive->fail("Native placement preparation failed");
        return;
      }
      alive->queuePreparation();
    });
  }
  void check()
  {
    m_scheduled = false;
    if (m_done || m_reading)
      return;
    if (m_now() >= m_due) {
      expire();
      return;
    }
    const QPointer<NativePlacementVerification> alive(this);
    // A native read owns one slot until its callback returns. Notifications
    // during it request only one fresh follow-up; they never overlap reads or
    // reset the transaction's original deadline.
    const auto probe = m_probe;
    m_reading = true;
    const auto serial = ++m_readSerial;
    probe([alive, serial](Observation result, QString reason) {
      if (!alive || alive->m_done || !alive->m_reading || alive->m_readSerial != serial)
        return;
      alive->m_reading = false;
      alive->m_reason = std::move(reason);
      if (alive->m_now() >= alive->m_due) {
        alive->expire();
        return;
      }
      if (result != Observation::Pending) {
        alive->finish(result == Observation::Verified, alive->m_reason);
        return;
      }
      if (std::exchange(alive->m_recheck, false))
        alive->changed();
    });
  }
  void finish(bool success, QString reason)
  {
    if (m_done)
      return;
    m_done = true;
    m_timer.stop();
    auto completion = std::exchange(m_completion, {});
    if (completion)
      completion(success, std::move(reason)); // May destroy this gate.
  }
  AsyncProbe m_probe;
  Completion m_completion;
  Now m_now;
  Clock::time_point m_due;
  QTimer m_timer;
  QString m_reason;
  AsyncPreparations m_preparation;
  std::size_t m_preparationIndex = 0;
  std::uint64_t m_readSerial = 0, m_actionSerial = 0;
  bool m_issued = false, m_scheduled = false, m_done = false, m_preparing = false, m_preparationReading = false,
       m_reading = false, m_recheck = false, m_actionReading = false, m_compositorNotified = false;
};
} // namespace deskflow::windowshare
