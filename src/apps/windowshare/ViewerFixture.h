/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "MacWindowFrame.h"
#include <QImage>
#include <QPainter>

namespace deskflow::windowshare::fixture {
// The offscreen load and hit-testing fixtures use the same synthetic title bar.
inline void addMacControls(QJsonObject &description, int enabled = 7)
{
  const MacWindowFrame frame{{QRect(8, 8, 16, 16), QRect(31, 8, 16, 16), QRect(54, 8, 16, 16)}, enabled, 16, {}};
  description.insert("macFrame", frame.json());
  QImage pixels(frame.imageSize(), QImage::Format_RGBA8888_Premultiplied);
  pixels.fill(Qt::transparent);
  QPainter paint(&pixels);
  const std::array<QColor, 3> colors{Qt::red, Qt::yellow, Qt::green};
  const int side = frame.buttonPixels();
  for (int i = 0; i < MacWindowFrame::Count; ++i) {
    paint.setBrush(colors[i]);
    paint.drawEllipse(QRect(i * side + 2, 2, side - 4, side - 4));
    paint.setBrush(colors[i].darker(150));
    paint.drawEllipse(QRect(i * side + 2, side + 2, side - 4, side - 4));
  }
  paint.end();
  description.insert(
      "macButtonAtlas",
      QString::fromLatin1(
          QByteArray::fromRawData(reinterpret_cast<const char *>(pixels.constBits()), pixels.sizeInBytes()).toBase64()
      )
  );
}

inline QByteArray retinaFrame()
{
  // Generated 800x600 solid grey H.264 IDR with SPS/PPS. The Mac title
  // bar and all hit boxes are still expressed in 400x300 logical points.
  return QByteArray::fromBase64(
      "AAAAAWdkAB+ssgGQJvy4CIAAAAMAgAAAAwFHjBkkAAAAAWjrw8siwAAAAWWIhAS//vet34FNnIRVrulc"
      "4tMurlDQ9UfaUpni2SAAAAMAAAMAAAMAIYAu861GZDc0ZAAAAwAFGAC9gLsBAAJcBRwQMDLA6wNoEkBc"
      "gYoAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMABs0="
  );
}
} // namespace deskflow::windowshare::fixture
