/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "WindowDragDiagnostics.h"
#include "WindowDragSplit.h"
#include "platform/OSXBackgroundCursor.h"
#import <AppKit/AppKit.h>
#include <QDeadlineTimer>
#include <QElapsedTimer>
#include <QObject>
#include <QTimer>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <memory>
#include <mutex>
#include <optional>

namespace deskflow::windowshare::native {

// The capture queue hands off one immutable image. Movement changes only a
// layer transform, without redrawing an entire Retina window on the CPU.
class DragWindowPixels
{
public:
  void update(CVPixelBufferRef window)
  {
    CGImageRef image = nullptr;
    if (!window || VTCreateCGImageFromCVPixelBuffer(window, nullptr, &image) != noErr || !image)
      return;
    std::lock_guard lock(m_mutex);
    m_image = (__bridge_transfer id)image;
  }
  id read()
  {
    std::lock_guard lock(m_mutex);
    return m_image;
  }

private:
  std::mutex m_mutex;
  id m_image = nil;
};

// Only created on the main thread. A scoped hide count is balanced even
// if the preview is cancelled, fails, or loses its owner during startup.
class DragCursor final : public QObject
{
public:
  explicit DragCursor(QObject *parent = nullptr) : QObject(parent)
  {
    m_hidden = allowBackgroundCursor() && CGDisplayHideCursor(kCGDirectMainDisplay) == kCGErrorSuccess;
  }
  ~DragCursor() override
  {
    if (m_hidden)
      CGDisplayShowCursor(kCGDirectMainDisplay);
  }

private:
  bool m_hidden = false;
};

// Only the passive image may move through the menu strip. Keep the
// source and background inside the work area, and leave displays with
// a camera housing, an auto-hidden bar or a different inset alone.
inline int dragMenuInset(NSScreen *screen)
{
  if (@available(macOS 12.0, *)) {
    if (!screen || screen.safeAreaInsets.top > 0)
      return 0;
    const auto inset = NSMaxY(screen.frame) - NSMaxY(screen.visibleFrame);
    if (inset >= 1 && inset <= 64)
      return qRound(inset);
  }
  return 0;
}

inline SCRunningApplication *dragPanelProcess(SCShareableContent *content)
{
  for (SCRunningApplication *app in content.applications)
    if (app.processID == getpid())
      return app;
  return nil;
}

class NativeDragSlice final : public QObject
{
  // A separate, one-way local sink. Neither the encoder nor the network
  // receives a reference to the background. The weak callback cannot keep
  // a cancelled drag alive.
  struct Underlay
  {
    std::mutex mutex;
    id image = nil;
    id read()
    {
      std::lock_guard lock(mutex);
      return image;
    }
  };

public:
  NativeDragSlice(SCWindow *window, SCDisplay *output, QRect area, const QRect &frame, QRect tail = {})
      : m_source(window.windowID),
        m_display(output.displayID),
        m_area(area),
        m_frame(frame.translated(-area.topLeft()))
  {
    m_timer.setTimerType(Qt::PreciseTimer);
    m_timer.setInterval(8);
    connect(&m_timer, &QTimer::timeout, this, [this] { tick(); });
    if (tail.isValid()) {
      if (!area.contains(tail) || area.width() != tail.width() || area.bottom() != tail.bottom()) {
        dismiss();
        return;
      }
      m_headRows = tail.y() - area.y();
    }
    readBehind(window, output, tail.isValid() ? tail : area, area.height(), m_underlay);
  }
  bool sealed() const
  {
    return m_underlay && (!m_headRows || m_head);
  }
  void seal(SCWindow *window, SCDisplay *output, SCRunningApplication *host)
  {
    if (!m_underlay || sealed() || window.windowID != m_source || output.displayID != m_display)
      return;
    m_head = std::make_shared<Underlay>();
    // The upper tile can complete after the moving layer is already
    // visible. Exclude our own process too, or the local patch can
    // contain a frozen strip of the very preview it is backing.
    m_excludesPanel = host && host.processID == getpid() && window.owningApplication &&
                      window.owningApplication.processID != host.processID;
    windowDragDiagnostic("drag.patch", m_excludesPanel ? "isolated" : "serial", "Protect the upper background tile");
    readBehind(
        window, output, QRect(m_area.topLeft(), QSize(m_area.width(), m_headRows)), m_area.height(), m_head,
        m_excludesPanel ? host : nil
    );
  }

private:
  static void readBehind(
      SCWindow *window, SCDisplay *output, QRect area, int totalRows, std::weak_ptr<Underlay> weak,
      SCRunningApplication *host = nil
  )
  {
    if (@available(macOS 14.0, *)) {
      // Every tile lies behind the live window and its shadow. Exclude
      // the source itself and never send either tile to the encoder.
      const auto bounds = output.frame;
      const auto crop = CGRectMake(area.x() - bounds.origin.x, area.y() - bounds.origin.y, area.width(), area.height());
      if (!CGRectContainsRect(CGRectMake(0, 0, bounds.size.width, bounds.size.height), crop))
        return;
      // Even scheduling a ScreenCaptureKit still can block on WindowServer.
      // Use immutable crop coordinates and a weak, drag-scoped sink. Never
      // queue input or wait for this callback on the AppKit owner thread.
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
          if (weak.expired() || !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
            return;
          // In an excluding-applications filter, exceptions owned by
          // another application are excluded. Other windows of that
          // application remain part of the actual local background.
          auto filter = host ? [[SCContentFilter alloc] initWithDisplay:output
                                                  excludingApplications:@[ host ]
                                                       exceptingWindows:@[ window ]]
                             : [[SCContentFilter alloc] initWithDisplay:output excludingWindows:@[ window ]];
          auto config = [[SCStreamConfiguration alloc] init];
          config.showsCursor = NO;
          config.capturesAudio = NO;
          config.sourceRect = crop;
          const double scale = std::clamp(double(filter.pointPixelScale), 1., 2.);
          config.width = qRound(crop.size.width * scale);
          config.height = qRound(crop.size.height * scale);
          if (config.width * qRound(totalRows * scale) > 16800000 || weak.expired() ||
              !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
            return;
          [SCScreenshotManager
              captureImageWithFilter:filter
                       configuration:config
                   completionHandler:^(CGImageRef image, NSError *failure) {
                     if (failure || !image || weak.expired() || CGImageGetWidth(image) != config.width ||
                         CGImageGetHeight(image) != config.height)
                       return;
                     if (auto state = weak.lock()) {
                       {
                         std::lock_guard lock(state->mutex);
                         state->image = (__bridge id)image;
                       }
                       windowDragDiagnostic("drag.patch", "ready", "Local background region is ready");
                     }
                   }];
        }
      });
    }
  }

public:
  ~NativeDragSlice() override
  {
    dismiss();
  }
  bool matches(SCWindow *source, SCDisplay *display, QRect area, QRect frame) const
  {
    return m_underlay && source.windowID == m_source && display.displayID == m_display && area == m_area &&
           m_frame == frame.translated(-area.topLeft());
  }
  bool atFrame(const QRect &current, CGDirectDisplayID display) const
  {
    return m_display == display && current == m_frame.translated(m_area.topLeft());
  }
  void preparePanel()
  {
    if (!m_underlay || m_panel)
      return;
    // Cocoa uses a bottom-left origin. Convert using the matching display
    // so a negative desktop origin or separate scale cannot widen the crop.
    NSScreen *screen = nil;
    for (NSScreen *candidate in NSScreen.screens)
      if ([candidate.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == m_display) {
        screen = candidate;
        break;
      }
    if (!screen)
      return dismiss();
    const auto bounds = CGDisplayBounds(m_display);
    const auto native = screen.frame;
    const int inset = dragMenuInset(screen);
    if (m_area.y() == qRound(bounds.origin.y) + inset)
      m_menu = inset;
    // Only the transparent presentation surface needs room to travel.
    // The local background stays tightly cropped and stationary.
    const auto left = std::max(double(bounds.origin.x), double(m_area.left()) - m_frame.width());
    const auto right = std::min(CGRectGetMaxX(bounds), double(m_area.right()) + 1 + m_frame.width());
    m_patchX = qRound(m_area.left() - left);
    const auto frame = NSMakeRect(
        native.origin.x + left - bounds.origin.x, NSMaxY(native) - (m_area.bottom() + 1 - bounds.origin.y),
        right - left, m_area.height() + m_menu
    );
    if (!NSContainsRect(native, frame))
      return dismiss();
    m_panel = [[NSPanel alloc] initWithContentRect:frame
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    m_panel.releasedWhenClosed = NO;
    m_panel.opaque = NO;
    m_panel.backgroundColor = NSColor.clearColor;
    m_panel.ignoresMouseEvents = YES;
    m_panel.hidesOnDeactivate = NO;
    m_panel.hasShadow = NO;
    m_panel.animationBehavior = NSWindowAnimationBehaviorNone;
    m_panel.collectionBehavior = NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle;
    m_panel.level = m_menu ? NSMainMenuWindowLevel + 1 : NSFloatingWindowLevel;
    m_panel.contentView.wantsLayer = YES;
    auto root = m_panel.contentView.layer;
    root.masksToBounds = YES;
    m_background = [CALayer layer];
    const int lower = m_area.height() - m_headRows;
    m_background.frame = CGRectMake(m_patchX, root.geometryFlipped ? m_menu + m_headRows : 0, m_area.width(), lower);
    if (m_headRows) {
      m_upper = [CALayer layer];
      m_upper.frame = CGRectMake(m_patchX, root.geometryFlipped ? m_menu : lower, m_area.width(), m_headRows);
      m_upper.contentsScale = screen.backingScaleFactor;
      [root addSublayer:m_upper];
    }
    m_window = [CALayer layer];
    m_window.masksToBounds = YES;
    m_window.cornerRadius = 12;
    m_window.contentsScale = m_background.contentsScale = screen.backingScaleFactor;
    [root addSublayer:m_background];
    [root addSublayer:m_window];
    if (!root || !NSEqualRects(frame, m_panel.frame))
      return dismiss();
    windowDragDiagnostic("drag.layer", "prepared", "Prepared a passive Mac layer");
  }
  std::weak_ptr<DragWindowPixels> windowPixels() const
  {
    return m_pixels;
  }
  // Follow only the last few points of a real upward titlebar drag.
  // This is a short-lived local presentation. The normal physical edge
  // and a fresh identity check are still required to publish any image.
  void followPin(QPoint grip)
  {
    if (!m_menu || !sealed() || m_timer.isActive() || !m_frame.translated(m_area.topLeft()).contains(grip))
      return;
    m_pin = grip;
    m_expiry = QDeadlineTimer(240);
    m_clock.start();
    m_timer.start();
    tick();
  }
  // The verified physical edge already fixes the grip. Keep the native
  // pointer until the peer confirms a decoded frame; this local shift
  // neither publishes video nor establishes readiness.
  void alignGrip(int pixels)
  {
    if (pixels < 0 || pixels >= m_frame.height() || !sealed() || m_joined)
      return;
    m_pin.reset();
    m_target = double(m_menu + pixels) / m_frame.height();
    m_expiry = QDeadlineTimer(350);
    m_clock.start();
    m_timer.start();
    tick();
  }
  void present(double visible, bool dropping, double lateral)
  {
    if (!sealed() || !(visible >= 0 && visible <= 1) || !(lateral >= -1 && lateral <= 1))
      return;
    m_pin.reset();
    m_joined = true;
    m_target = double(m_menu) / m_frame.height() + 1 - visible;
    m_targetX = qRound(lateral * m_frame.width());
    m_expiry = QDeadlineTimer(dropping ? 1500 : 350);
    if (!m_timer.isActive()) {
      m_clock.start();
      m_timer.start();
    }
    tick();
  }
  void dismiss()
  {
    m_timer.stop();
    [m_panel orderOut:nil];
    m_cursor.reset();
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    m_background.contents = nil;
    m_upper.contents = nil;
    m_window.contents = nil;
    [m_upper removeFromSuperlayer];
    m_upper = nil;
    [m_background removeFromSuperlayer];
    [m_window removeFromSuperlayer];
    [CATransaction commit];
    m_background = nil;
    m_window = nil;
    [m_panel close];
    m_panel = nil;
    m_head.reset();
    m_underlay.reset();
    m_pixels.reset();
  }

private:
  void tick()
  {
    if (m_expiry.hasExpired() || !m_underlay)
      return dismiss();
    if (!m_panel || !sealed())
      return;
    if (!m_joined && !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
      return dismiss();
    if (m_pin) {
      CGEventRef event = CGEventCreate(nullptr);
      if (!event)
        return dismiss();
      const auto p = CGEventGetLocation(event);
      CFRelease(event);
      if (std::abs(p.x - m_pin->x()) > 2 || p.y < m_area.y() - m_menu || p.y > m_pin->y() + 2)
        return dismiss();
      const int motion = std::max(0, m_pin->y() - qRound(p.y));
      if (!motion && !m_panel.visible)
        return;
      m_target = double(motion) / m_frame.height();
    }
    id background = m_background.contents;
    if (!background)
      background = m_underlay->read();
    if (!background)
      return;
    id head = m_upper.contents;
    if (m_head && !head)
      head = m_head->read();
    // Until the upper tile is ready, the selected image must completely
    // cover those rows. Never expose a second copy on a lateral pull.
    // When the catalog lacks our own process, wait for the read to
    // finish before showing anything that it could capture.
    if (m_head && !head &&
        (!m_excludesPanel || m_targetX || qRound(m_target * m_frame.height()) + m_headRows + 16 >= m_frame.height()))
      return;
    id image = m_pixels->read();
    if (!image)
      return;
    const auto before = m_offset;
    const auto elapsed = m_clock.nsecsElapsed() / 1e9;
    m_clock.restart();
    m_offset = std::abs(m_target - m_offset) < .04 ? m_target : WindowDragSplit::advance(m_offset, m_target, elapsed);
    if (m_joined && m_panel.visible && !m_cursor)
      m_cursor = std::make_unique<DragCursor>();
    if (before == m_offset && m_targetX == m_offsetX && image == m_window.contents && head == m_upper.contents &&
        m_panel.visible)
      return;
    // Explicit layout at the latest sample. An implicit 250ms animation on
    // every update would leave the title bar chasing the physical pointer.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    m_background.contents = background;
    m_upper.contents = head;
    m_window.contents = image;
    const auto top = m_frame.top() - qRound(m_offset * m_frame.height());
    const auto y = m_panel.contentView.layer.geometryFlipped ? top + m_menu : m_area.height() - top - m_frame.height();
    m_offsetX = m_targetX;
    m_window.frame = CGRectMake(m_patchX + m_frame.x() + m_offsetX, y, m_frame.width(), m_frame.height());
    [CATransaction commit];
    if (!m_panel.visible) {
      [m_panel orderFrontRegardless];
      if (!m_panel.visible || !m_panel.ignoresMouseEvents || m_panel.keyWindow ||
          (m_menu && m_panel.level != NSMainMenuWindowLevel + 1))
        return dismiss();
      if (m_joined)
        m_cursor = std::make_unique<DragCursor>();
      windowDragDiagnostic("drag.slice", "visible", "Showing the local portion of the selected window");
    }
  }

  CGWindowID m_source;
  CGDirectDisplayID m_display;
  QRect m_area, m_frame;
  QTimer m_timer;
  QDeadlineTimer m_expiry;
  QElapsedTimer m_clock;
  std::shared_ptr<Underlay> m_underlay = std::make_shared<Underlay>();
  std::shared_ptr<DragWindowPixels> m_pixels = std::make_shared<DragWindowPixels>();
  std::unique_ptr<DragCursor> m_cursor;
  NSPanel *m_panel = nil;
  std::shared_ptr<Underlay> m_head;
  std::optional<QPoint> m_pin;
  int m_headRows = 0, m_menu = 0;
  bool m_joined = false, m_excludesPanel = false;
  CALayer *m_background = nil, *m_upper = nil, *m_window = nil;
  double m_target = 0, m_offset = 0;
  int m_patchX = 0, m_targetX = 0, m_offsetX = 0;
};
} // namespace deskflow::windowshare::native
