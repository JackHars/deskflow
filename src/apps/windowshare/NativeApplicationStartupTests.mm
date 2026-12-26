/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "MacWindowFrame.h"
#include "NativeApplicationStartup.h"
#include <AppKit/AppKit.h>
#include <QApplication>
#include <QImage>
#include <QTimer>
#include <cstdio>
#include <stdexcept>

namespace {
void check(bool value, const char *message)
{
  if (!value)
    throw std::runtime_error(message);
}
void checkNativeButtons()
{
  using namespace deskflow::windowshare;
  const auto windows = NSApp.windows.count;
  native::WindowButtonRenderer renderer;
  renderer.prepare();
  for (int enabled : {7, 1}) {
    const MacWindowFrame frame{{QRect(18, 18, 16, 16), QRect(41, 18, 16, 16), QRect(64, 18, 16, 16)}, enabled, 16, {}};
    const auto raw = renderer.render(frame);
    if (enabled == 7) {
      renderer.prepare();
      check(raw.constData() == renderer.render(frame).constData(), "The drag rendered its standard buttons again");
    }
    const auto size = frame.imageSize();
    check(raw.size() == size.width() * size.height() * 4, "AppKit did not render its control sheet");
    const QImage image(
        reinterpret_cast<const uchar *>(raw.constData()), size.width(), size.height(), size.width() * 4,
        QImage::Format_RGBA8888_Premultiplied
    );
    for (int i = 0; i < MacWindowFrame::Count; ++i) {
      const QPoint origin(i * frame.buttonPixels(), 0);
      const auto center = origin + QPoint(16, 16);
      const auto normal = image.pixelColor(center);
      const auto alternate = image.pixelColor(center + QPoint(0, 32));
      check(
          image.pixelColor(origin).alpha() < 64 && normal.alpha() > 0 && alternate.alpha() > 0 &&
              image.pixelColor(origin + QPoint(0, 32)).alpha() < 64,
          "AppKit control lost its transparent margins or visible center"
      );
      if (enabled & (1 << i))
        check(
            normal.alpha() >= 160 && alternate.alpha() >= 160 && normal.saturation() > 55 &&
                normal.value() > alternate.value(),
            "Missing native control color or pressed state"
        );
      else
        check(
            normal.saturation() < 35 && alternate.saturation() < 35 && normal != alternate,
            "Missing disabled light and dark variants"
        );
    }
  }
  check(NSApp.windows.count == windows, "Rendering standard window controls created an AppKit window");
}
} // namespace

// No window, capture, permission request, network or input injection. Use the
// real Cocoa dispatcher: an offscreen fixture cannot observe AppKit launch.
int main(int argc, char **argv)
{
  @autoreleasepool {
    unsigned launches = 0;
    auto *const launchCount = &launches;
    auto *center = NSNotificationCenter.defaultCenter;
    id observer = [center addObserverForName:NSApplicationDidFinishLaunchingNotification
                                      object:nil
                                       queue:nil
                                  usingBlock:^(NSNotification *) {
                                    ++*launchCount;
                                  }];
    int result = 1;
    try {
      QApplication application(argc, argv);
      application.setQuitOnLastWindowClosed(false);
      check(QGuiApplication::platformName() == QStringLiteral("cocoa"), "Native startup requires Cocoa");
      deskflow::windowshare::initializeNativeApplication();
      check(launches == 1, "Native session construction would precede AppKit launch completion");
      check(application.topLevelWidgets().empty(), "Startup unexpectedly opened a window");
      deskflow::windowshare::initializeNativeApplication();
      check(launches == 1, "Initializing again repeated AppKit launch");

      checkNativeButtons();
      bool entered = false, launchedBeforeWork = false;
      QTimer::singleShot(0, &application, [&] {
        entered = true;
        launchedBeforeWork = launches == 1;
        application.quit();
      });
      check(application.exec() == 0 && entered && launchedBeforeWork, "Session work preceded AppKit initialization");
      check(launches == 1, "Entering the production event loop repeated AppKit launch");
      std::puts("Native application initialization precedes session work and occurs once");
      result = 0;
    } catch (const std::exception &error) {
      std::fprintf(stderr, "Native application startup: %s\n", error.what());
    }
    [center removeObserver:observer];
    return result;
  }
}
