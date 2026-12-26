/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "WindowDragPreviewController.h"
#include <QGuiApplication>
#include <QPointer>
#include <QScreen>
#include <QWindow>
#include <algorithm>
#include <cmath>
#include <limits>
#include <utility>
#ifdef WINDOWSHARE_QT_WAYLAND
#include <QtGui/qpa/qplatformscreen.h>
#include <QtGui/qpa/qplatformwindow.h>
#endif

namespace deskflow::windowshare {
WindowDragPreviewController::Paint WindowDragPreviewController::Paint::fromWindow(
    const QWindow &window, QString association, std::uint64_t geometry, std::uint64_t serial, std::uint64_t surface
)
{
  QList<QRect> workAreas;
#ifdef WINDOWSHARE_QT_WAYLAND
  // Core coordinates and Mutter's move/readback use compositor units. Qt
  // applies its own UI scaling to QWindow and QScreen, while the backing
  // buffer can have a separate scale. Read both native extents from QPA.
  if (QGuiApplication::platformName().startsWith(QStringLiteral("wayland"))) {
    const auto *platform = window.handle();
    if (!platform)
      return {};
    for (auto *screen : QGuiApplication::screens()) {
      if (!screen->handle())
        return {};
      workAreas.append(screen->handle()->availableGeometry());
    }
    const auto client = platform->geometry().size();
    const auto outer = QRect(QPoint{}, client).marginsAdded(platform->frameMargins()).size();
    return {std::move(association), geometry, serial, surface, client, outer, std::move(workAreas)};
  }
#endif
  for (auto *screen : QGuiApplication::screens())
    workAreas.append(screen->availableGeometry());
  // QWidget::frameGeometry() can omit Wayland client-side decorations.
  const auto client = window.size();
  const auto outer = QRect(QPoint{}, client).marginsAdded(window.frameMargins()).size();
  return {std::move(association), geometry, serial, surface, client, outer, std::move(workAreas)};
}

std::optional<QPoint> WindowDragPreviewController::Paint::origin(const WindowDragPreviewCommand &command) const
{
  // Mutter constrains programmatic moves to the work area. At the bottom
  // edge, putting the titlebar under the pointer would put nearly the entire
  // window offscreen. Fit the decorated preview before asking for an exact
  // move. The request, native readback and subsequent paint must still agree.
  if (client.isEmpty() || outer.width() < client.width() || outer.height() < client.height())
    return {};
  const auto x = std::int64_t(command.x) - qRound(command.anchorX * client.width());
  const auto y = std::int64_t(command.y) - qRound(command.anchorY * client.height());
  if (x < INT32_MIN || x > INT32_MAX || y < INT32_MIN || y > INT32_MAX)
    return {};
  // The Core desktop bounds can include gaps between mixed-scale outputs.
  // Choose the nearest real work area, never a point in the bounding gap.
  double closest = std::numeric_limits<double>::infinity();
  std::optional<QPoint> result;
  for (const auto &area : workAreas) {
    if (area.width() < outer.width() || area.height() < outer.height())
      continue;
    const auto distance = std::hypot(
        double(command.x) - std::clamp(command.x, area.left(), area.right()),
        double(command.y) - std::clamp(command.y, area.top(), area.bottom())
    );
    if (distance >= closest)
      continue;
    closest = distance;
    result = QPoint(
        std::clamp(int(x), area.left(), area.left() + (area.width() - outer.width())),
        std::clamp(int(y), area.top(), area.top() + (area.height() - outer.height()))
    );
  }
  return result;
}

WindowDragPreviewController::WindowDragPreviewController(Providers providers, QObject *parent)
    : QObject(parent),
      m_providers(std::move(providers))
{
  m_poll.setInterval(8);
  m_poll.setTimerType(Qt::PreciseTimer);
  connect(&m_poll, &QTimer::timeout, this, [this] { poll(); });
}
WindowDragPreviewController::~WindowDragPreviewController()
{
  stop();
}
bool WindowDragPreviewController::current() const
{
  return !m_stopped && m_command && !m_deadline.hasExpired() && !m_silence.hasExpired();
}
bool WindowDragPreviewController::exactPaint(const Paint &paint) const
{
  return m_surface && m_surface->sameSurface(paint) && paint.serial && !paint.association.isEmpty() &&
         paint.client.width() > 0 && paint.client.height() > 0;
}
bool WindowDragPreviewController::receive(const WindowDragPreviewCommand &command)
{
  if (m_stopped)
    return false;
  (void)parseWindowDragPreviewCommand(windowDragPreviewJson(command));
  if (m_command) {
    if (!current() || m_dropped || command.drag != m_command->drag || command.geometry != m_command->geometry ||
        command.anchorX != m_command->anchorX || command.anchorY != m_command->anchorY ||
        (command.kind == WindowDragPreviewCommand::Kind::Move ? command.sequence <= m_command->sequence
                                                              : !command.samePosition(*m_command))) {
      deny();
      return false;
    }
  } else if (command.kind != WindowDragPreviewCommand::Kind::Move) {
    return false;
  }
  if (command.kind == WindowDragPreviewCommand::Kind::Cancel) {
    stop();
    return true;
  }
  if (m_drop) {
    deny();
    return false;
  }
  if (!m_command) {
    m_deadline = QDeadlineTimer(30000);
    m_initialSequence = command.sequence;
  }
  if (command.kind != WindowDragPreviewCommand::Kind::Hold)
    m_progress.reset();
  m_command = command;
  m_silence = QDeadlineTimer(350);
  if (!m_poll.isActive())
    m_poll.start();
  if (command.kind == WindowDragPreviewCommand::Kind::Drop) {
    m_drop = true;
    m_deadline = QDeadlineTimer(qMin<qint64>(m_deadline.remainingTime(), 1500));
    m_silence = m_deadline;
  }
  const QPointer<WindowDragPreviewController> alive(this);
  present();
  if (alive)
    poll();
  return alive && !m_stopped;
}
bool WindowDragPreviewController::native(
    GnomeWindowDragAction action, const WindowDragPreviewCommand &command,
    std::function<void(const GnomeWindowDragReply &)> finished
)
{
  if (!current() || !m_surface || !m_providers.native)
    return false;
  GnomeWindowDragRequest request{0, command.drag, command.sequence, m_surface->association, action, 0, 0};
  if (action == GnomeWindowDragAction::Place) {
    const auto origin = m_surface->origin(command);
    if (!origin)
      return false;
    request.x = origin->x();
    request.y = origin->y();
  }
  m_busy = true;
  const auto generation = m_generation;
  const QPointer<WindowDragPreviewController> alive(this);
  const auto callback = m_providers.native;
  const bool started =
      callback(request, [alive, generation, request, finished = std::move(finished)](const auto &reply) {
        if (!alive || alive->m_generation != generation || alive->m_stopped)
          return;
        auto binding = reply.binding;
        binding.request = 0; // The endpoint owns and validates its separate counter.
        alive->m_busy = false;
        if (!alive->current() || !reply.ok || binding != request) {
          alive->deny();
          return;
        }
        finished(reply);
      });
  if (!alive)
    return false;
  if (!started)
    m_busy = false;
  return started;
}
bool WindowDragPreviewController::progress(
    std::uint64_t drag, std::uint64_t geometry, std::uint64_t sequence, int distance
)
{
  if (!current() || m_drop || m_dropped || !m_providers.present || m_command->drag != drag ||
      m_command->geometry != geometry || m_command->sequence != m_initialSequence ||
      sequence <= (m_progress ? m_progress->sequence : m_initialSequence) || distance <= 0 ||
      std::int64_t(m_command->y) - distance < INT32_MIN || (m_progress && m_command->y - distance > m_progress->y))
    return false;
  auto visual = *m_command;
  visual.sequence = sequence;
  visual.kind = WindowDragPreviewCommand::Kind::Move;
  visual.y -= distance;
  m_progress = visual;
  present();
  return true;
}
void WindowDragPreviewController::present()
{
  if (!m_providers.present || !m_command || !m_surface || !m_placement || m_stopped)
    return;
  // Many consecutive positions share the same clamped native frame.
  // Present the latest slice even while an older placement is being
  // verified. Only the exact native check may acknowledge movement.
  const auto origin = m_surface->origin(*m_command);
  const auto frame = m_placement->frame;
  if (!origin)
    return;
  // A small sideways movement must not freeze a vertical reveal while
  // waiting for the next horizontal placement. The current native surface
  // must still contain the grip on the same clamped edge. This is only a
  // paint update. Acknowledgements always use the actual verified frame.
  const auto command = m_progress.value_or(*m_command);
  const bool lateral = !m_drop && m_verified && origin->y() == frame.top() && frame.contains(command.x, command.y) &&
                       std::any_of(m_surface->workAreas.begin(), m_surface->workAreas.end(), [&](const QRect &area) {
                         return area.contains(frame) && area.contains(QRect(*origin, frame.size()));
                       });
  if (*origin == frame.topLeft() || lateral) {
    const auto show = m_providers.present;
    show(command, frame);
  }
}
std::optional<WindowDragPreviewController::Paint> WindowDragPreviewController::firstSurface() const
{
  const QPointer<const WindowDragPreviewController> alive(this);
  const auto read = m_providers.paint;
  const auto painted = read ? read() : std::nullopt;
  if (!alive || m_stopped)
    return {};
  if (painted)
    return painted->serial ? painted : std::nullopt;
  if (m_verified || m_drop || !m_providers.mapped || !m_command || m_initialSequence != m_command->sequence ||
      (m_surface && m_surface->serial))
    return {};
  const auto mapped = m_providers.mapped;
  const auto surface = mapped();
  return surface && !surface->serial ? surface : std::nullopt;
}
void WindowDragPreviewController::startMove()
{
  if (!m_command || !m_providers.paint)
    return deny();
  const QPointer<WindowDragPreviewController> alive(this);
  const auto paint = firstSurface();
  if (!alive || m_stopped)
    return;
  if (!paint || paint->geometry != m_command->geometry || !paint->surface || paint->association.isEmpty() ||
      paint->client.isEmpty())
    return; // Wait for the actual map or a real first frame.
  if (!m_surface)
    m_surface = paint;
  if (!m_surface->sameSurface(*paint))
    return deny();
  m_work = *m_command;
  m_work->kind = WindowDragPreviewCommand::Kind::Move;
  m_paint = 0;
  const auto work = *m_work;
  if (!native(
          GnomeWindowDragAction::Place, work,
          [this](const auto &placed) {
            const QPointer<WindowDragPreviewController> alive(this);
            const auto paint = firstSurface();
            if (!alive || m_stopped)
              return;
            if (!paint || !m_surface || !m_surface->sameSurface(*paint))
              return deny();
            m_placement = placed;
            m_beforePaint = paint;
            present();
            if (!alive || m_stopped)
              return;
            const auto repaint = m_providers.repaint;
            if (repaint)
              repaint();
          }
      ) &&
      alive)
    deny();
}
void WindowDragPreviewController::verifyPaint()
{
  const QPointer<WindowDragPreviewController> alive(this);
  const auto painted = firstSurface();
  if (!alive || m_stopped)
    return;
  if (!painted || !m_surface || !m_surface->sameSurface(*painted))
    return deny();
  if (!m_beforePaint->serial && !painted->serial)
    return; // Placed, still transparent. No acknowledgement or input.
  if (!exactPaint(*painted))
    return deny();
  if (!m_beforePaint->serial) {
    // The decoded image may have been submitted while Place was in
    // flight. Require a newer paint of the placed surface even in that
    // race. The image can already be visible while its witness catches up.
    m_beforePaint = painted;
    const auto repaint = m_providers.repaint;
    if (repaint)
      repaint();
    return;
  }
  if (painted->serial <= m_beforePaint->serial)
    return;
  if (m_drop && m_providers.settled) {
    const auto settled = m_providers.settled;
    if (!settled() || !alive || m_stopped)
      return;
  }
  m_paint = painted->serial;
  m_beforePaint.reset();
  const auto work = *m_work;
  if (!native(
          GnomeWindowDragAction::Verify, work,
          [this, work](const auto &verified) {
            if (!m_placement || verified.frame != m_placement->frame || verified.revision != m_placement->revision)
              return deny();
            acknowledge(work);
          }
      ) &&
      alive)
    deny();
}
void WindowDragPreviewController::acknowledge(const WindowDragPreviewCommand &work, bool dropped)
{
  const QPointer<WindowDragPreviewController> alive(this);
  const auto read = m_providers.paint;
  const auto paint = read ? read() : std::nullopt;
  if (!alive)
    return;
  if (!current() || !paint || !exactPaint(*paint) || !m_placement || !m_paint)
    return deny();
  m_verified = true;
  auto acknowledged = work;
  if (dropped) {
    acknowledged.kind = WindowDragPreviewCommand::Kind::Drop;
    m_dropped = true;
    m_poll.stop();
  }
  const auto reply = m_providers.reply;
  const WindowDragPreviewReply result{acknowledged, true, m_placement->frame, m_paint, m_placement->revision};
  if (reply)
    reply(result);
}
void WindowDragPreviewController::drop()
{
  const auto work = *m_work;
  const QPointer<WindowDragPreviewController> alive(this);
  if (!native(
          GnomeWindowDragAction::Finish, work,
          [this, work](const auto &finished) {
            if (!m_placement || finished.frame != m_placement->frame)
              return deny();
            acknowledge(work, true);
          }
      ) &&
      alive)
    deny();
}
void WindowDragPreviewController::frameAvailable()
{
  // React to the first compositor map and the exact post-placement
  // paint without waiting for a timer tick. This signal is only a wakeup.
  // Both paths still read the provider and use the ordinary native gates.
  if (!m_work || m_beforePaint || m_drop)
    poll();
}
void WindowDragPreviewController::poll()
{
  if (m_stopped || m_dropped || !m_command)
    return;
  if (!current())
    return deny();
  if (m_busy)
    return;
  // Once the first position has been confirmed, an obsolete placement
  // cannot authorize anything. Use the next frame for the newest position
  // instead of waiting a full paint and readback for every old sample.
  // Each Place still checks the native position and surface. The first
  // and final paints, and every position we report, are always verified.
  if (m_verified && m_beforePaint && m_work && m_work->sequence < m_command->sequence)
    m_beforePaint.reset();
  if (m_beforePaint)
    return verifyPaint();
  if (!m_work || m_work->sequence != m_command->sequence)
    return startMove();
  if (m_drop && m_placement && m_paint) {
    if (m_providers.settled) {
      const QPointer<WindowDragPreviewController> alive(this);
      const auto settled = m_providers.settled;
      if (!settled() || !alive || m_stopped)
        return;
    }
    return drop();
  }
  if (m_command->kind == WindowDragPreviewCommand::Kind::Hold) {
    // One heartbeat per received Hold, not an autonomous liveness extension.
    m_command->kind = WindowDragPreviewCommand::Kind::Move;
    const QPointer<WindowDragPreviewController> alive(this);
    if (!native(
            GnomeWindowDragAction::Hold, *m_work,
            [this](const auto &held) {
              if (!m_placement || held.frame != m_placement->frame || held.revision != m_placement->revision)
                deny();
            }
        ) &&
        alive)
      deny();
  }
}
void WindowDragPreviewController::deny()
{
  const auto command = m_command;
  const auto reply = m_providers.reply;
  const QPointer<WindowDragPreviewController> alive(this);
  stop();
  if (alive && command && reply)
    reply(WindowDragPreviewReply{*command, false, {}, 0, 0});
}
void WindowDragPreviewController::stop()
{
  if (m_stopped)
    return;
  m_stopped = true;
  ++m_generation;
  m_poll.stop();
  const auto native = m_providers.native;
  m_providers = {};
  if (m_surface && m_work && native && !m_dropped) {
    const GnomeWindowDragRequest request{
        0, m_work->drag, m_work->sequence, m_surface->association, GnomeWindowDragAction::Cancel, 0, 0
    };
    // Cleanup is best effort; the source receives denial, the preview closes,
    // and the provider's independent deadline prevents a late result reviving it.
    try {
      native(request, [](const auto &) {});
    } catch (...) {
    }
  }
}
} // namespace deskflow::windowshare
