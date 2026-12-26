/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include <QByteArray>
#include <QJsonArray>
#include <QJsonObject>
#include <QRect>
#include <array>
#include <optional>

namespace deskflow::windowshare {

// All positions are relative to the Mac window, in points. A decoration
// describes one standard AppKit title bar. Never infer a close target from
// pixels or the location of an arbitrary application's toolbar.
struct MacWindowFrame
{
  enum Button
  {
    Close,
    Minimize,
    Zoom,
    Count
  };
  std::array<QRect, Count> controls;
  int enabled = 0;
  int radius = 0;
  // On unified toolbars only the observed title is a drag region.
  std::optional<QRect> title;
  int height() const
  {
    return controls[Close].y() * 2 + controls[Close].height();
  }
  QRect strip() const
  {
    return controls[Close].united(controls[Minimize]).united(controls[Zoom]).adjusted(-4, -4, 4, 4);
  }
  // Three columns of Retina images. The second row contains the pressed
  // states, or the dark appearance for disabled controls.
  int buttonPixels() const
  {
    return controls[Close].width() * 2;
  }
  static QSize imageSizeFor(int side)
  {
    return {Count * side, 2 * side};
  }
  QSize imageSize() const
  {
    return imageSizeFor(buttonPixels());
  }
  bool valid(QSizeF source) const
  {
    if (enabled < 0 || enabled > 7 || radius < 0 || radius > 24 || height() > 80 || height() >= source.height())
      return false;
    for (int i = 0; i < Count; ++i) {
      const auto &r = controls[i];
      if (r.x() < 4 || r.x() > 96 || r.y() < 4 || r.y() > 32 || r.width() < 10 || r.width() > 19 ||
          r.height() != r.width() || r.y() != controls[Close].y() || r.size() != controls[Close].size())
        return false;
      if (i && (r.left() <= controls[i - 1].right() + 1 || r.left() > controls[i - 1].right() + 16))
        return false;
    }
    const auto patch = strip();
    const QRectF bounds(QPointF(), source);
    return patch.width() <= 86 && patch.right() + 3 < source.width() && bounds.contains(QRectF(patch)) &&
           (!title || (title->isValid() && title->left() > patch.right() && title->top() >= 0 && title->bottom() < 80 &&
                       bounds.contains(QRectF(*title))));
  }
  QJsonObject json() const
  {
    const auto rect = [](const QRect &r) { return QJsonArray{r.x(), r.y(), r.width(), r.height()}; };
    QJsonArray buttons;
    for (const auto &r : controls)
      buttons.append(rect(r));
    QJsonObject object{{"buttons", buttons}, {"enabled", enabled}, {"radius", radius}};
    if (title)
      object.insert("title", rect(*title));
    return object;
  }
  static std::optional<MacWindowFrame> parse(const QJsonValue &value, QSizeF source)
  {
    const auto rect = [](const QJsonValue &v) {
      const auto a = v.toArray();
      if (a.size() != 4)
        return QRect();
      for (const auto &n : a)
        if (n.toInt(-1) < 0 || n.toInt() > 16384)
          return QRect();
      return QRect(a[0].toInt(), a[1].toInt(), a[2].toInt(), a[3].toInt());
    };
    const auto input = value.toObject();
    const auto buttons = input.value("buttons").toArray();
    if (buttons.size() != Count)
      return {};
    MacWindowFrame result;
    for (int i = 0; i < Count; ++i)
      result.controls[i] = rect(buttons[i]);
    result.enabled = input.value("enabled").toInt(-1);
    result.radius = input.value("radius").toInt(-1);
    if (input.contains("title"))
      result.title = rect(input.value("title"));
    return result.valid(source) ? std::optional(result) : std::nullopt;
  }
  bool operator==(const MacWindowFrame &) const = default;
};

#ifdef Q_OS_MACOS
namespace native {
class WindowButtonRenderer
{
public:
  void prepare();
  QByteArray render(const MacWindowFrame &frame) const;

private:
  QByteArray m_standard;
};
} // namespace native
#endif

} // namespace deskflow::windowshare
