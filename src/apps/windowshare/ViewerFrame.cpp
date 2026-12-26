/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "Viewer.h"

#include <QMouseEvent>
#include <QPainter>
#include <QPainterPath>
#include <QWindow>
#include <utility>

namespace deskflow::windowshare {
namespace {

// Fixed-size raw pixels avoid handing a peer-supplied file to an image codec.
QImage nativeButtons(const MacWindowFrame &frame, const QJsonValue &value)
{
  const auto size = frame.strip().size() * 2;
  const auto bytes = size.width() * size.height() * 4;
  const auto encoded = value.toString();
  if (encoded.size() != 4 * ((bytes + 2) / 3))
    return {};
  const auto raw = QByteArray::fromBase64Encoding(encoded.toLatin1(), QByteArray::AbortOnBase64DecodingErrors);
  if (!raw || raw.decoded.size() != bytes)
    return {};
  return QImage(
             reinterpret_cast<const uchar *>(raw.decoded.constData()), size.width(), size.height(), size.width() * 4,
             QImage::Format_RGBA8888_Premultiplied
  )
      .copy();
}

void drawMark(QPainter &painter, int button, QRectF bounds)
{
  painter.save();
  painter.translate(bounds.center());
  painter.scale(bounds.width() / 16., bounds.height() / 16.);
  QColor ink(0, 0, 0, 155);
  painter.setPen(QPen(ink, 1.4, Qt::SolidLine, Qt::RoundCap));
  if (button == MacWindowFrame::Close) {
    painter.drawLine(QPointF(-3, -3), QPointF(3, 3));
    painter.drawLine(QPointF(-3, 3), QPointF(3, -3));
  } else if (button == MacWindowFrame::Minimize) {
    painter.drawLine(QPointF(-4, 0), QPointF(4, 0));
  } else {
    painter.setPen(Qt::NoPen);
    painter.setBrush(ink);
    painter.drawPolygon(QPolygonF{{-3.6, -3.6}, {1.9, -3.6}, {-3.6, 1.9}});
    painter.drawPolygon(QPolygonF{{3.6, 3.6}, {-1.9, 3.6}, {3.6, -1.9}});
  }
  painter.restore();
}

} // namespace

void Viewer::applyWindowFrame(const QJsonObject &metadata, QSizeF source, bool firstMetadata)
{
  // Decide before the first native surface exists. Changing decorations on a
  // mapped Wayland toplevel can destroy the surface placed by the drag.
  auto frame = MacWindowFrame::parse(metadata.value("macFrame"), source);
  if (firstMetadata && frame) {
    setWindowFlag(Qt::FramelessWindowHint);
    setAttribute(Qt::WA_OpaquePaintEvent, false);
    setAttribute(Qt::WA_TranslucentBackground);
  } else if (!m_macFrame) {
    return;
  }
  if (m_macFrame != frame) {
    m_pressedButton = m_hoverButton = -1;
    m_macButtons = {};
    m_macFrame = frame;
  }
  if (!frame)
    return;
  if (metadata.contains("macButtons")) {
    auto pixels = nativeButtons(*frame, metadata.value("macButtons"));
    if (pixels.isNull())
      m_pressedButton = m_hoverButton = -1;
    m_macButtons = std::move(pixels);
  }
}

void Viewer::paintWindowFrame(QPainter &painter)
{
  const auto video = videoRect();
  painter.save();
  painter.setRenderHint(QPainter::Antialiasing);
  painter.translate(video.topLeft());
  painter.scale(video.width() / m_source.width(), video.height() / m_source.height());
  const QRectF source(QPointF(), m_source);
  QPainterPath outline;
  outline.addRoundedRect(source, m_macFrame->radius, m_macFrame->radius);
  painter.setClipPath(outline);
  painter.drawImage(source, m_image);
  if (!m_macButtons.isNull() && m_frameGeometry == m_geometry) {
    painter.drawImage(QRectF(m_macFrame->strip()), m_macButtons);
    if (m_hoverButton >= 0) {
      for (int i = 0; i < MacWindowFrame::Count; ++i) {
        if (!(m_macFrame->enabled & (1 << i)))
          continue;
        const QRectF button(m_macFrame->controls[i]);
        if (i == m_pressedButton && i == m_hoverButton) {
          painter.setPen(Qt::NoPen);
          painter.setBrush(QColor(0, 0, 0, 52));
          painter.drawEllipse(button);
        }
        drawMark(painter, i, button);
      }
    }
  }
  painter.restore();
}

int Viewer::frameButtonAt(QPointF source) const
{
  if (!m_macFrame || m_macButtons.isNull())
    return -1;
  for (int i = 0; i < MacWindowFrame::Count; ++i)
    if (QRectF(m_macFrame->controls[i]).contains(source))
      return i;
  return -1;
}

Qt::Edges Viewer::frameEdges(QPointF source) const
{
  if (!m_macFrame || isMaximized() || isFullScreen())
    return {};
  Qt::Edges edges;
  if (source.x() < 4)
    edges |= Qt::LeftEdge;
  if (source.x() >= m_source.width() - 4)
    edges |= Qt::RightEdge;
  if (source.y() < 4)
    edges |= Qt::TopEdge;
  if (source.y() >= m_source.height() - 4)
    edges |= Qt::BottomEdge;
  return edges;
}

bool Viewer::localWindowFrameAt(QPointF source) const
{
  if (!m_macFrame || !QRectF(QPointF(), m_source).contains(source))
    return false;
  return frameEdges(source) || QRectF(m_macFrame->strip()).contains(source) ||
         (m_macFrame->title ? QRectF(*m_macFrame->title).contains(source) : source.y() < m_macFrame->height());
}

void Viewer::updateFrameHover(std::optional<QPointF> point)
{
  const auto button = point ? frameButtonAt(*point) : -1;
  if (std::exchange(m_hoverButton, button) != button)
    update();
  const auto edges = point ? frameEdges(*point) : Qt::Edges();
  if (!edges) {
    if (testAttribute(Qt::WA_SetCursor))
      unsetCursor();
    return;
  }
  const auto horizontal = edges & (Qt::LeftEdge | Qt::RightEdge);
  const auto vertical = edges & (Qt::TopEdge | Qt::BottomEdge);
  const auto shape = !horizontal                                                     ? Qt::SizeVerCursor
                     : !vertical                                                     ? Qt::SizeHorCursor
                     : (edges.testFlag(Qt::LeftEdge) == edges.testFlag(Qt::TopEdge)) ? Qt::SizeFDiagCursor
                                                                                     : Qt::SizeBDiagCursor;
  if (cursor().shape() != shape)
    setCursor(shape);
}

void Viewer::toggleZoom()
{
  if (isMaximized())
    showNormal();
  else
    showMaximized();
}

void Viewer::pressWindowFrame(QMouseEvent *event, int clickCount, QPointF source)
{
  if (event->button() != Qt::LeftButton || event->modifiers() != Qt::NoModifier || !windowHandle())
    return;
  if (QRectF(m_macFrame->strip()).contains(source)) {
    const int button = frameButtonAt(source);
    if (button >= 0 && (m_macFrame->enabled & (1 << button)) && clickCount == 1) {
      m_pressedButton = m_hoverButton = button;
      update();
    }
    return;
  }
  if (const auto edges = frameEdges(source))
    windowHandle()->startSystemResize(edges);
  else if (clickCount == 2 && (m_macFrame->enabled & (1 << MacWindowFrame::Zoom)))
    toggleZoom();
  else
    windowHandle()->startSystemMove();
}

void Viewer::releaseWindowFrame(QMouseEvent *event)
{
  const auto button = std::exchange(m_pressedButton, -1);
  const auto point = mapToSource(event->position());
  updateFrameHover(point);
  update();
  if (button < 0 || button != m_hoverButton || !acceptsLocalInput() || fencesPointer() ||
      event->modifiers() != Qt::NoModifier || !(m_macFrame->enabled & (1 << button)))
    return;
  if (button == MacWindowFrame::Close)
    queueInput({{"kind", "window-close"}});
  else if (button == MacWindowFrame::Minimize)
    showMinimized();
  else if (button == MacWindowFrame::Zoom)
    toggleZoom();
}

} // namespace deskflow::windowshare
