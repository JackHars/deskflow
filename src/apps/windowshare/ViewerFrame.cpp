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
  const auto size = frame.imageSize();
  const auto bytes = size.width() * size.height() * 4;
  const auto encoded = value.toString();
  if (encoded.size() != 4 * ((bytes + 2) / 3))
    return {};
  const auto raw = QByteArray::fromBase64Encoding(encoded.toLatin1(), QByteArray::AbortOnBase64DecodingErrors);
  if (!raw || raw.decoded.size() != bytes)
    return {};
  const QImage atlas(
      reinterpret_cast<const uchar *>(raw.decoded.constData()), size.width(), size.height(), size.width() * 4,
      QImage::Format_RGBA8888_Premultiplied
  );
  // The sheet must contain six visible controls with transparent margins.
  // A badge, an empty image or an opaque rectangle cannot become a target.
  const int side = frame.buttonPixels();
  for (int column = 0; column < MacWindowFrame::Count; ++column)
    for (int row = 0; row < 2; ++row) {
      const QPoint tile(column * side, row * side);
      const auto minimumAlpha = (frame.enabled & (1 << column)) ? 160 : 1;
      if (qAlpha(atlas.pixel(tile)) > 64 || qAlpha(atlas.pixel(tile + QPoint(side / 2, side / 2))) < minimumAlpha)
        return {};
    }
  return atlas.copy();
}

} // namespace

void Viewer::applyWindowFrame(const QJsonObject &metadata, QSizeF source, bool firstMetadata)
{
  // Decide before the first native surface exists. Changing decorations on a
  // mapped Wayland toplevel can destroy the surface placed by the drag.
  const auto frame = MacWindowFrame::parse(metadata.value("macFrame"), source);
  if ((!firstMetadata && !m_macFrame) || (firstMetadata && !frame))
    return;
  auto buttons = frame ? nativeButtons(*frame, metadata.value("macButtonAtlas")) : QImage();
  if (m_macFrame != frame || m_macButtons != buttons) {
    m_pressedButton = m_hoverButton = -1;
    // A new decoration cannot inherit a close request queued before the
    // Mac confirmed focus on the old controls.
    m_pendingInputs.removeIf([](const QJsonObject &input) { return input.value("kind") == "window-close"; });
  }
  if (buttons.isNull()) {
    if (m_macFrame) {
      m_macFrame->enabled = 0;
      m_macButtons = {};
    }
    return;
  }
  if (firstMetadata) {
    setWindowFlag(Qt::FramelessWindowHint);
    setAttribute(Qt::WA_OpaquePaintEvent, false);
    setAttribute(Qt::WA_TranslucentBackground);
  }
  m_macFrame = frame;
  m_macButtons = std::move(buttons);
}

void Viewer::paintWindowFrame(QPainter &painter)
{
  const auto video = videoRect();
  painter.save();
  painter.translate(video.topLeft());
  painter.scale(video.width() / m_source.width(), video.height() / m_source.height());
  const QRectF source(QPointF(), m_source);
  // Preserve the accelerated rectangular scaling path for the entire RGB
  // frame. Only the narrow area outside the corners needs antialiasing.
  painter.setCompositionMode(QPainter::CompositionMode_Source);
  painter.drawImage(source, m_image);
  painter.setCompositionMode(QPainter::CompositionMode_SourceOver);
  painter.setRenderHint(QPainter::Antialiasing);
  if (!m_macButtons.isNull() && m_frameGeometry == m_geometry) {
    // Extend just the adjacent vertical slice of the live title bar. Its
    // current tint, gradient and appearance follow the Mac on every frame.
    const auto strip = m_macFrame->strip();
    const auto sx = m_image.width() / m_source.width(), sy = m_image.height() / m_source.height();
    const auto column = std::min(m_image.width() - 1, qRound((strip.right() + 2) * sx));
    const auto row = std::min(m_image.height() - 1, qRound(strip.center().y() * sy));
    const bool dark = m_image.pixelColor(column, row).lightness() < 128;
    painter.drawImage(QRectF(strip), m_image, QRectF(column, strip.y() * sy, 1, strip.height() * sy));
    const int side = m_macFrame->buttonPixels();
    for (int i = 0; i < MacWindowFrame::Count; ++i) {
      const QRectF button(m_macFrame->controls[i]);
      const bool enabled = m_macFrame->enabled & (1 << i);
      const QRectF normal(i * side, 0, side, side);
      const auto alternate = normal.translated(0, side);
      painter.drawImage(button, m_macButtons, !enabled && dark ? alternate : normal);
      if (enabled && m_hoverButton >= 0) {
        painter.setOpacity(i == m_pressedButton && i == m_hoverButton ? 1.0 : 0.72);
        painter.drawImage(button, m_macButtons, alternate);
        painter.setOpacity(1.0);
      }
    }
  }
  // On macOS 26 a unified toolbar expands the corner curve to the
  // stoplights' center line. The video has no alpha outside that curve.
  // Preserve the smaller, fixed corners of older AppKit windows.
  int radius = m_macFrame->radius;
  if (radius >= 16 && m_macFrame->title)
    radius = qBound(radius, m_macFrame->height() / 2, 32);
  QPainterPath outside;
  outside.addRect(source.adjusted(-1, -1, 1, 1));
  outside.addRoundedRect(source, radius, radius);
  painter.setCompositionMode(QPainter::CompositionMode_Clear);
  painter.fillPath(outside, Qt::black);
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
