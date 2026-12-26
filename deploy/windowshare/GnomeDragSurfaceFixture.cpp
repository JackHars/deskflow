/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: MIT
 */
// Launched only as an owned Wayland client in the disposable GNOME harness.
// Uses the actual Viewer; no input is posted or routed by this process.
#include "CaptureSettings.h"
#include "VideoDecoder.h"
#include "Viewer.h"
#include "ViewerFixture.h"
#include "WindowDragPreviewController.h"
#include <QApplication>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QTimer>
#include <QWindow>

using namespace deskflow::windowshare;
int main(int argc, char **argv)
{
  QApplication app(argc, argv);
  const bool split = argc == 5 && app.arguments().last() == "--split";
  const bool wide = argc == 5 && app.arguments().last() == "--ultrawide";
  const bool retina = split || wide || (argc == 5 && app.arguments().last() == "--retina");
  if ((argc != 4 && !retina) || app.platformName() != QLatin1String("wayland"))
    return 2;
  QFile frame(QString::fromLocal8Bit(argv[1])), output(QString::fromLocal8Bit(argv[3]));
  if (!frame.open(QIODevice::ReadOnly) || frame.size() > 1024 * 1024 ||
      !output.open(QIODevice::WriteOnly | QIODevice::NewOnly))
    return 2;
  const auto bytes = frame.readAll();
  const QString commandPath = QString::fromLocal8Bit(argv[2]);
  const QSize logical = wide ? QSize(2517, 1048) : (retina ? QSize(560, 334) : QSize(640, 480));
  const auto pixels = VideoDecoder(false).decode(bytes).image.size();
  const auto expected = CaptureSettings{60, retina}.pixels(logical.width(), logical.height(), 1, true);
  if (pixels != QSize(expected.width, expected.height))
    return 2;
  QJsonObject metadata{
      {"geometry", 1},
      {"width", logical.width()},
      {"height", logical.height()},
      {"pixelWidth", pixels.width()},
      {"pixelHeight", pixels.height()},
      {"windowDrag", 1},
      {"title", "Isolated ordinary drag surface"},
      {"codec", "h264"}
  };
  if (retina)
    fixture::addMacControls(metadata);
  auto surface = split ? Viewer::prepareDragSurface(-1) : std::make_unique<Viewer>(1, 1, metadata);
  Viewer &viewer = *surface;
  const auto report = [&](QJsonObject event) {
    output.write(QJsonDocument(event).toJson(QJsonDocument::Compact) + '\n');
    output.flush();
  };
  QString stage = "prepared", reported;
  std::uint64_t previousPaint = 0;
  viewer.onSend = [&](MessageType type, const QJsonObject &message, std::uint64_t, std::uint64_t) {
    if (type == MessageType::Input && message.value("kind") == QLatin1String("focus")) {
      const auto request = static_cast<std::uint64_t>(message.value("request").toInteger());
      QTimer::singleShot(0, &viewer, [&, request] { viewer.focusAcknowledged(1, request); });
    }
    if (type == MessageType::Resize && stage == "maximized" && viewer.isMaximized()) {
      report(
          {{"stage", stage},
           {"width", message["width"]},
           {"height", message["height"]},
           {"frameless", viewer.windowFlags().testFlag(Qt::FramelessWindowHint)},
           {"topMargin", viewer.windowHandle()->frameMargins().top()},
           {"paint", QString::number(viewer.framePaintSerial())}}
      );
      reported = stage;
    }
    return true;
  };
  viewer.onError = [&](const QString &error) {
    report({{"error", error}});
    app.exit(1);
  };
  QTimer poll;
  QObject::connect(&poll, &QTimer::timeout, &viewer, [&] {
    QFile commands(commandPath);
    if (commands.open(QIODevice::ReadOnly) && commands.size() <= 64) {
      const auto command = commands.readAll().trimmed();
      if (command == "bottom" && stage == "prepared") {
        stage = "bottom";
        previousPaint = viewer.framePaintSerial();
        viewer.update();
      } else if (command == "commit" && stage == "bottom") {
        stage = "committed";
        previousPaint = viewer.framePaintSerial();
        viewer.committed();
        viewer.update();
      } else if (command == "maximize" && stage == "committed" && wide) {
        stage = "maximized";
        viewer.showMaximized();
      } else if (command == "stop") {
        app.quit();
        return;
      }
    }
    if (stage == "maximized" || reported == stage || viewer.framePaintSerial() <= previousPaint ||
        !viewer.windowHandle())
      return;
    if (const auto target = viewer.waylandDragTarget()) {
      const auto paint = WindowDragPreviewController::Paint::fromWindow(
          *viewer.windowHandle(), target->windowAssociation, target->geometry, viewer.framePaintSerial(),
          target->surfaceIncarnation
      );
      if (paint.workAreas.size() != 1)
        return;
      const auto area = paint.workAreas.front();
      const auto origin = paint.origin(
          {WindowDragPreviewCommand::Kind::Move, 1, 2, target->geometry, area.center().x(), area.bottom(), 0.5,
           11.0 / logical.height()}
      );
      if (!origin) {
        report({{"error", "No valid bottom-edge placement"}});
        app.exit(1);
        return;
      }
      report(
          {{"stage", stage},
           {"frameless", viewer.windowFlags().testFlag(Qt::FramelessWindowHint)},
           {"topMargin", viewer.windowHandle()->frameMargins().top()},
           {"scale", viewer.devicePixelRatioF()},
           {"pixels", QJsonArray{pixels.width(), pixels.height()}},
           {"logical", QJsonArray{logical.width(), logical.height()}},
           {"qtClient", QJsonArray{viewer.width(), viewer.height()}},
           {"client", QJsonArray{paint.client.width(), paint.client.height()}},
           {"screenWidth", area.width()},
           {"bottomX", origin->x()},
           {"bottomY", origin->y()},
           {"screenBottom", area.bottom()},
           {"association", target->windowAssociation},
           {"surface", QString::number(target->surfaceIncarnation)},
           {"resource", QString::number(target->nativeSurface)},
           {"paint", QString::number(viewer.framePaintSerial())}}
      );
      reported = stage;
    }
  });
  poll.start(10);
  QTimer::singleShot(15000, &app, [&] {
    report({{"error", "fixture deadline"}});
    app.exit(1);
  });
  if (split) {
    // Start with the same unbound, input-transparent surface as an
    // approaching Mac window. Bind only after the compositor mapped it.
    metadata.insert("splitDrag", true);
    QTimer::singleShot(250, &viewer, [&] {
      if (!viewer.isVisible() || !viewer.windowHandle() || !viewer.windowHandle()->isExposed() ||
          !viewer.windowFlags().testFlag(Qt::WindowTransparentForInput) || !viewer.bindDragSurface(1, 1, metadata)) {
        report({{"error", "Did not bind the mapped blank drag surface"}});
        app.exit(1);
        return;
      }
      viewer.setDragSlice(0, QPointF(0.5, 11.0 / logical.height()), false);
      viewer.receiveFrame(bytes, 1);
    });
  } else {
    viewer.show();
    viewer.receiveFrame(bytes, 1);
  }
  return app.exec();
}
