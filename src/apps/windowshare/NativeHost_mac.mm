/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "AsyncNativeInspection.h"
#include "CaptureRate.h"
#include "HoldingDisplay.h"
#include "LifecycleDiagnostics.h"
#include "MacWindowFrame.h"
#include "NativeAssociatedWindow.h"
#include "NativeAttributeBatch_mac.h"
#include "NativeCaptureTiming.h"
#include "NativeDragPreflight.h"
#include "NativeDragSlice_mac.h"
#include "NativeHost.h"
#include "NativeHostLifecycle.h"
#include "NativeInputScheduling_mac.h"
#include "NativeInputWatchdog.h"
#include "NativeKeyboardAdmission.h"
#include "NativeOriginalInputState.h"
#include "NativePlacementNotifications_mac.h"
#include "NativePlacementVerification.h"
#include "NativeSharingActivity_mac.h"
#include "NativeSourceTransaction.h"
#include "NativeSurfaceInventory.h"
#include "NativeTitlebarGeometry.h"
#include "NativeTitlebarObservation.h"
#include "NativeVideoEncoder_mac.h"
#include "NativeWindowIdentity_mac.h"
#include "NativeWindowState_mac.h"
#include "WindowDragDiagnostics.h"
#include "WindowFamily.h"
#include "platform/OriginalInput_mac.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QImage>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMetaObject>
#include <QPointF>
#include <QPointer>
#include <QRandomGenerator>
#include <QSaveFile>
#include <QThread>
#include <QTimer>
#include <Qt>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <deque>
#include <dlfcn.h>
#include <fcntl.h>
#include <future>
#include <libproc.h>
#include <map>
#include <mutex>
#include <optional>
#include <sys/proc_info.h>
#include <unistd.h>

namespace deskflow::windowshare::native {
constexpr int maxSessions = 16;
constexpr int maxEncodedDimension = CaptureSettings::maxDimension;
constexpr qint64 maxJournalBytes = 1024 * 1024;
constexpr qint64 prepareTimeoutMs = 15000;
constexpr qint64 frameTimeoutMs = 30000;
constexpr std::uint64_t maxJsonInteger = (1ULL << 53) - 1;

QJsonObject diagnosticRect(Rect frame)
{
  return {{"x", frame.x}, {"y", frame.y}, {"width", frame.width}, {"height", frame.height}};
}

// Experimental targeted pointer delivery needs this private CoreGraphics SPI.
// It is also used by Apple's WebKit test runner (CoreGraphicsTestSPI.h). The
// public global-location setter clears window-local coordinates; the public
// window-under-pointer fields alone do not bind AppKit's destination window.
// Resolve only from the system framework and keep it loaded for these pointers.
// No global-post/cursor-warp fallback is permitted when this API is absent.
struct WindowLocationApi
{
  using Get = CGPoint (*)(CGEventRef);
  using Set = void (*)(CGEventRef, CGPoint);
  Get get = nullptr;
  Set set = nullptr;
};
const WindowLocationApi &windowLocationApi()
{
  static const auto api = [] {
    WindowLocationApi result;
    const auto framework =
        dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL);
    if (framework) {
      result.get = reinterpret_cast<WindowLocationApi::Get>(dlsym(framework, "CGEventGetWindowLocation"));
      result.set = reinterpret_cast<WindowLocationApi::Set>(dlsym(framework, "CGEventSetWindowLocation"));
    }
    return result;
  }();
  return api;
}
bool targetedPointerAvailable()
{
  const auto &api = windowLocationApi();
  return api.get && api.set;
}
CGEventRef targetedPointerEvent(
    CGEventSourceRef eventSource, CGWindowID window, Rect frame, Point point, CGEventType type, std::uint32_t button,
    CGEventFlags modifiers, std::int64_t eventNumber, int clicks
)
{
  const auto &location = windowLocationApi();
  const auto global = CGPointMake(frame.x + point.x, frame.y + point.y);
  const auto local = CGPointMake(point.x, point.y);
  const bool mouseType = type == kCGEventMouseMoved || type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp ||
                         type == kCGEventRightMouseDown || type == kCGEventRightMouseUp ||
                         type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp ||
                         type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged ||
                         type == kCGEventOtherMouseDragged || type == kCGEventScrollWheel;
  if (!location.get || !location.set || !eventSource ||
      CGEventSourceGetSourceStateID(eventSource) == kCGEventSourceStateCombinedSessionState ||
      CGEventSourceGetSourceStateID(eventSource) == kCGEventSourceStateHIDSystemState || !window || !frame.valid() ||
      !std::isfinite(point.x) || !std::isfinite(point.y) || point.x < 0 || point.y < 0 || point.x >= frame.width ||
      point.y >= frame.height || !std::isfinite(global.x) || !std::isfinite(global.y) || !mouseType || button > 31 ||
      eventNumber < 0 || clicks < 0)
    return nullptr;
  const auto nativeType = type == kCGEventLeftMouseDown       ? NSEventTypeLeftMouseDown
                          : type == kCGEventLeftMouseUp       ? NSEventTypeLeftMouseUp
                          : type == kCGEventRightMouseDown    ? NSEventTypeRightMouseDown
                          : type == kCGEventRightMouseUp      ? NSEventTypeRightMouseUp
                          : type == kCGEventOtherMouseDown    ? NSEventTypeOtherMouseDown
                          : type == kCGEventOtherMouseUp      ? NSEventTypeOtherMouseUp
                          : type == kCGEventLeftMouseDragged  ? NSEventTypeLeftMouseDragged
                          : type == kCGEventRightMouseDragged ? NSEventTypeRightMouseDragged
                          : type == kCGEventOtherMouseDragged ? NSEventTypeOtherMouseDragged
                                                              : NSEventTypeMouseMoved;
  NSEvent *native = [NSEvent mouseEventWithType:nativeType
                                       location:NSMakePoint(point.x, frame.height - point.y)
                                  modifierFlags:NSEventModifierFlags(modifiers)
                                      timestamp:NSProcessInfo.processInfo.systemUptime
                                   windowNumber:window
                                        context:nil
                                    eventNumber:eventNumber
                                     clickCount:clicks
                                       pressure:(type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown ||
                                                 type == kCGEventOtherMouseDown)
                                                    ? 1.0f
                                                    : 0.0f];
  if (!native.CGEvent)
    return nullptr;
  auto event = CGEventCreateCopy(native.CGEvent);
  if (!event)
    return nullptr;
  CGEventSetSource(event, eventSource);
  CGEventSetType(event, type);
  CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, button);
  CGEventSetIntegerValueField(event, kCGEventSourceUserData, syntheticEventTag);
  CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, window);
  CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window);
  // Setting the global location clears the separate window-local annotation.
  // Restore that annotation last, in top-left window coordinates.
  CGEventSetLocation(event, global);
  location.set(event, local);
  if (!CGPointEqualToPoint(CGEventGetLocation(event), global) || !CGPointEqualToPoint(location.get(event), local) ||
      [NSEvent eventWithCGEvent:event].windowNumber != window) {
    CFRelease(event);
    return nullptr;
  }
  return event;
}

// Add an AppKit window annotation to a factory-verified original event.
// Pointer delivery also needs the separate window-local addressing above.
// A key event's windowNumber alone does not override AppKit's key-window
// dispatch; keyboard delivery and cleanup must independently verify focus.
// Every retained field is copied without Qt key translation or delta scaling.
// This function only constructs events, never posts.
CGWindowID annotatedInputWindow(CGEventRef event)
{
  return event ? static_cast<CGWindowID>([NSEvent eventWithCGEvent:event].windowNumber) : 0;
}
CGEventRef targetedOriginalInputEvent(
    CGEventRef original, CGEventSourceRef source, CGWindowID window, Rect frame, Point point,
    std::int64_t eventNumber = 0, int clicks = 0
)
{
  if (!original || !source || !window || !frame.valid() || !std::isfinite(point.x) || !std::isfinite(point.y) ||
      point.x < 0 || point.y < 0 || point.x >= frame.width || point.y >= frame.height)
    return nullptr;
  const auto state = CGEventSourceGetSourceStateID(source);
  if (state == kCGEventSourceStateCombinedSessionState || state == kCGEventSourceStateHIDSystemState ||
      CGEventGetIntegerValueField(original, kCGEventSourceStateID) != state ||
      CGEventGetIntegerValueField(original, kCGEventSourceUserData) != syntheticEventTag)
    return nullptr;
  const auto type = CGEventGetType(original);
  if (type == kCGEventKeyDown || type == kCGEventKeyUp || type == kCGEventFlagsChanged) {
    // Preserve the factory's Unicode payload as well as its physical key
    // fields. Empty template strings must not change the default layout result.
    std::array<UniChar, 64> characters{}, readback{};
    UniCharCount length = 0;
    CGEventKeyboardGetUnicodeString(original, 0, &length, nullptr);
    if (length > characters.size())
      return nullptr;
    CGEventKeyboardGetUnicodeString(original, characters.size(), &length, characters.data());
    NSEvent *native = [NSEvent keyEventWithType:(type == kCGEventKeyUp ? NSEventTypeKeyUp : NSEventTypeKeyDown)
                                       location:NSMakePoint(point.x, frame.height - point.y)
                                  modifierFlags:NSEventModifierFlags(CGEventGetFlags(original))
                                      timestamp:NSProcessInfo.processInfo.systemUptime
                                   windowNumber:window
                                        context:nil
                                     characters:@""
                    charactersIgnoringModifiers:@""
                                      isARepeat:CGEventGetIntegerValueField(original, kCGKeyboardEventAutorepeat) != 0
                                        keyCode:CGEventGetIntegerValueField(original, kCGKeyboardEventKeycode)];
    if (!native.CGEvent)
      return nullptr;
    auto event = CGEventCreateCopy(native.CGEvent);
    if (!event)
      return nullptr;
    CGEventSetSource(event, source);
    CGEventSetType(event, type);
    bool exact = true;
    for (const auto field : {kCGKeyboardEventKeycode, kCGKeyboardEventKeyboardType, kCGKeyboardEventAutorepeat}) {
      const auto value = CGEventGetIntegerValueField(original, field);
      CGEventSetIntegerValueField(event, field, value);
      exact = exact && CGEventGetIntegerValueField(event, field) == value;
    }
    CGEventKeyboardSetUnicodeString(event, length, characters.data());
    UniCharCount readLength = 0;
    CGEventKeyboardGetUnicodeString(event, readback.size(), &readLength, readback.data());
    CGEventSetFlags(event, CGEventGetFlags(original));
    CGEventSetTimestamp(event, CGEventGetTimestamp(original));
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, syntheticEventTag);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, window);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window);
    if (!exact || readLength != length ||
        !std::equal(characters.begin(), characters.begin() + length, readback.begin()) ||
        CGEventGetType(event) != type || CGEventGetFlags(event) != CGEventGetFlags(original) ||
        CGEventGetTimestamp(event) != CGEventGetTimestamp(original) ||
        CGEventGetIntegerValueField(event, kCGEventSourceStateID) != state || annotatedInputWindow(event) != window) {
      CFRelease(event);
      return nullptr;
    }
    return event;
  }
  const auto button =
      type == kCGEventScrollWheel ? 0 : CGEventGetIntegerValueField(original, kCGMouseEventButtonNumber);
  auto event =
      targetedPointerEvent(source, window, frame, point, type, button, CGEventGetFlags(original), eventNumber, clicks);
  if (!event)
    return nullptr;
  const auto copyField = [&](CGEventField field) {
    const auto value = CGEventGetIntegerValueField(original, field);
    CGEventSetIntegerValueField(event, field, value);
    return CGEventGetIntegerValueField(event, field) == value;
  };
  bool exact = true;
  if (type == kCGEventScrollWheel) {
    for (const auto field :
         {kCGScrollWheelEventDeltaAxis1, kCGScrollWheelEventDeltaAxis2, kCGScrollWheelEventDeltaAxis3,
          kCGScrollWheelEventPointDeltaAxis1, kCGScrollWheelEventPointDeltaAxis2, kCGScrollWheelEventPointDeltaAxis3,
          kCGScrollWheelEventFixedPtDeltaAxis1, kCGScrollWheelEventFixedPtDeltaAxis2,
          kCGScrollWheelEventFixedPtDeltaAxis3, kCGScrollWheelEventIsContinuous, kCGScrollWheelEventScrollPhase,
          kCGScrollWheelEventMomentumPhase})
      exact = copyField(field) && exact;
  } else {
    for (const auto field : {kCGMouseEventButtonNumber, kCGMouseEventDeltaX, kCGMouseEventDeltaY, kCGMouseEventSubtype})
      exact = copyField(field) && exact;
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp || type == kCGEventRightMouseDown ||
        type == kCGEventRightMouseUp || type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp)
      exact = copyField(kCGMouseEventClickState) && exact;
  }
  CGEventSetFlags(event, CGEventGetFlags(original));
  CGEventSetTimestamp(event, CGEventGetTimestamp(original));
  if (!exact || CGEventGetFlags(event) != CGEventGetFlags(original) ||
      CGEventGetTimestamp(event) != CGEventGetTimestamp(original)) {
    CFRelease(event);
    return nullptr;
  }
  return event;
}

QString string(NSString *value)
{
  return value ? QString::fromUtf8(value.UTF8String) : QString();
}
NSString *string(const QString &value)
{
  return [NSString stringWithUTF8String:value.toUtf8().constData()];
}
Rect rect(CGRect value)
{
  return {value.origin.x, value.origin.y, value.size.width, value.size.height};
}
CGRect rect(Rect value)
{
  return CGRectMake(value.x, value.y, value.width, value.height);
}
QJsonObject json(Rect value)
{
  return {{"x", value.x}, {"y", value.y}, {"width", value.width}, {"height", value.height}};
}
Rect rect(const QJsonObject &value)
{
  return {
      value.value("x").toDouble(NAN), value.value("y").toDouble(NAN), value.value("width").toDouble(NAN),
      value.value("height").toDouble(NAN)
  };
}
std::optional<std::uint64_t> integer(const QJsonValue &value, std::uint64_t maximum = maxJsonInteger)
{
  if (!value.isDouble())
    return std::nullopt;
  const auto number = value.toDouble();
  if (!std::isfinite(number) || number < 0 || number > double(maximum) || std::floor(number) != number)
    return std::nullopt;
  return static_cast<std::uint64_t>(number);
}

// This filesystem-only primitive also lets recovery tests exercise rejection
// without constructing, capturing, or moving a native window.
bool persistJournal(const QString &path, const QJsonArray &records, QString *diagnostic)
{
  const auto fail = [diagnostic](QString message) {
    if (diagnostic)
      *diagnostic = std::move(message);
    return false;
  };
  const auto bytes = QJsonDocument(QJsonObject{{"version", 1}, {"windows", records}}).toJson(QJsonDocument::Compact);
  // Match the recovery reader's byte limit before opening a replacement file.
  // Native identities are never shortened to make an oversized record fit.
  if (bytes.size() > maxJournalBytes)
    return fail("Window recovery journal exceeds the supported size; export disabled");
  const auto parent = QFileInfo(path).absolutePath();
  if (path.isEmpty() || !QDir().mkpath(parent))
    return fail("Cannot create window recovery journal directory");
  // Do not alter permissions on a user-selected parent directory.
  QSaveFile file(path);
  file.setDirectWriteFallback(false);
  if (!file.open(QIODevice::WriteOnly))
    return fail("Cannot open window recovery journal: " + file.errorString());
  if (!file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner))
    return fail("Cannot restrict window recovery journal permissions: " + file.errorString());
  if (file.write(bytes) != bytes.size() || !file.flush() || fsync(file.handle()) != 0 || !file.commit())
    return fail("Cannot persist window recovery journal: " + file.errorString());
  const int directory = open(QFile::encodeName(parent).constData(), O_RDONLY | O_DIRECTORY);
  if (directory < 0)
    return fail("Cannot open the recovery journal directory for durable synchronization");
  const auto synchronized = fsync(directory);
  close(directory);
  if (synchronized != 0)
    return fail("Cannot durably synchronize the recovery journal directory");
  return true;
}

template <class T> class CF final
{
public:
  explicit CF(T value = nullptr) : m_value(value)
  {
  }
  ~CF()
  {
    if (m_value)
      CFRelease(m_value);
  }
  CF(const CF &) = delete;
  CF &operator=(const CF &) = delete;
  CF(CF &&other) noexcept : m_value(other.m_value)
  {
    other.m_value = nullptr;
  }
  CF &operator=(CF &&other) noexcept
  {
    if (this != &other) {
      if (m_value)
        CFRelease(m_value);
      m_value = other.take();
    }
    return *this;
  }
  T get() const
  {
    return m_value;
  }
  explicit operator bool() const
  {
    return m_value != nullptr;
  }
  T take()
  {
    auto result = m_value;
    m_value = nullptr;
    return result;
  }

private:
  T m_value;
};

// Older AppKit compatibility modes draw detached widgets in the inactive
// gray appearance, even when enabled. Tint that native mask with AppKit's
// own system colors. Disabled widgets keep their system transparency.
static void colorInactiveWidget(QImage &sheet, int index, int side)
{
  const int left = index * side;
  const auto center = sheet.pixelColor(left + side / 2, side / 2);
  if (center.saturation() > 25 || center.alpha() < 25)
    return;
  NSColor *tint = index == MacWindowFrame::Close      ? NSColor.systemRedColor
                  : index == MacWindowFrame::Minimize ? NSColor.systemYellowColor
                                                      : NSColor.systemGreenColor;
  tint = [tint colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  if (!tint)
    return;
  auto color = QColor::fromRgbF(tint.redComponent, tint.greenComponent, tint.blueComponent);
  for (int y = 0; y < side; ++y)
    for (int x = left; x < left + side; ++x) {
      const int alpha = qAlpha(sheet.pixel(x, y));
      if (alpha > 0) {
        color.setAlpha(std::min(255, alpha * 255 / center.alpha()));
        sheet.setPixelColor(x, y, color);
      }
    }
}

// A shared NSWindow may show a sharing badge from its very first
// ScreenCaptureKit frame. Ask AppKit to draw its standard controls without
// creating a window, starting another capture or changing the Mac's UI.
static QByteArray renderWindowButtons(int side, int enabledMask)
{
  if (!NSThread.isMainThread || side < 20 || side > 38)
    return {};
  @autoreleasepool {
    const auto size = MacWindowFrame::imageSizeFor(side);
    QByteArray bytes(size.width() * size.height() * 4, 0);
    CF<CGColorSpaceRef> space(CGColorSpaceCreateWithName(kCGColorSpaceSRGB));
    CF<CGContextRef> context(CGBitmapContextCreate(
        bytes.data(), size.width(), size.height(), 8, size.width() * 4, space.get(),
        CGBitmapInfo(kCGImageAlphaPremultipliedLast) | CGBitmapInfo(kCGBitmapByteOrder32Big)
    ));
    if (!context)
      return {};
    constexpr std::array<NSWindowButton, MacWindowFrame::Count> kinds{
        NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton
    };
    constexpr auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                           NSWindowStyleMaskResizable;
    for (int index = 0; index < MacWindowFrame::Count; ++index) {
      const bool enabled = enabledMask & (1 << index);
      for (int row = 0; row < 2; ++row) {
        NSButton *button = [NSWindow standardWindowButton:kinds[index] forStyleMask:style];
        if (!button)
          return {};
        button.frame = NSMakeRect(0, 0, side / 2, side / 2);
        button.enabled = enabled;
        button.appearance =
            [NSAppearance appearanceNamed:row && !enabled ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        if (row && enabled)
          [button highlight:YES];
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                        pixelsWide:side
                                                                        pixelsHigh:side
                                                                     bitsPerSample:8
                                                                   samplesPerPixel:4
                                                                          hasAlpha:YES
                                                                          isPlanar:NO
                                                                    colorSpaceName:NSDeviceRGBColorSpace
                                                                       bytesPerRow:0
                                                                      bitsPerPixel:0];
        if (!rep)
          return {};
        rep.size = button.bounds.size;
        [button cacheDisplayInRect:button.bounds toBitmapImageRep:rep];
        CGImageRef image = rep.CGImage;
        if (!image)
          return {};
        CGContextDrawImage(context.get(), CGRectMake(index * side, (1 - row) * side, side, side), image);
      }
    }
    CGContextFlush(context.get());
    QImage sheet(
        reinterpret_cast<uchar *>(bytes.data()), size.width(), size.height(), size.width() * 4,
        QImage::Format_RGBA8888_Premultiplied
    );
    for (int index = 0; index < MacWindowFrame::Count; ++index)
      if (enabledMask & (1 << index))
        colorInactiveWidget(sheet, index, side);
    return bytes;
  }
}

// Cold AppKit drawing can take longer than the dwell that triggers native
// tiling at the menu bar. Prepare just the common artwork, never AX geometry
// or enabled state, before a title bar reaches the edge.
static constexpr int standardButtonPixels = 32;
static constexpr int allButtonsEnabled = (1 << MacWindowFrame::Count) - 1;
void WindowButtonRenderer::prepare()
{
  if (m_standard.isEmpty())
    m_standard = renderWindowButtons(standardButtonPixels, allButtonsEnabled);
}
QByteArray WindowButtonRenderer::render(const MacWindowFrame &frame) const
{
  if (frame.buttonPixels() == standardButtonPixels && frame.enabled == allButtonsEnabled && !m_standard.isEmpty())
    return m_standard;
  return renderWindowButtons(frame.buttonPixels(), frame.enabled);
}

CFTypeRef
attribute(AXUIElementRef element, CFStringRef name, const QString &diagnosticStep = {}, AXError *error = nullptr)
{
  if (!diagnosticStep.isEmpty())
    lifecycleDiagnostic("Host", diagnosticStep, "started", "Read native window attribute");
  CFTypeRef result = nullptr;
  const auto status = element ? AXUIElementCopyAttributeValue(element, name, &result) : kAXErrorInvalidUIElement;
  if (!diagnosticStep.isEmpty())
    lifecycleDiagnostic(
        "Host", diagnosticStep, status == kAXErrorSuccess ? "completed" : "observed", "Native attribute read returned",
        {{"axError", int(status)}, {"present", result != nullptr}}
    );
  if (error)
    *error = status;
  if (status != kAXErrorSuccess && result)
    CFRelease(result);
  return status == kAXErrorSuccess ? result : nullptr;
}
std::optional<Rect> bounds(AXUIElementRef element, const QString &diagnosticStep = {}, AXError *error = nullptr)
{
  AXError positionError = kAXErrorSuccess, sizeError = kAXErrorSuccess;
  CF<CFTypeRef> position(attribute(
      element, kAXPositionAttribute, diagnosticStep.isEmpty() ? QString{} : diagnosticStep + ".position", &positionError
  ));
  CF<CFTypeRef> size(
      attribute(element, kAXSizeAttribute, diagnosticStep.isEmpty() ? QString{} : diagnosticStep + ".size", &sizeError)
  );
  if (error)
    *error = positionError != kAXErrorSuccess ? positionError : sizeError;
  if (!position || !size || CFGetTypeID(position.get()) != AXValueGetTypeID() ||
      CFGetTypeID(size.get()) != AXValueGetTypeID())
    return std::nullopt;
  CGPoint point{};
  CGSize dimensions{};
  if (!AXValueGetValue(static_cast<AXValueRef>(position.get()), kAXValueTypeCGPoint, &point) ||
      !AXValueGetValue(static_cast<AXValueRef>(size.get()), kAXValueTypeCGSize, &dimensions))
    return std::nullopt;
  Rect result{point.x, point.y, dimensions.width, dimensions.height};
  return result.valid() ? std::optional(result) : std::nullopt;
}
bool closeEnough(Rect a, Rect b)
{
  return std::abs(a.x - b.x) < 3 && std::abs(a.y - b.y) < 3 && std::abs(a.width - b.width) < 3 &&
         std::abs(a.height - b.height) < 3;
}
bool sameGeometry(Rect a, Rect b)
{
  return std::abs(a.x - b.x) < 0.25 && std::abs(a.y - b.y) < 0.25 && std::abs(a.width - b.width) < 0.25 &&
         std::abs(a.height - b.height) < 0.25;
}
struct WindowIdentity
{
  CGWindowID id = 0;
  pid_t pid = 0;
  qint64 launch = 0;
  QString bundle, title;
  Rect frame;
  bool onScreen = false;
};
struct HoldingWindowObservation
{
  std::optional<WindowIdentity> identity;
  std::optional<Rect> frame;
  AXError frameError = kAXErrorSuccess, minimizedError = kAXErrorSuccess;
  bool minimizedKnown = false, minimized = false, permissions = false;
};
qint64 launchTime(pid_t pid)
{
  // Command-line Qt/AppKit applications may never publish launchDate. Kernel
  // start time also stays stable while LaunchServices registers an app later.
  proc_bsdinfo info{};
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) && info.pbi_start_tvsec > 0)
    return qint64(info.pbi_start_tvsec) * 1000 + qint64(info.pbi_start_tvusec) / 1000;
  NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
  return app.launchDate ? qRound64(app.launchDate.timeIntervalSince1970 * 1000.0) : 0;
}
enum class IdentityDetail
{
  Full,
  Title,
  Authority
};
std::optional<WindowIdentity> identityFromInfo(CGWindowID id, NSDictionary *info, IdentityDetail detail)
{
  if (!info)
    return std::nullopt;
  WindowIdentity result;
  result.id = [info[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
  result.pid = [info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
  CGRect frame{};
  if (result.id != id || result.pid <= 0 ||
      !CGRectMakeWithDictionaryRepresentation(
          (__bridge CFDictionaryRef)info[(__bridge NSString *)kCGWindowBounds], &frame
      ))
    return std::nullopt;
  result.frame = rect(frame);
  result.onScreen = [info[(__bridge NSString *)kCGWindowIsOnscreen] boolValue];
  result.launch = launchTime(result.pid);
  if (detail != IdentityDetail::Authority)
    result.title = string(info[(__bridge NSString *)kCGWindowName]);
  if (detail == IdentityDetail::Full) {
    const SlowOperationDiagnostic timing("Host", "native.application-metadata");
    result.bundle = string([NSRunningApplication runningApplicationWithProcessIdentifier:result.pid].bundleIdentifier);
  }
  return result.frame.valid() && result.launch > 0 ? std::optional(result) : std::nullopt;
}
std::optional<WindowIdentity>
identity(CGWindowID id, bool *knownMissing = nullptr, IdentityDetail detail = IdentityDetail::Authority)
{
  // Placement, input and recovery need fresh WindowServer/process identity,
  // not LaunchServices metadata. Request titles/bundle names explicitly only
  // when creating an export; that lookup can block a native owner thread.
  const SlowOperationDiagnostic timing("Host", "native.window-identity");
  if (knownMissing)
    *knownMissing = false;
  CF<CFArrayRef> list(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, id));
  if (!list)
    return std::nullopt;
  if (CFArrayGetCount(list.get()) == 0 && knownMissing)
    *knownMissing = true;
  if (CFArrayGetCount(list.get()) != 1)
    return std::nullopt;
  return identityFromInfo(id, (__bridge NSDictionary *)CFArrayGetValueAtIndex(list.get(), 0), detail);
}

struct NativeWindowInventory
{
  CF<CFArrayRef> windows;
  std::vector<std::uint32_t> ids, allIds;
  std::optional<WindowIdentity> source(CGWindowID id) const
  {
    NSDictionary *match = nil;
    for (CFIndex i = 0; i < CFArrayGetCount(windows.get()); ++i) {
      NSDictionary *item = (__bridge NSDictionary *)CFArrayGetValueAtIndex(windows.get(), i);
      if ([item[(__bridge NSString *)kCGWindowNumber] unsignedIntValue] == id) {
        if (match)
          return {};
        match = item;
      }
    }
    return identityFromInfo(id, match, IdentityDetail::Authority);
  }
};
std::optional<NativeWindowInventory> nativeWindowInventory(pid_t process)
{
  NativeWindowInventory result{
      CF<CFArrayRef>(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)), {}, {}
  };
  if (!result.windows || CFArrayGetCount(result.windows.get()) > 4096)
    return {};
  for (CFIndex i = 0; i < CFArrayGetCount(result.windows.get()); ++i) {
    NSDictionary *item = (__bridge NSDictionary *)CFArrayGetValueAtIndex(result.windows.get(), i);
    NSNumber *number = item[(__bridge NSString *)kCGWindowNumber];
    if (!number || !number.unsignedIntValue)
      return {};
    result.allIds.push_back(number.unsignedIntValue);
    if ([item[(__bridge NSString *)kCGWindowOwnerPID] intValue] != process)
      continue;
    result.ids.push_back(number.unsignedIntValue);
    if (result.ids.size() > 64)
      return {};
  }
  return result;
}
std::optional<std::vector<std::uint32_t>> nativeVisibleWindowIds()
{
  CF<CFArrayRef> list(CGWindowListCreate(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
  if (!list || CFArrayGetCount(list.get()) > 4096)
    return {};
  std::vector<std::uint32_t> ids;
  ids.reserve(CFArrayGetCount(list.get()));
  for (CFIndex i = 0; i < CFArrayGetCount(list.get()); ++i) {
    // CGWindowListCreate returns raw CGWindowID values, not CFNumber objects.
    const auto number = reinterpret_cast<std::uintptr_t>(CFArrayGetValueAtIndex(list.get(), i));
    if (!number || number > UINT32_MAX)
      return {};
    ids.push_back(static_cast<std::uint32_t>(number));
  }
  return ids;
}
// An exact native window ID is required even when title and geometry collide.
// The SPI join supplies identity only; the existing session/focus/input gates
// remain independently required. Recheck the process incarnation after AX IPC.
AXUIElementRef matchAX(const WindowIdentity &window, QString *diagnostic = nullptr, bool *retryable = nullptr)
{
  auto match = copyExactAXWindow(window.pid, window.id, diagnostic, retryable);
  if (!match)
    return nullptr;
  const auto current = identity(window.id);
  if (!current || current->pid != window.pid || current->launch != window.launch) {
    CFRelease(match);
    if (diagnostic)
      *diagnostic = "Selected native window/process changed during Accessibility lookup";
    if (retryable)
      *retryable = false;
    return nullptr;
  }
  return match;
}
std::vector<Rect> physicalDisplays()
{
  CGDirectDisplayID ids[32];
  std::uint32_t count = 0;
  std::vector<Rect> result;
  if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess)
    return result;
  for (std::uint32_t index = 0; index < count; ++index) {
    const auto id = ids[index];
    if (CGDisplayVendorNumber(id) == virtualDisplayVendor && CGDisplayModelNumber(id) == virtualDisplayProduct &&
        CGDisplaySerialNumber(id) == virtualDisplaySerial)
      continue;
    const auto frame = rect(CGDisplayBounds(id));
    if (frame.valid())
      result.push_back(frame);
  }
  return result;
}
// Capture a bounded, *local* monitor-mode/identity fingerprint. The holding
// display never becomes a physical display witness. A failed enumeration or
// in-progress/unsupported mode is not proof the display layout stayed stable.
std::optional<std::vector<PhysicalOutputSignature>> physicalOutputSnapshot()
{
  CGDirectDisplayID ids[33];
  std::uint32_t count = 0;
  if (CGGetActiveDisplayList(33, ids, &count) != kCGErrorSuccess || !count || count >= 33)
    return std::nullopt;
  std::vector<PhysicalOutputSignature> physical;
  physical.reserve(count);
  for (std::uint32_t index = 0; index < count; ++index) {
    const auto id = ids[index];
    if (CGDisplayVendorNumber(id) == virtualDisplayVendor && CGDisplayModelNumber(id) == virtualDisplayProduct &&
        CGDisplaySerialNumber(id) == virtualDisplaySerial)
      continue;
    const auto frame = rect(CGDisplayBounds(id));
    CF<CGDisplayModeRef> mode(CGDisplayCopyDisplayMode(id));
    const auto rotation = CGDisplayRotation(id);
    if (!frame.valid() || !mode || !std::isfinite(rotation))
      return std::nullopt;
    const auto normalized = std::fmod(rotation + 360.0, 360.0);
    const auto rounded = std::round(normalized / 90.0) * 90.0;
    if (std::abs(normalized - rounded) > 0.01 || rounded > 270.0)
      return std::nullopt;
    const auto width = CGDisplayModeGetPixelWidth(mode.get());
    const auto height = CGDisplayModeGetPixelHeight(mode.get());
    if (!width || !height || width > 32768 || height > 32768)
      return std::nullopt;
    physical.push_back(
        {id, frame, static_cast<std::uint32_t>(width), static_cast<std::uint32_t>(height), static_cast<int>(rounded)}
    );
  }
  if (physical.empty() || !samePhysicalOutputLayout(physical, physical))
    return std::nullopt;
  return physical;
}
std::optional<Rect> recoverFrame(Rect original)
{
  // Use the same deterministic physical-output policy for ordinary return
  // and post-crash journal recovery; never choose the private holding output.
  return recoveryRect(original, physicalDisplays());
}
// AppKit constrains even a borderless NSPanel below the menu bar. A pointer
// entering at the physical top edge is valid there, but its preview has to
// fit the visible work area before the WindowServer witness can match.
std::optional<Rect> returnWorkArea(Rect display, Rect cocoa, Rect visible)
{
  if (!display.valid() || !cocoa.valid() || !visible.valid() || display.width != cocoa.width ||
      display.height != cocoa.height)
    return {};
  const double left = visible.x - cocoa.x;
  const double top = cocoa.y + cocoa.height - visible.y - visible.height;
  if (left < 0 || top < 0 || left + visible.width > display.width || top + visible.height > display.height)
    return {};
  return Rect{display.x + left, display.y + top, visible.width, visible.height};
}

bool requestBounds(
    AXUIElementRef element, Rect desired, const std::function<bool()> &admitted = {},
    const QString &diagnosticStep = "source.place"
)
{
  lifecycleDiagnostic(
      "Host", diagnosticStep, "started", "Set native window frame", {{"desiredFrame", diagnosticRect(desired)}}
  );
  const auto refused = [&](const QString &reason) {
    lifecycleDiagnostic("Host", diagnosticStep, "failed", reason, {{"desiredFrame", diagnosticRect(desired)}});
    return false;
  };
  const auto current = [&] { return !admitted || admitted(); };
  if (!element || !desired.valid())
    return refused("Window element or requested frame is invalid");
  if (!current())
    return refused("Placement authority was lost before native changes");
  CGPoint position{desired.x, desired.y};
  CGSize size{desired.width, desired.height};
  CF<AXValueRef> positionValue(AXValueCreate(kAXValueTypeCGPoint, &position));
  CF<AXValueRef> sizeValue(AXValueCreate(kAXValueTypeCGSize, &size));
  if (!positionValue || !sizeValue)
    return refused("Cannot construct native frame values");
  const auto write = [&](CFStringRef name, CFTypeRef value, const QString &operation) {
    const auto step = diagnosticStep + "." + operation;
    lifecycleDiagnostic("Host", step, "started", "Write native window attribute");
    const auto status = AXUIElementSetAttributeValue(element, name, value);
    // Some apps reject an unchanged size/minimized attribute. Preserve the
    // existing readback policy; record the error without claiming failure yet.
    lifecycleDiagnostic("Host", step, "observed", "Native attribute write returned", {{"axError", int(status)}});
  };
  // Restore visibility before geometry, including after the app minimized itself.
  write(kAXMinimizedAttribute, kCFBooleanFalse, "unminimize");
  // Export relocation retains its lifecycle token through each AX round trip.
  // Recovery deliberately passes no predicate so it can restore while fenced.
  if (!current())
    return refused("Placement authority was lost after unminimizing");
  write(kAXSizeAttribute, sizeValue.get(), "resize");
  if (!current())
    return refused("Placement authority was lost after resizing");
  write(kAXPositionAttribute, positionValue.get(), "move");
  if (!current())
    return refused("Placement authority was lost after moving");
  lifecycleDiagnostic("Host", diagnosticStep, "submitted", "Native frame requested; readback remains required");
  return true;
}

bool setBounds(
    AXUIElementRef element, Rect desired, const std::function<bool()> &admitted = {},
    const QString &diagnosticStep = "source.place"
)
{
  if (!requestBounds(element, desired, admitted, diagnosticStep))
    return false;
  const auto current = [&] { return !admitted || admitted(); };
  const auto actual = bounds(element, diagnosticStep + ".readback");
  CF<CFTypeRef> minimized(attribute(element, kAXMinimizedAttribute, diagnosticStep + ".readback.minimized"));
  // Some applications have a minimum size. Reaching a physical display is more
  // important than insisting on an exact size they cannot represent.
  const bool authorized = current();
  const bool isMinimized = minimized && CFEqual(minimized.get(), kCFBooleanTrue);
  const bool positionMatches = actual && std::abs(actual->x - desired.x) < 5 && std::abs(actual->y - desired.y) < 5;
  const bool verified = authorized && !isMinimized && positionMatches;
  lifecycleDiagnostic(
      "Host", diagnosticStep, verified ? "completed" : "failed", "Native window frame verification returned",
      {{"desiredFrame", diagnosticRect(desired)},
       {"actualFrame", actual ? QJsonValue(diagnosticRect(*actual)) : QJsonValue(QJsonValue::Null)},
       {"authorityCurrent", authorized},
       {"minimizedKnown", bool(minimized)},
       {"minimized", isMinimized},
       {"positionMatches", positionMatches},
       {"verified", verified}}
  );
  return verified;
}

// Drag-back requires the exact frame. Keep manual recovery's more permissive
// placement policy separate. A busy AX server can time out on a *successful*
// move. Re-query the same element without repeating any of the writes.
bool placeReturnedWindow(
    AXUIElementRef window, const WindowIdentity &expected, Rect desired, const std::function<bool()> &admitted
)
{
  const auto owned = [&] {
    CGWindowID id = 0;
    return admitted() && launchTime(expected.pid) == expected.launch && axWindowId(window, id) == kAXErrorSuccess &&
           id == expected.id && admitted();
  };
  if (!owned() || !requestBounds(window, desired, admitted, "source.restore-place"))
    return false;
  const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(300);
  const bool ok = verifyNativeReadback(
      [&] {
        return std::chrono::steady_clock::now() < until && admitted() && launchTime(expected.pid) == expected.launch &&
               std::chrono::steady_clock::now() < until;
      },
      [&] {
        AXError frameError = kAXErrorSuccess, minimizedError = kAXErrorSuccess;
        const auto actual = bounds(window, "source.restore-place.readback", &frameError);
        CF<CFTypeRef> minimized(
            attribute(window, kAXMinimizedAttribute, "source.restore-place.readback.minimized", &minimizedError)
        );
        CGWindowID id = 0;
        const auto idError = axWindowId(window, id);
        // WindowServer may still report the old display until the next
        // composition. Check its owner, but use the app's fresh AX readback
        // for placement, as we do when restoring an ordinary export.
        const auto live = identity(expected.id);
        const bool owner = live && live->pid == expected.pid && live->launch == expected.launch;
        const bool positioned = actual && sameGeometry(*actual, desired);
        const bool unminimized = minimized && CFEqual(minimized.get(), kCFBooleanFalse);
        lifecycleDiagnostic(
            "Host", "source.restore-place.verify", "observed", "Read back the same recipient after placement",
            {{"owner", owner},
             {"axIdError", int(idError)},
             {"axIdMatches", id == expected.id},
             {"axFrameMatches", positioned},
             {"unminimized", unminimized},
             {"composited", live && live->onScreen},
             {"compositorFrameMatches", live && sameGeometry(live->frame, desired)}}
        );
        if (!owner || (idError == kAXErrorSuccess && id != expected.id))
          return NativeReadback::Rejected;
        for (const auto error : {frameError, minimizedError, idError})
          if (error != kAXErrorSuccess && error != kAXErrorCannotComplete)
            return NativeReadback::Rejected;
        if ((minimized && !unminimized) || (actual && !positioned))
          return NativeReadback::Rejected;
        if (frameError == kAXErrorCannotComplete || minimizedError == kAXErrorCannotComplete ||
            idError == kAXErrorCannotComplete) {
          windowDragDiagnostic("drag.return-readback", "busy", "The native app has not answered a position check");
          return NativeReadback::Busy;
        }
        return positioned && unminimized ? NativeReadback::Match : NativeReadback::Rejected;
      }
  );
  lifecycleDiagnostic(
      "Host", "source.restore-place", ok ? "completed" : "failed", "Checked the exact returned window and frame",
      {{"verified", ok}}
  );
  return ok;
}

// The source application's AX bridge may be busy just after a move. Observe
// the retained window before writing, then return to the main event loop. Only
// a fresh AX + WindowServer agreement can complete the two-second transaction.
class ObservedPlacement final : public std::enable_shared_from_this<ObservedPlacement>
{
public:
  using WindowCompletion = HoldingRelocationAccess::WindowCompletion;
  ObservedPlacement(
      AXUIElementRef window, WindowIdentity expected, Rect destination, std::function<bool()> current,
      std::function<bool()> nativeCurrent, std::function<void(WindowCompletion)> confirm, WindowCompletion completion
  )
      : m_window(static_cast<AXUIElementRef>(CFRetain(window))),
        m_expected(std::move(expected)),
        m_destination(destination),
        m_current(std::move(current)),
        m_nativeCurrent(std::move(nativeCurrent)),
        m_confirm(std::move(confirm)),
        m_verification(
            NativePlacementVerification::AsyncProbe(
                [this](NativePlacementVerification::ObservationCompletion complete) { probe(std::move(complete)); }
            ),
            [this, completion = std::move(completion)](bool success, QString reason) {
              lifecycleDiagnostic(
                  "Host", "source.holding.verify", success ? "completed" : "failed",
                  success ? "Fresh native frame verified" : reason, {{"windowId", qint64(m_expected.id)}}
              );
              completion(success ? std::exchange(m_confirmed, std::nullopt) : std::nullopt);
            }
        )
  {
  }
  ~ObservedPlacement()
  {
    cancel();
  }
  void cancel()
  {
    m_verification.cancel();
    m_registrationRead.cancel();
    m_authorityRead.cancel();
    m_frameRead.cancel();
    if (m_registration) {
      CFRunLoopRemoveSource(
          CFRunLoopGetMain(), AXObserverGetRunLoopSource(m_registration->observer.get()), kCFRunLoopCommonModes
      );
      m_registration.reset();
    }
  }
  void changed(const QString &trigger)
  {
    if (!m_verification.pending())
      return;
    lifecycleDiagnostic(
        "Host", "source.holding.verify.wake", "observed", trigger, {{"windowId", qint64(m_expected.id)}}
    );
    m_verification.changed();
  }
  void start(bool resize)
  {
    NativePlacementVerification::AsyncPreparations steps;
    // Both preflight reads require an unminimized source. Do not
    // rewrite unchanged attributes or resurrect a newly minimized app.
    // The move must be the last action. Its post-write check is also
    // the fresh authority fence before the first geometry readback.
    if (resize)
      steps.emplace_back([this](auto complete) { placeAttribute(kAXSizeAttribute, "resize", complete); });
    steps.emplace_back([this](auto complete) { placeAttribute(kAXPositionAttribute, "move", complete); });
    m_verification.prepareAsyncAfter(
        [this](NativePlacementVerification::PreparationCompletion complete) {
          const auto keepAlive = shared_from_this();
          if (!m_current() || !m_verification.withinDeadline()) {
            complete(false);
            return;
          }
          const auto registration = std::make_shared<Registration>(m_window.get(), weak_from_this());
          const bool accepted = m_registrationRead.request(
              [registration, expected = m_expected] {
                // Retained native resources only. No Host/Entry pointer or
                // placement/input authority crosses into this worker.
                @autoreleasepool {
                  const SlowOperationDiagnostic slow("Host", "source.holding.observe.register");
                  AXObserverRef raw = nullptr;
                  const auto created = AXObserverCreate(expected.pid, notification, &raw);
                  registration->observer = CF<AXObserverRef>(raw);
                  lifecycleDiagnostic(
                      "Host", "source.holding.observe", "observed", "Native observer creation returned",
                      {{"axError", int(created)}, {"windowId", qint64(expected.id)}}
                  );
                  if (created != kAXErrorSuccess || !registration->observer)
                    return std::shared_ptr<Registration>{};
                  const bool registered = registerPlacementNotifications(
                      [registration](CFStringRef name) {
                        return AXObserverAddNotification(
                            registration->observer.get(), registration->window.get(), name, registration.get()
                        );
                      },
                      [](CFStringRef name, AXError status) {
                        lifecycleDiagnostic(
                            "Host", "source.holding.observe", "observed", "Native notification registration returned",
                            {{"notification", string((__bridge NSString *)name)},
                             {"axError", int(status)},
                             {"watchdogReadbackRequired",
                              status == kAXErrorCannotComplete || status == kAXErrorNotificationUnsupported}}
                        );
                      }
                  );
                  return registered ? registration : std::shared_ptr<Registration>{};
                }
              },
              [weak = weak_from_this(), complete](std::optional<std::shared_ptr<Registration>> observed) {
                const auto self = weak.lock();
                if (!self)
                  return;
                if (!self->m_verification.withinDeadline() || !self->m_current() || !observed || !*observed) {
                  complete(false);
                  return;
                }
                self->m_registration = std::move(*observed);
                CFRunLoopAddSource(
                    CFRunLoopGetMain(), AXObserverGetRunLoopSource(self->m_registration->observer.get()),
                    kCFRunLoopCommonModes
                );
                // Registration only enables wakeups. Each following mutation
                // still rechecks exact native identity and placement authority.
                complete(true);
              }
          );
          if (!accepted)
            complete(false);
        },
        std::move(steps)
    );
  }

private:
  using PreparationCompletion = NativePlacementVerification::PreparationCompletion;
  using Observation = NativePlacementVerification::Observation;
  struct FrameObservation
  {
    Observation state = Observation::Invalid;
    QString reason;
    std::optional<Rect> waitingForCompositor{};
  };
  struct AuthorityObservation
  {
    bool verified = false;
    bool compositorCaughtUp = false;
  };
  void observeAuthority(QString stage, PreparationCompletion complete, std::optional<Rect> waitingForCompositor = {})
  {
    const auto keepAlive = shared_from_this();
    if (!m_verification.withinDeadline() || !m_current()) {
      complete(false);
      return;
    }
    // No Host/Entry pointer crosses into this read. Each mutation gets its own
    // before/after observation; results are never reused by another operation.
    // Placement reads share the existing absolute two-second transaction;
    // they do not inherit the separate 250 ms input/environment cutoff or
    // grant input authority. No worker result can renew the transaction.
    const auto started = std::chrono::steady_clock::now();
    lifecycleDiagnostic(
        "Host", "source.holding.authority", "started", "Read fresh placement identity and permissions",
        {{"stage", stage}, {"windowId", qint64(m_expected.id)}}
    );
    const bool accepted = m_authorityRead.request(
        [expected = m_expected, stage, waitingForCompositor] {
          @autoreleasepool {
            const SlowOperationDiagnostic slow("Host", "source.holding.authority");
            const bool accessibility = AXIsProcessTrusted();
            const bool capture = CGPreflightScreenCaptureAccess();
            // Read the WindowServer frame last. A move can become
            // visible while the permission check is in progress.
            const auto native = identity(expected.id);
            const bool verified =
                native && native->pid == expected.pid && native->launch == expected.launch && accessibility && capture;
            lifecycleDiagnostic(
                "Host", "source.holding.authority", verified ? "observed" : "failed",
                "Fresh source identity and permissions read off the owner thread",
                {{"stage", stage},
                 {"windowId", qint64(expected.id)},
                 {"expectedPid", expected.pid},
                 {"expectedLaunch", expected.launch},
                 {"observedPid", native ? QJsonValue(native->pid) : QJsonValue(QJsonValue::Null)},
                 {"observedLaunch", native ? QJsonValue(native->launch) : QJsonValue(QJsonValue::Null)},
                 {"accessibility", accessibility},
                 {"screenCapture", capture}}
            );
            return AuthorityObservation{
                verified, verified && waitingForCompositor && closeEnough(*waitingForCompositor, native->frame)
            };
          }
        },
        [weak = weak_from_this(), stage, started, complete](std::optional<AuthorityObservation> observed) {
          const auto self = weak.lock();
          if (!self)
            return;
          const bool verified = self->m_verification.observeAuthority(self->m_current, [&] {
            return observed && observed->verified && self->m_nativeCurrent();
          });
          lifecycleDiagnostic(
              "Host", "source.holding.authority", verified ? "completed" : "failed",
              verified ? "Fresh placement observation joined the current owner and display"
                       : "Placement observation expired, was refused, or lost its current owner/display",
              {{"stage", stage},
               {"windowId", qint64(self->m_expected.id)},
               {"observationAvailable", observed.has_value()},
               {"elapsedMs",
                qint64(
                    std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started)
                        .count()
                )}}
          );
          if (verified && observed && observed->compositorCaughtUp)
            self->m_verification.compositorCaughtUp();
          complete(verified);
        }
    );
    if (!accepted)
      complete(false);
  }
  void placeAttribute(CFStringRef name, const QString &operation, PreparationCompletion complete)
  {
    observeAuthority(operation + ".before", [weak = weak_from_this(), name, operation, complete](bool authorized) {
      const auto self = weak.lock();
      if (!self)
        return;
      if (!authorized || !self->m_verification.withinDeadline() || !self->m_current()) {
        complete(false);
        return;
      }
      // Only the owner thread writes. Recheck the process incarnation after
      // the worker result, immediately before using the retained AX object.
      if (launchTime(self->m_expected.pid) != self->m_expected.launch) {
        complete(false);
        return;
      }
      const auto step = "source.holding.place." + operation;
      const SlowOperationDiagnostic slow("Host", "source.holding.place.attribute");
      CGPoint position{self->m_destination.x, self->m_destination.y};
      CGSize size{self->m_destination.width, self->m_destination.height};
      CF<AXValueRef> value(
          name == kAXPositionAttribute ? AXValueCreate(kAXValueTypeCGPoint, &position)
          : name == kAXSizeAttribute   ? AXValueCreate(kAXValueTypeCGSize, &size)
                                       : nullptr
      );
      if (!value) {
        complete(false);
        return;
      }
      if (!self->m_verification.withinDeadline() || !self->m_current()) {
        complete(false);
        return;
      }
      lifecycleDiagnostic("Host", step, "started", "Write native window attribute");
      const auto status = AXUIElementSetAttributeValue(self->m_window.get(), name, value.get());
      lifecycleDiagnostic("Host", step, "observed", "Native attribute write returned", {{"axError", int(status)}});
      // A write is never retried and is not proof of placement. After
      // the last write the only possible next action is probe(), which
      // runs a new identity, permissions and display check before reading.
      // A resize still needs a separate fence before any further write.
      if (name == kAXPositionAttribute) {
        lifecycleDiagnostic(
            "Host", "source.holding.place", "submitted", "Native frame requested; readback remains required"
        );
        complete(self->m_verification.withinDeadline() && self->m_current());
        return;
      }
      self->observeAuthority(operation + ".after", std::move(complete));
    });
  }
  static void notification(AXObserverRef, AXUIElementRef window, CFStringRef name, void *context)
  {
    const auto *registration = static_cast<Registration *>(context);
    if (!registration || !CFEqual(window, registration->window.get()))
      return;
    if (const auto self = registration->owner.lock())
      self->changed("Exact native window notification: " + string((__bridge NSString *)name));
  }
  void probe(NativePlacementVerification::ObservationCompletion complete)
  {
    observeAuthority("readback.before", [weak = weak_from_this(), complete](bool authorized) {
      const auto self = weak.lock();
      if (!self)
        return;
      if (!authorized) {
        complete(Observation::Invalid, "Source placement authority was revoked");
        return;
      }
      const auto retained =
          std::make_shared<CF<AXUIElementRef>>(static_cast<AXUIElementRef>(CFRetain(self->m_window.get())));
      const bool accepted = self->m_frameRead.request(
          [retained, expected = self->m_expected, destination = self->m_destination] {
            @autoreleasepool {
              const auto observed = identity(expected.id);
              if (!observed || observed->pid != expected.pid || observed->launch != expected.launch)
                return FrameObservation{Observation::Invalid, "Exact source process/window identity changed"};
              AXError frameError = kAXErrorSuccess, minimizedError = kAXErrorSuccess;
              const auto actual = bounds(retained->get(), "source.holding.verify.frame", &frameError);
              CF<CFTypeRef> minimized(
                  attribute(retained->get(), kAXMinimizedAttribute, "source.holding.verify.minimized", &minimizedError)
              );
              for (const auto error : {frameError, minimizedError})
                if (error != kAXErrorSuccess && error != kAXErrorCannotComplete)
                  return FrameObservation{
                      Observation::Invalid, QString("Native source readback failed: %1").arg(error)
                  };
              if (frameError == kAXErrorCannotComplete || minimizedError == kAXErrorCannotComplete)
                return FrameObservation{Observation::Pending, "Native source readback is temporarily unavailable"};
              if (!actual || !minimized || CFGetTypeID(minimized.get()) != CFBooleanGetTypeID() ||
                  CFEqual(minimized.get(), kCFBooleanTrue))
                return FrameObservation{Observation::Invalid, "Source frame or unminimized state is invalid"};
              lifecycleDiagnostic(
                  "Host", "source.holding.verify.geometry", "observed", "Compare fresh native frames",
                  {{"desiredFrame", diagnosticRect(destination)},
                   {"axFrame", diagnosticRect(*actual)},
                   {"windowServerFrame", diagnosticRect(observed->frame)}}
              );
              if (std::abs(actual->x - destination.x) >= 5 || std::abs(actual->y - destination.y) >= 5)
                return FrameObservation{
                    Observation::Pending, "Native source frame has not reached the requested position"
                };
              if (!closeEnough(*actual, observed->frame))
                return FrameObservation{
                    Observation::Pending, "Waiting for WindowServer to show the new AX frame", *actual
                };
              return FrameObservation{Observation::Verified, "Native source position and visible state agree"};
            }
          },
          [weak, complete](std::optional<FrameObservation> observed) {
            const auto self = weak.lock();
            if (!self)
              return;
            if (observed && observed->state == Observation::Verified) {
              // Finish the frame probe with the relocation's full, independent
              // window inspection. It reads the exact identity, AX geometry,
              // minimized state and both permissions again. No result crosses
              // a later event-loop turn, and a slow read cannot renew the
              // original verifier deadline or authorize another mutation.
              if (!self->m_verification.withinDeadline() || !self->m_current()) {
                complete(Observation::Invalid, "Source placement expired before confirmation");
                return;
              }
              self->m_confirm([weak, complete](std::optional<HoldingRelocationWindow> window) {
                const auto owner = weak.lock();
                if (!owner)
                  return;
                const bool verified = owner->m_verification.observeAuthority(owner->m_current, [&] {
                  return window && std::abs(window->frame.x - owner->m_destination.x) < 5 &&
                         std::abs(window->frame.y - owner->m_destination.y) < 5 && owner->m_nativeCurrent();
                });
                if (verified)
                  owner->m_confirmed = window;
                lifecycleDiagnostic(
                    "Host", "source.holding.verify.readback", verified ? "observed" : "failed",
                    "Checked the final source frame, permissions and display together",
                    {{"windowId", qint64(owner->m_expected.id)}, {"confirmed", verified}}
                );
                complete(
                    verified ? Observation::Verified : Observation::Invalid,
                    verified ? "Fresh native window confirmed" : "Final native window confirmation failed"
                );
              });
              return;
            }
            self->observeAuthority(
                "readback.after",
                [expected = self->m_expected, observed, complete](bool authorized) {
                  const auto result =
                      observed && authorized
                          ? *observed
                          : FrameObservation{Observation::Invalid, "Source authority changed or readback expired"};
                  lifecycleDiagnostic(
                      "Host", "source.holding.verify.readback",
                      result.state == Observation::Invalid ? "failed" : "observed", result.reason,
                      {{"windowId", qint64(expected.id)}, {"observation", int(result.state)}}
                  );
                  complete(result.state, result.reason);
                },
                observed ? observed->waitingForCompositor : std::nullopt
            );
          }
      );
      if (!accepted)
        complete(Observation::Invalid, "Native placement readback capacity is unavailable");
    });
  }
  CF<AXUIElementRef> m_window;
  WindowIdentity m_expected;
  Rect m_destination;
  std::function<bool()> m_current;
  std::function<bool()> m_nativeCurrent;
  std::function<void(WindowCompletion)> m_confirm;
  std::optional<HoldingRelocationWindow> m_confirmed;
  struct Registration
  {
    std::weak_ptr<ObservedPlacement> owner;
    CF<AXUIElementRef> window;
    // Destroy the observer before its raw callback context and retained window.
    CF<AXObserverRef> observer;
    Registration(AXUIElementRef value, std::weak_ptr<ObservedPlacement> placement)
        : owner(std::move(placement)),
          window(static_cast<AXUIElementRef>(CFRetain(value)))
    {
    }
  };
  std::shared_ptr<Registration> m_registration;
  AsyncNativeInspection<std::shared_ptr<Registration>, NativePlacementVerification::maximumAgeMs> m_registrationRead;
  AsyncNativeInspection<AuthorityObservation, NativePlacementVerification::maximumAgeMs> m_authorityRead;
  AsyncNativeInspection<FrameObservation, NativePlacementVerification::maximumAgeMs> m_frameRead;
  NativePlacementVerification m_verification;
};

// All callbacks return to the QObject thread. Encoded access units are bounded;
// overflow discards the dependent GOP and requests a fresh IDR, never an
// arbitrary P-frame that would poison the decoder until its next keyframe.
struct Capture final : std::enable_shared_from_this<Capture>
{
  struct EncodedFrame
  {
    QByteArray bytes;
    std::uint64_t geometry = 0, generation = 0;
  };
  std::mutex mutex;
  NativeHost *receiver = nullptr; // mutex protects enqueue vs QObject destruction
  std::function<void(std::uint64_t, QByteArray)> frame;
  std::function<void(QString)> error;
  std::deque<EncodedFrame> pending;
  std::size_t pendingBytes = 0;
  bool scheduled = false, awaitingKeyframe = true;
  std::atomic<bool> stopped{false}, forceKeyframe{true};
  std::atomic<bool> failurePending{false};
  std::atomic<bool> acceptingFrames{true};
  std::atomic<std::uint64_t> geometry{1}, generation{1};
  std::atomic<std::uint64_t> configurationGeneration{1};
  std::atomic<int> expectedWidth{0}, expectedHeight{0};
  std::atomic<unsigned> frameRate{defaultCaptureRate};
  CaptureSettings settings; // Published before the capture queue starts.
  std::atomic<unsigned> inFlight{0};
  std::atomic<qint64> lastSample{0};
  VTCompressionSessionRef encoder = nullptr; // used on the capture serial queue
  CVPixelBufferRef lastImage = nullptr;
  std::uint64_t lastImageGeometry = 0; // capture serial queue only
  int encodedWidth = 0, encodedHeight = 0;
  unsigned encodedFrameRate = 0;
  bool lowLatency = false;
  CMTime lastKeyframeRequest = kCMTimeInvalid;
  std::atomic<bool> hardware{false};
  std::weak_ptr<DragWindowPixels> dragPixels; // capture serial queue only
  // Keep at most the latest independent frame in memory while approaching.
  // Deliver is fenced even if a receiver is attached during the native join.
  std::atomic<bool> staging{false};
  // A one-shot window sample may accelerate presentation while an
  // SCStream is starting, but can never stand in for live capture.
  std::atomic<bool> waitingForStream{false};
  std::optional<EncodedFrame> staged; // mutex, shared with the VT callback
  CaptureTimeline timeline;
  dispatch_queue_t queue = dispatch_queue_create("org.deskflow.windowshare.capture", DISPATCH_QUEUE_SERIAL);

  void fail(QString message)
  {
    std::lock_guard lock(mutex);
    if (!receiver || stopped || failurePending.exchange(true))
      return;
    // Record the first cause before a queued restore can stop the receiver and
    // suppress its error callback. Never depend on a transient results window.
    lifecycleDiagnostic("Host", "capture.failure", "failed", message);
    auto self = shared_from_this();
    QMetaObject::invokeMethod(
        receiver,
        [self, message] {
          if (!self->stopped && self->error)
            self->error(message);
        },
        Qt::QueuedConnection
    );
  }
  void restartGop()
  {
    std::lock_guard lock(mutex);
    ++generation;
    pending.clear();
    pendingBytes = 0;
    awaitingKeyframe = true;
    forceKeyframe = true;
  }
  bool configure(std::uint64_t revision, int width, int height, unsigned rate)
  {
    std::lock_guard lock(mutex);
    if (geometry == revision && expectedWidth == width && expectedHeight == height && frameRate == rate)
      return false;
    acceptingFrames = false;
    geometry = revision;
    expectedWidth = width;
    expectedHeight = height;
    frameRate = rate;
    ++configurationGeneration;
    ++generation;
    pending.clear();
    pendingBytes = 0;
    awaitingKeyframe = true;
    forceKeyframe = true;
    return true;
  }
  void deliver(QByteArray bytes, bool keyframe, std::uint64_t revision, std::uint64_t submittedGeneration)
  {
    std::lock_guard lock(mutex);
    if (stopped || !acceptingFrames || revision != geometry || submittedGeneration != generation)
      return;
    if (staging) {
      if (keyframe && !bytes.isEmpty() && std::size_t(bytes.size()) <= maxPayload)
        staged = EncodedFrame{std::move(bytes), revision, submittedGeneration};
      return;
    }
    if (!receiver)
      return;
    if (pending.size() >= 4 || pendingBytes + std::size_t(bytes.size()) > maxPayload) {
      ++generation;
      pending.clear();
      pendingBytes = 0;
      awaitingKeyframe = true;
      forceKeyframe = true;
      return;
    }
    if (awaitingKeyframe && !keyframe)
      return;
    if (keyframe)
      awaitingKeyframe = false;
    pendingBytes += bytes.size();
    pending.push_back({std::move(bytes), revision, submittedGeneration});
    if (scheduled)
      return;
    scheduled = true;
    auto self = shared_from_this();
    QMetaObject::invokeMethod(
        receiver,
        [self] {
          std::deque<EncodedFrame> frames;
          {
            std::lock_guard lock(self->mutex);
            frames.swap(self->pending);
            self->pendingBytes = 0;
            self->scheduled = false;
          }
          for (auto &frame : frames) {
            if (self->stopped)
              break;
            if (frame.geometry != self->geometry || frame.generation != self->generation || !self->acceptingFrames)
              continue;
            if (self->frame)
              self->frame(frame.geometry, std::move(frame.bytes));
          }
        },
        Qt::QueuedConnection
    );
  }
  void shutdown()
  {
    {
      std::lock_guard lock(mutex);
      stopped = true;
      receiver = nullptr;
      staged.reset();
      pending.clear();
      pendingBytes = 0;
    }
    // Serial cleanup runs after all SCK output callbacks. The shared block keeps
    // the callback refcon alive until VT has returned every pending callback.
    auto self = shared_from_this();
    dispatch_async(queue, ^{
      if (self->encoder) {
        VTCompressionSessionCompleteFrames(self->encoder, kCMTimeInvalid);
        VTCompressionSessionInvalidate(self->encoder);
        CFRelease(self->encoder);
        self->encoder = nullptr;
      }
      if (self->lastImage) {
        CVPixelBufferRelease(self->lastImage);
        self->lastImage = nullptr;
      }
    });
  }
};

struct SubmittedFrame
{
  std::uint64_t geometry, generation;
};
void encoded(void *reference, void *frameReference, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample)
{
  std::unique_ptr<SubmittedFrame> submitted(static_cast<SubmittedFrame *>(frameReference));
  auto *capture = static_cast<Capture *>(reference);
  capture->inFlight.fetch_sub(1);
  if (capture->stopped || !submitted || submitted->geometry != capture->geometry ||
      submitted->generation != capture->generation)
    return;
  if (status != noErr) {
    capture->fail(QString("VideoToolbox encode failed (%1)").arg(status));
    return;
  }
  if (!sample || (flags & kVTEncodeInfo_FrameDropped) || !CMSampleBufferDataIsReady(sample)) {
    capture->forceKeyframe = true;
    return;
  }
  bool keyframe = false;
  QByteArray output;
  const auto error = annexB(sample, output, keyframe);
  if (!error.isEmpty()) {
    capture->fail(error);
    return;
  }
  capture->deliver(std::move(output), keyframe, submitted->geometry, submitted->generation);
}

bool configureEncoderRate(const std::shared_ptr<Capture> &capture, unsigned rate)
{
  const auto status = setEncoderRate(capture->encoder, rate);
  if (status != noErr) {
    capture->fail(QString("Cannot configure H.264 frame rate (%1)").arg(status));
    return false;
  }
  capture->encodedFrameRate = rate;
  capture->forceKeyframe = true;
  return true;
}
bool makeEncoder(const std::shared_ptr<Capture> &capture, int width, int height, unsigned rate)
{
  if (capture->encoder && capture->encodedWidth == width && capture->encodedHeight == height)
    return capture->encodedFrameRate == rate || configureEncoderRate(capture, rate);
  if (capture->encoder) {
    VTCompressionSessionCompleteFrames(capture->encoder, kCMTimeInvalid);
    VTCompressionSessionInvalidate(capture->encoder);
    CFRelease(capture->encoder);
    capture->encoder = nullptr;
  }
  EncoderMode mode;
  const auto status =
      prepareEncoder(capture->encoder, encoded, capture.get(), capture->settings, {width, height}, rate, mode);
  if (status != noErr) {
    capture->fail(QString("Cannot prepare H.264 encoder (%1)").arg(status));
    return false;
  }
  capture->hardware = mode.hardware;
  capture->lowLatency = mode.lowLatency;
  capture->encodedFrameRate = rate;
  if (capture->settings.retina)
    lifecycleDiagnostic(
        "Host", "capture.encoder", "ready", "Prepared Retina H.264 capture",
        {{"width", width},
         {"height", height},
         {"rate", int(rate)},
         {"targetBitRate", mode.bitRate},
         {"hardware", mode.hardware},
         {"lowLatency", mode.lowLatency}}
    );
  capture->encodedWidth = width;
  capture->encodedHeight = height;
  capture->forceKeyframe = true;
  return true;
}

void encodeImage(
    const std::shared_ptr<Capture> &capture, CVPixelBufferRef image, bool replay = false,
    CMTime sourceTime = kCMTimeInvalid, CMTime sourceDuration = kCMTimeInvalid
)
{
  if (!image)
    return;
  SubmittedFrame stamp;
  int expectedWidth = 0, expectedHeight = 0;
  unsigned frameRate = 0;
  {
    // Configuration changes are published as one snapshot. Encoder creation
    // can drain VT callbacks and take long enough for the Qt thread to resize
    // the window again; the submitted image must retain its original stamp.
    std::lock_guard lock(capture->mutex);
    if (capture->stopped || !capture->acceptingFrames)
      return;
    stamp = {capture->geometry.load(), capture->generation.load()};
    expectedWidth = capture->expectedWidth;
    expectedHeight = capture->expectedHeight;
    frameRate = capture->frameRate;
  }
  if (replay && capture->lastImageGeometry != stamp.geometry)
    return;
  const int width = int(CVPixelBufferGetWidth(image)), height = int(CVPixelBufferGetHeight(image));
  if (width != expectedWidth || height != expectedHeight)
    return;
  if (width < 2 || height < 2 || width > maxEncodedDimension || height > maxEncodedDimension) {
    capture->fail("ScreenCaptureKit produced unsupported frame dimensions");
    return;
  }
  if (!replay) {
    if (!CaptureTimeline::valid(sourceTime)) {
      capture->fail("ScreenCaptureKit returned no usable source presentation timestamp");
      return;
    }
    if (!capture->timeline.observeSource(sourceTime))
      return;
    // A static window can replay its last image after backpressure. It may not
    // replay an image retained before a geometry/configuration change.
    CVPixelBufferRetain(image);
    if (capture->lastImage)
      CVPixelBufferRelease(capture->lastImage);
    capture->lastImage = image;
    capture->lastImageGeometry = stamp.geometry;
  }
  if (capture->inFlight.load() >= 3) {
    capture->forceKeyframe = true;
    return;
  }
  if (!makeEncoder(capture, width, height, frameRate))
    return;
  bool keyframe = false;
  {
    std::lock_guard lock(capture->mutex);
    if (capture->stopped || !capture->acceptingFrames || stamp.geometry != capture->geometry ||
        stamp.generation != capture->generation)
      return;
    keyframe = capture->forceKeyframe.exchange(false);
  }
  const auto timestamp =
      replay ? capture->timeline.replayPresentation(frameRate) : capture->timeline.sourcePresentation(sourceTime);
  if (!timestamp) {
    if (keyframe)
      capture->forceKeyframe = true;
    return;
  }
  // Low-latency rate control may otherwise use an infinite GOP. Preserve
  // periodic random access even when the encoder ignores interval settings.
  if (capture->lowLatency &&
      (!CMTIME_IS_VALID(capture->lastKeyframeRequest) ||
       CMTimeCompare(CMTimeSubtract(*timestamp, capture->lastKeyframeRequest), CMTimeMake(2, 1)) >= 0))
    keyframe = true;
  if (keyframe)
    capture->lastKeyframeRequest = *timestamp;
  NSDictionary *properties = keyframe ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
  // Recovery repeats have no new capture duration. Their tiny synthetic PTS
  // only satisfies encoder ordering; real samples retain their own timing.
  const auto duration = replay ? kCMTimeInvalid : CaptureTimeline::duration(sourceDuration, frameRate);
  capture->inFlight.fetch_add(1);
  auto *submitted = new SubmittedFrame(stamp);
  auto status = VTCompressionSessionEncodeFrame(
      capture->encoder, image, *timestamp, duration, (__bridge CFDictionaryRef)properties, submitted, nullptr
  );
  if (status != noErr) {
    delete submitted;
    capture->inFlight.fetch_sub(1);
    capture->forceKeyframe = true;
    capture->fail(QString("VideoToolbox rejected window frame (%1)").arg(status));
  } else if (!capture->hardware) {
    // Some software encoders ignore MaxFrameDelayCount and hold more
    // samples than our in-flight limit. The final still may be the only
    // frame. Drain on the capture queue, never on the UI or input thread.
    const auto drain = VTCompressionSessionCompleteFrames(capture->encoder, *timestamp);
    if (drain != noErr)
      capture->fail(QString("Cannot drain software encoder (%1)").arg(drain));
  }
}

std::optional<CGKeyCode> keyCode(std::uint32_t key)
{
  // These are macOS virtual key positions, never Linux native scan codes.
  static const std::map<std::uint32_t, CGKeyCode> keys = {
      {Qt::Key_A, kVK_ANSI_A},
      {Qt::Key_B, kVK_ANSI_B},
      {Qt::Key_C, kVK_ANSI_C},
      {Qt::Key_D, kVK_ANSI_D},
      {Qt::Key_E, kVK_ANSI_E},
      {Qt::Key_F, kVK_ANSI_F},
      {Qt::Key_G, kVK_ANSI_G},
      {Qt::Key_H, kVK_ANSI_H},
      {Qt::Key_I, kVK_ANSI_I},
      {Qt::Key_J, kVK_ANSI_J},
      {Qt::Key_K, kVK_ANSI_K},
      {Qt::Key_L, kVK_ANSI_L},
      {Qt::Key_M, kVK_ANSI_M},
      {Qt::Key_N, kVK_ANSI_N},
      {Qt::Key_O, kVK_ANSI_O},
      {Qt::Key_P, kVK_ANSI_P},
      {Qt::Key_Q, kVK_ANSI_Q},
      {Qt::Key_R, kVK_ANSI_R},
      {Qt::Key_S, kVK_ANSI_S},
      {Qt::Key_T, kVK_ANSI_T},
      {Qt::Key_U, kVK_ANSI_U},
      {Qt::Key_V, kVK_ANSI_V},
      {Qt::Key_W, kVK_ANSI_W},
      {Qt::Key_X, kVK_ANSI_X},
      {Qt::Key_Y, kVK_ANSI_Y},
      {Qt::Key_Z, kVK_ANSI_Z},
      {Qt::Key_0, kVK_ANSI_0},
      {Qt::Key_1, kVK_ANSI_1},
      {Qt::Key_2, kVK_ANSI_2},
      {Qt::Key_3, kVK_ANSI_3},
      {Qt::Key_4, kVK_ANSI_4},
      {Qt::Key_5, kVK_ANSI_5},
      {Qt::Key_6, kVK_ANSI_6},
      {Qt::Key_7, kVK_ANSI_7},
      {Qt::Key_8, kVK_ANSI_8},
      {Qt::Key_9, kVK_ANSI_9},
      {Qt::Key_Space, kVK_Space},
      {Qt::Key_Return, kVK_Return},
      {Qt::Key_Enter, kVK_ANSI_KeypadEnter},
      {Qt::Key_Escape, kVK_Escape},
      {Qt::Key_Tab, kVK_Tab},
      {Qt::Key_Backtab, kVK_Tab},
      {Qt::Key_Backspace, kVK_Delete},
      {Qt::Key_Delete, kVK_ForwardDelete},
      {Qt::Key_Left, kVK_LeftArrow},
      {Qt::Key_Right, kVK_RightArrow},
      {Qt::Key_Up, kVK_UpArrow},
      {Qt::Key_Down, kVK_DownArrow},
      {Qt::Key_Home, kVK_Home},
      {Qt::Key_End, kVK_End},
      {Qt::Key_PageUp, kVK_PageUp},
      {Qt::Key_PageDown, kVK_PageDown},
      {Qt::Key_Shift, kVK_Shift},
      {Qt::Key_Control, kVK_Control},
      {Qt::Key_Alt, kVK_Option},
      {Qt::Key_Meta, kVK_Command},
      {Qt::Key_CapsLock, kVK_CapsLock},
      {Qt::Key_Minus, kVK_ANSI_Minus},
      {Qt::Key_Equal, kVK_ANSI_Equal},
      {Qt::Key_BracketLeft, kVK_ANSI_LeftBracket},
      {Qt::Key_BracketRight, kVK_ANSI_RightBracket},
      {Qt::Key_Backslash, kVK_ANSI_Backslash},
      {Qt::Key_Semicolon, kVK_ANSI_Semicolon},
      {Qt::Key_Apostrophe, kVK_ANSI_Quote},
      {Qt::Key_Comma, kVK_ANSI_Comma},
      {Qt::Key_Period, kVK_ANSI_Period},
      {Qt::Key_Slash, kVK_ANSI_Slash},
      {Qt::Key_QuoteLeft, kVK_ANSI_Grave},
      {Qt::Key_Exclam, kVK_ANSI_1},
      {Qt::Key_At, kVK_ANSI_2},
      {Qt::Key_NumberSign, kVK_ANSI_3},
      {Qt::Key_Dollar, kVK_ANSI_4},
      {Qt::Key_Percent, kVK_ANSI_5},
      {Qt::Key_AsciiCircum, kVK_ANSI_6},
      {Qt::Key_Ampersand, kVK_ANSI_7},
      {Qt::Key_Asterisk, kVK_ANSI_8},
      {Qt::Key_ParenLeft, kVK_ANSI_9},
      {Qt::Key_ParenRight, kVK_ANSI_0},
      {Qt::Key_Underscore, kVK_ANSI_Minus},
      {Qt::Key_Plus, kVK_ANSI_Equal},
      {Qt::Key_BraceLeft, kVK_ANSI_LeftBracket},
      {Qt::Key_BraceRight, kVK_ANSI_RightBracket},
      {Qt::Key_Bar, kVK_ANSI_Backslash},
      {Qt::Key_Colon, kVK_ANSI_Semicolon},
      {Qt::Key_QuoteDbl, kVK_ANSI_Quote},
      {Qt::Key_Less, kVK_ANSI_Comma},
      {Qt::Key_Greater, kVK_ANSI_Period},
      {Qt::Key_Question, kVK_ANSI_Slash},
      {Qt::Key_AsciiTilde, kVK_ANSI_Grave},
      {Qt::Key_F1, kVK_F1},
      {Qt::Key_F2, kVK_F2},
      {Qt::Key_F3, kVK_F3},
      {Qt::Key_F4, kVK_F4},
      {Qt::Key_F5, kVK_F5},
      {Qt::Key_F6, kVK_F6},
      {Qt::Key_F7, kVK_F7},
      {Qt::Key_F8, kVK_F8},
      {Qt::Key_F9, kVK_F9},
      {Qt::Key_F10, kVK_F10},
      {Qt::Key_F11, kVK_F11},
      {Qt::Key_F12, kVK_F12},
      {Qt::Key_F13, kVK_F13},
      {Qt::Key_F14, kVK_F14},
      {Qt::Key_F15, kVK_F15},
      {Qt::Key_F16, kVK_F16},
      {Qt::Key_F17, kVK_F17},
      {Qt::Key_F18, kVK_F18},
      {Qt::Key_F19, kVK_F19},
      {Qt::Key_F20, kVK_F20}
  };
  const auto it = keys.find(key);
  return it == keys.end() ? std::nullopt : std::optional(it->second);
}
CGEventFlags flags(std::uint64_t modifiers)
{
  CGEventFlags result = 0;
  if (modifiers & Qt::ShiftModifier)
    result |= kCGEventFlagMaskShift;
  if (modifiers & Qt::ControlModifier)
    result |= kCGEventFlagMaskControl;
  if (modifiers & Qt::AltModifier)
    result |= kCGEventFlagMaskAlternate;
  if (modifiers & Qt::MetaModifier)
    result |= kCGEventFlagMaskCommand;
  return result;
}
bool modifier(CGKeyCode code)
{
  return code == kVK_Shift || code == kVK_Control || code == kVK_Option || code == kVK_Command || code == kVK_CapsLock;
}
} // namespace deskflow::windowshare::native

@interface DFWindowStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
  std::shared_ptr<deskflow::windowshare::native::Capture> capture;
}
@end
@implementation DFWindowStream
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
  (void)stream;
  if (capture && !capture->stopped)
    capture->fail(QString("Window capture stopped: %1 (%2, %3)")
                      .arg(deskflow::windowshare::native::string(error.localizedDescription))
                      .arg(deskflow::windowshare::native::string(error.domain))
                      .arg(error.code));
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type
{
  (void)stream;
  if (!capture || capture->stopped || type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample))
    return;
  auto attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if (!attachments || !CFArrayGetCount(attachments))
    return;
  NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
  NSNumber *status = info[SCStreamFrameInfoStatus];
  if (!status)
    return;
  if (status.integerValue == SCFrameStatusIdle) {
    capture->lastSample = QDateTime::currentMSecsSinceEpoch();
    // A requested keyframe must also be produced for an idle/static app window.
    if (!capture->staging && capture->forceKeyframe && capture->lastImage)
      deskflow::windowshare::native::encodeImage(capture, capture->lastImage, true);
    return;
  }
  if (status.integerValue != SCFrameStatusComplete && status.integerValue != SCFrameStatusStarted)
    return;
  capture->lastSample = QDateTime::currentMSecsSinceEpoch();
  auto image = CMSampleBufferGetImageBuffer(sample);
  if (!image)
    return;
  if (capture->staging) {
    // Do not queue up a GOP during an approach. A single self-contained
    // frame can be used immediately after the normal drag admission.
    if (capture->inFlight)
      return;
    capture->forceKeyframe = true;
  }
  deskflow::windowshare::native::encodeImage(
      capture, image, false, CMSampleBufferGetPresentationTimeStamp(sample), CMSampleBufferGetDuration(sample)
  );
  if (capture->lastImage == image && capture->lastImageGeometry == capture->geometry) {
    capture->waitingForStream = false;
    if (auto pixels = capture->dragPixels.lock())
      pixels->update(image);
  }
}
@end

namespace deskflow::windowshare {
using namespace native;

struct NativeHost::Impl
{
  struct AttachedSurface
  {
    Owner parent;
    CF<AXUIElementRef> window;
    WindowFamilyRole role;
    CGWindowID id = 0;
  };
  // Opaque AX lookup hints, not observations or authority. Each input still
  // reads every candidate's current ID, role, parent and modality. Its final
  // fresh WindowServer snapshot must account for exactly those classified
  // siblings and the source. A stale/missing/new surface fails that join and
  // discards the hints; no previous inventory can authorize another input.
  struct SurfaceReferences
  {
    CF<CFArrayRef> windows;
    explicit SurfaceReferences(CFArrayRef values) : windows(static_cast<CFArrayRef>(CFRetain(values)))
    {
    }
  };
  struct Entry
  {
    Session session;
    WindowIdentity identity;
    AXUIElementRef window = nullptr;
    SCWindow *shareable = nil;
    SCStream *stream = nil;
    DFWindowStream *delegate = nil;
    SCStreamConfiguration *configuration = nil;
    std::unique_ptr<SharingActivity> activity;
    std::shared_ptr<Capture> capture;
    qint64 started = 0;
    int pixelWidth = 0, pixelHeight = 0;
    std::uint64_t resizeRequest = 0;
    std::uint64_t focusRequest = 0;
    std::uint64_t producedGeometry = 0;
    std::shared_ptr<ObservedPlacement> placement;
    std::unique_ptr<NativePlacementVerification> windowObservation;
    std::unique_ptr<AsyncNativeInspection<HoldingWindowObservation, 2000>> windowReader;
    bool holdingPending = false;
    std::uint64_t holdingPaintedGeometry = 0;
    bool visible = true, moved = false, relocating = false, dragReleaseFrameObserved = false;
    mutable std::optional<bool> surfaceInventoryLogged;
    mutable QString surfaceInventoryReasonLogged;
    mutable std::shared_ptr<const SurfaceReferences> surfaceReferences;
    NativeAssociatedReturn associatedReturn;
    std::optional<WindowFamily> family;
    std::optional<MacWindowFrame> macFrame;
    QByteArray buttonPixels;
    std::shared_ptr<AttachedSurface> pendingChild;
    std::shared_ptr<NativeSourceTransaction> sourceTransaction = std::make_shared<NativeSourceTransaction>();
    std::shared_ptr<WindowDragTransaction> windowDrag;
    std::optional<LocalWindowPointer> dragRealRelease;
    std::unique_ptr<NativeDragSlice> dragSlice;
    QPointF dragAnchor;
    QPointF pointer;
    std::map<std::uint32_t, std::pair<std::int64_t, int>> buttons;
    ~Entry()
    {
      if (window)
        CFRelease(window);
      if (activity && activity->active()) {
        activity.reset();
        lifecycleDiagnostic(
            "Host", "sharing.activity", "completed", "Released interactive window sharing activity",
            {{"windowId", qint64(identity.id)}, {"session", QString::number(session.id)}}
        );
      }
    }
  };
  struct KeyPress
  {
    CGKeyCode code;
    QString text;
    CGEventFlags flags;
  };
  struct OriginalTarget
  {
    KeyboardRouteBinding binding;
    const std::uint64_t captureEpoch;
    WindowIdentity identity;
    CF<AXUIElementRef> window;
    Rect frame;
    std::array<std::int64_t, originalInputButtonCount> buttons{};
    bool repeatLogged = false, deliveryLogged = false;
    OriginalTarget(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch, const Entry &entry)
        : binding(binding),
          captureEpoch(captureEpoch),
          identity(entry.identity),
          window(static_cast<AXUIElementRef>(CFRetain(entry.window))),
          frame(entry.session.source)
    {
    }
  };
  struct ClipboardTarget
  {
    ClipboardFocusBinding binding;
    WindowIdentity identity;
    CF<AXUIElementRef> window;
    Rect frame;
    NativeHostLifecycle::Admission admitted;
    ClipboardTarget(ClipboardFocusBinding binding, const Entry &entry, NativeHostLifecycle::Admission admitted)
        : binding(binding),
          identity(entry.identity),
          window(static_cast<AXUIElementRef>(CFRetain(entry.window))),
          frame(entry.session.source),
          admitted(admitted)
    {
    }
  };
  NativeHost *q;
  QString journalPath;
  WindowButtonRenderer windowButtons;
  std::map<std::uint64_t, std::unique_ptr<Entry>> entries;
  std::map<CGWindowID, SCWindow *> catalog;
  SCRunningApplication *captureHost = nil;
  NSArray<SCDisplay *> *captureOutputs = nil; // Metadata only, rechecked against the current physical layout.
  bool familiesEnabled = false;
  std::uint64_t familyRelation = 0;
  // Snapshot taken before any new export. A disconnection/hotplug/scale change
  // invalidates all old Viewer geometry and input ownership before restoration.
  std::optional<std::vector<PhysicalOutputSignature>> physicalAtExport;
  std::optional<std::vector<PhysicalOutputSignature>> titlebarOutputs;
  std::shared_ptr<NativeTitlebarObservation> titlebar;
  std::optional<LocalWindowPointer> titlebarPress;
  SCWindow *titlebarShareable = nil;
  // A title-bar press may prepare resources, never start a stream or publish
  // a frame. The QObject owner alone can claim them after the native join.
  struct DormantCapture
  {
    SCWindow *source = nil;
    DFWindowStream *delegate = nil;
    SCStreamConfiguration *configuration = nil;
    SCStream *stream = nil; // Only read after the build group has completed.
    dispatch_group_t build = dispatch_group_create();
    std::shared_ptr<Capture> capture = std::make_shared<Capture>();
    std::atomic<bool> claimed{false};
    bool primed = false, overlapRequested = false, preparedSurface = false;
    ~DormantCapture()
    {
      if (!claimed) {
        capture->shutdown();
        if (primed)
          [stream stopCaptureWithCompletionHandler:^(NSError *) {}];
      }
    }
  };
  std::shared_ptr<DormantCapture> dormant;
  std::unique_ptr<NativeDragSlice> pinnedSlice; // Local only until the native edge join.
  bool followPinnedGrip = false;
  dispatch_group_t warming = dispatch_group_create();
  bool resolvingTitlebar = false;
  std::uint64_t titlebarObservationRevision = 0;
  WindowDragTransaction::Clock::time_point titlebarDeadline;
  std::shared_ptr<NativeDragPreflight> earlyPermission;
  std::shared_ptr<NativeDragPreflight> startPermission(const WindowDragBinding &binding) const
  {
    const auto permission = std::make_shared<std::promise<bool>>();
    auto check = std::make_shared<NativeDragPreflight>(binding, titlebarObservationRevision, permission->get_future());
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
        permission->set_value(CGPreflightScreenCaptureAccess());
      }
    });
    return check;
  }
  QJsonArray recovery;
  InputLedger ledger;
  FocusLease focus;
  Owner focusOwner;
  std::uint64_t focusOwnerRequest = 0, focusOwnerRevision = 0;
  NativeKeyboardAdmission keyboardAdmission;
  NativeOriginalInputState originalInput;
  std::shared_ptr<OriginalTarget> originalTarget;
  std::unique_ptr<NativeInputWatchdog> inputWatchdog;
  struct EnvironmentObservation
  {
    std::optional<std::vector<PhysicalOutputSignature>> outputs;
    bool accessibility = false, screenCapture = false;
  };
  // This read-only watchdog can revoke exports but never authorizes input.
  // Its finished observation should not expire behind queued frame work.
  AsyncNativeInspection<EnvironmentObservation, 250, Qt::HighEventPriority> environmentInspection;
  using ReturnOutputs = std::vector<PhysicalOutputSignature>;
  AsyncNativeInspection<ReturnOutputs, 250> returnInspection;
  bool readReturnFrame(Owner, std::uint64_t, Point, Point, bool asynchronous, ReturnFrameCallback);
  bool originalCleanupFailed = false;
  std::map<std::pair<std::uint64_t, std::uint32_t>, KeyPress> keys;
  QTimer timer;
  QTimer clipboardTimer;
  std::unique_ptr<ClipboardChangeMonitor> clipboardMonitor;
  CGEventSourceRef eventSource = nullptr;
  CFMachPortRef tap = nullptr;
  CFRunLoopSourceRef tapSource = nullptr;
  id sleepObserver = nil, wakeObserver = nil, sessionObserver = nil, activeObserver = nil;
  bool refreshing = false, destroying = false, recovered = false;
  bool holdingEnabled = false;
  bool keepDragDisplay = false;
  CaptureSettings captureSettings;
  HoldingDisplay holding;
  unsigned callbackDepth = 0;
  std::uint64_t exportGeneration = 0;
  std::uint64_t lastWindowDrag = 0;
  std::int64_t mouseSequence = 0;
  struct CallbackScope
  {
    Impl &host;
    QPointer<NativeHost> alive;
    explicit CallbackScope(Impl &value) : host(value), alive(value.q)
    {
      ++host.callbackDepth;
    }
    ~CallbackScope()
    {
      if (alive)
        --host.callbackDepth;
    }
  };
  std::shared_ptr<Capture> lifetime = std::make_shared<Capture>();
  std::shared_ptr<NativeHostLifecycle> lifecycle = std::make_shared<NativeHostLifecycle>();

  explicit Impl(NativeHost *owner, QString path) : q(owner), journalPath(std::move(path))
  {
    lifetime->receiver = q;
    eventSource = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (eventSource) {
      CGEventSourceSetUserData(eventSource, syntheticEventTag);
      CGEventSourceSetLocalEventsSuppressionInterval(eventSource, 0);
    }
    // Recovery is deferred so the caller can attach error callbacks first.
    QTimer::singleShot(0, q, [this] {
      const QPointer<NativeHost> alive(q);
      recoverJournal();
      if (alive)
        installSafetyHooks();
    });
    QObject::connect(&timer, &QTimer::timeout, q, [this] { poll(); });
    timer.start(500);
    const QPointer<NativeHost> watchdogOwner(q);
    inputWatchdog = std::make_unique<NativeInputWatchdog>([watchdogOwner] {
      if (watchdogOwner)
        watchdogOwner->m_impl->poll();
    });
    const QPointer<NativeHost> clipboardOwner(q);
    ClipboardChangeMonitor::Callbacks clipboardCallbacks;
    clipboardCallbacks.focus = [clipboardOwner] {
      return clipboardOwner ? clipboardOwner->clipboardFocus() : std::nullopt;
    };
    clipboardCallbacks.readRevision = []() -> std::optional<std::int64_t> {
      return NSPasteboard.generalPasteboard.changeCount;
    };
    clipboardCallbacks.changed = [clipboardOwner](const ClipboardFocusObservation &observation) {
      if (!clipboardOwner)
        return;
      // No retained Entry and no NativeHost callback-depth scope. The exact
      // sampled focus is checked again before any text read in the controller.
      const auto changed = clipboardOwner->onClipboardTextChanged;
      if (changed)
        changed(observation);
    };
    clipboardMonitor = std::make_unique<ClipboardChangeMonitor>(std::move(clipboardCallbacks));
    QObject::connect(&clipboardTimer, &QTimer::timeout, q, [this] { clipboardMonitor->poll(); });
  }
  ~Impl()
  {
    lifecycle->signal(NativeHostLifecycle::Event::Shutdown);
    destroying = true;
    environmentInspection.cancel();
    returnInspection.cancel();
    inputWatchdog.reset();
    clipboardTimer.stop();
    clipboardMonitor->setEnabled(false);
    restoreAll();
    lifetime->shutdown();
    timer.stop();
    auto center = NSWorkspace.sharedWorkspace.notificationCenter;
    if (sleepObserver)
      [center removeObserver:sleepObserver];
    if (wakeObserver)
      [center removeObserver:wakeObserver];
    if (sessionObserver)
      [center removeObserver:sessionObserver];
    if (activeObserver)
      [center removeObserver:activeObserver];
    if (tap) {
      CGEventTapEnable(tap, false);
      CFMachPortInvalidate(tap);
      CFRelease(tap);
    }
    if (tapSource) {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, kCFRunLoopCommonModes);
      CFRelease(tapSource);
    }
    if (eventSource)
      CFRelease(eventSource);
  }
  void error(QString message)
  {
    lifecycleDiagnostic("Host", "native.error", "failed", message);
    if (!destroying && q->onError) {
      CallbackScope scope(*this);
      const auto callback = q->onError;
      callback(std::move(message));
    }
  }
  Entry *entry(std::uint64_t session, std::uint64_t epoch)
  {
    auto it = entries.find(session);
    return it != entries.end() && it->second->session.epoch == epoch ? it->second.get() : nullptr;
  }
  const Entry *entry(std::uint64_t session, std::uint64_t epoch) const
  {
    auto it = entries.find(session);
    return it != entries.end() && it->second->session.epoch == epoch ? it->second.get() : nullptr;
  }
  std::optional<KeyboardRouteBinding> keyboardRouteCandidate(
      std::uint64_t session, std::uint64_t epoch, std::uint64_t generation,
      ForwardingScope scope = ForwardingScope::Keyboard, Rect *observedFrame = nullptr, bool inspectAssociated = true,
      std::optional<NativeSurfaceInventoryCheck> *finalInventory = nullptr
  ) const
  {
    const auto started = std::chrono::steady_clock::now();
    auto checkpoint = started;
    QJsonObject durations;
    const auto measured = [&](const char *stage) {
      const auto now = std::chrono::steady_clock::now();
      durations.insert(stage, qint64(std::chrono::duration_cast<std::chrono::microseconds>(now - checkpoint).count()));
      checkpoint = now;
    };
    const auto timing = qScopeGuard([&] {
      const auto elapsed =
          std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count();
      if (elapsed >= 5) {
        durations.insert("elapsedMs", qint64(elapsed));
        lifecycleDiagnostic(
            "Host", "native.keyboard-route-candidate", "slow", "Native authority check timing", durations
        );
      }
    });
    const auto denied = [&](const char *reason, QJsonObject details = {}) -> std::optional<KeyboardRouteBinding> {
      details.insert("session", QString::number(session));
      details.insert("epoch", QString::number(epoch));
      details.insert("routeGeneration", QString::number(generation));
      lifecycleDiagnostic("Host", "input.native-candidate", "denied", reason, details);
      return {};
    };
    const QPointer<NativeHost> alive(q);
    if (QThread::currentThread() != q->thread() ||
        (inspectAssociated && q->m_impl->handleAssociatedChild({session, epoch}, finalInventory)) || !alive)
      return denied("Native owner thread or associated-window admission changed");
    measured("associatedWindowUs");
    const auto admitted = lifecycle->admission();
    const Owner owner{session, epoch};
    const auto *e = entry(session, epoch);
    if (!admitted || destroying || callbackDepth || !e || !e->visible || e->session.phase != Phase::Remote ||
        focusOwner != owner || !focus.permits(owner, focusOwnerRevision) || !e->capture || e->capture->stopped ||
        e->capture->failurePending)
      return denied(
          "Source, capture, or acknowledged focus lease is not current",
          {{"admitted", bool(admitted)},
           {"destroying", destroying},
           {"callbackDepth", int(callbackDepth)},
           {"sourcePresent", e != nullptr},
           {"visible", e && e->visible},
           {"remote", e && e->session.phase == Phase::Remote},
           {"focusOwnerMatches", focusOwner == owner},
           {"focusLeaseValid", focus.permits(owner, focusOwnerRevision)},
           {"captureLive", e && e->capture && !e->capture->stopped && !e->capture->failurePending}}
      );
    const KeyboardRouteBinding binding{owner, generation, focusOwnerRequest, focusOwnerRevision, e->session.geometry,
                                       scope};
    // Screen Recording permission is checked at export and by the 500 ms
    // capture watchdog. Polling TCC here blocks for tens of milliseconds per
    // event and expires mapped receipts during trackpad bursts. A stream error
    // latches failurePending on its callback thread; reject that latch both
    // before and after native reads without waiting for the queued restore.
    // Accessibility, process identity, focus and geometry remain fresh reads.
    if (!validKeyboardRouteBinding(binding) || !AXIsProcessTrusted() ||
        launchTime(e->identity.pid) != e->identity.launch)
      return denied("Native binding, permission, or process lifetime is not current");
    const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!active || active.processIdentifier != e->identity.pid)
      return denied("The source application is not foreground");
    measured("identityAndPermissionsUs");
    const auto state = readNativeWindowState(e->window);
    measured("windowStateUs");
    QJsonObject focusDetails;
    bool focused = false;
    if (finalInventory && *finalInventory) {
      // The inventory's initial classification was provisional. Perform the
      // strict focused-source proof NOW, after reading current window state,
      // rather than walking the same ancestry both before and after it.
      CF<AXUIElementRef> app(AXUIElementCreateApplication(e->identity.pid));
      AXUIElementSetMessagingTimeout(app.get(), 0.05f);
      CF<CFTypeRef> observed(attribute(app.get(), kAXFocusedUIElementAttribute));
      focused = alive && !e->family && !familyBlocked(*e) &&
                focusedWithinNativeSource(e->identity, e->window, element(observed.get()));
      CF<CFTypeRef> fresh(focused ? attribute(app.get(), kAXFocusedUIElementAttribute) : nullptr);
      focused = alive && focused && fresh && CFEqual(fresh.get(), observed.get()) && !familyBlocked(*e);
      if (!focused)
        focusDetails.insert("reason", "fresh-focused-source-ancestry-unavailable-or-changed");
    } else {
      focused = focusMatches(*e, false, &focusDetails);
    }
    measured("focusUs");
    const bool holdingCurrent = !e->moved || holding.available();
    if (!focused || !state || (!e->family && !state->minimized.has_value()) || state->minimized.value_or(false) ||
        !sameGeometry(state->frame, e->session.source) || !holdingCurrent)
      return denied(
          "Native focus, frame, minimized state, or holding display changed",
          {{"focused", focused},
           {"focus", focusDetails},
           {"expectedFrame", diagnosticRect(e->session.source)},
           {"observedFrame", state ? QJsonValue(diagnosticRect(state->frame)) : QJsonValue(QJsonValue::Null)},
           {"minimizedKnown", state && state->minimized.has_value()},
           {"minimized", state && state->minimized.value_or(false)},
           {"holdingCurrent", holdingCurrent}}
      );
    if (!lifecycle->current(admitted) || e->capture->stopped || e->capture->failurePending)
      return std::nullopt;
    if (observedFrame)
      *observedFrame = state->frame;
    return binding;
  }
  bool clipboardCurrent(const std::shared_ptr<const ClipboardTarget> &target) const
  {
    const QPointer<NativeHost> alive(q);
    if (QThread::currentThread() != q->thread() || q->m_impl->handleAssociatedChild(target->binding.owner) || !alive)
      return false;
    const auto lifecycle = this->lifecycle;
    const auto current = [&] {
      if (!alive || QThread::currentThread() != alive->thread() || !lifecycle->current(target->admitted))
        return false;
      const auto *host = alive->m_impl.get();
      const auto &binding = target->binding;
      const auto *e = host->entry(binding.owner.session, binding.owner.epoch);
      return !host->destroying && !host->callbackDepth && e && e->visible && e->session.phase == Phase::Remote &&
             e->capture && !e->capture->stopped && host->focusOwner == binding.owner &&
             host->focusOwnerRequest == binding.focusRequest && host->focusOwnerRevision == binding.focusRevision &&
             host->focus.permits(binding.owner, binding.focusRevision) && e->session.geometry == binding.geometry &&
             e->identity.id == target->identity.id && e->identity.pid == target->identity.pid &&
             e->identity.launch == target->identity.launch && CFEqual(e->window, target->window.get()) &&
             sameGeometry(e->session.source, target->frame) && (!e->moved || host->holding.available());
    };
    if (!current() || !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess() || !current())
      return false;
    const auto native = identity(target->identity.id);
    if (!current() || !native || native->pid != target->identity.pid || native->launch != target->identity.launch ||
        !sameGeometry(native->frame, target->frame))
      return false;
    const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!current() || !active || active.processIdentifier != target->identity.pid)
      return false;
    CF<AXUIElementRef> app(AXUIElementCreateApplication(target->identity.pid));
    if (!current() || !app)
      return false;
    AXUIElementSetMessagingTimeout(app.get(), 0.25f);
    if (!current())
      return false;
    const auto *e = entry(target->binding.owner.session, target->binding.owner.epoch);
    if (!current() || !e || !focusMatches(*e))
      return false;
    CF<CFTypeRef> minimized(attribute(target->window.get(), kAXMinimizedAttribute));
    if (!current() || (!e->family && !minimized) || (minimized && !CFEqual(minimized.get(), kCFBooleanFalse)))
      return false;
    const auto frame = bounds(target->window.get());
    return current() && frame && sameGeometry(*frame, target->frame);
  }
  std::optional<ClipboardFocusObservation> clipboardFocus() const
  {
    if (QThread::currentThread() != q->thread())
      return {};
    const QPointer<NativeHost> guard(q);
    if (q->m_impl->handleAssociatedChild(focusOwner) || !guard)
      return {};
    const auto admitted = lifecycle->admission();
    const auto *e = entry(focusOwner.session, focusOwner.epoch);
    const ClipboardFocusBinding binding{focusOwner, focusOwnerRequest, focusOwnerRevision, e ? e->session.geometry : 0};
    if (!admitted || !e || !e->window || !validClipboardFocus(binding))
      return {};
    const auto target = std::make_shared<const ClipboardTarget>(binding, *e, admitted);
    const QPointer<NativeHost> alive(q);
    if (!clipboardCurrent(target) || !alive)
      return {};
    return ClipboardFocusObservation{binding, [alive, target] {
                                       return alive && alive->m_impl->clipboardCurrent(target);
                                     }};
  }
  void completeAssociatedReturn(const NativeAssociatedParent &parent)
  {
    const auto *e = entry(parent.owner.session, parent.owner.epoch);
    if (!e || !e->associatedReturn.returning(parent))
      return;
    if (callbackDepth) {
      // At most one queued return per export. Never erase an Entry underneath
      // an outgoing NativeHost callback running a nested Qt loop.
      QTimer::singleShot(10, q, [this, parent] { completeAssociatedReturn(parent); });
      return;
    }
    restore(parent.owner.session, false);
  }
  static AXUIElementRef element(CFTypeRef value)
  {
    return value && CFGetTypeID(value) == AXUIElementGetTypeID() ? static_cast<AXUIElementRef>(value) : nullptr;
  }
  static std::optional<WindowFamilyRole> surfaceRole(CFTypeRef role, CFTypeRef subrole)
  {
    if (!role || CFGetTypeID(role) != CFStringGetTypeID())
      return {};
    if (CFEqual(role, kAXSheetRole))
      return WindowFamilyRole::Sheet;
    if (CFEqual(role, kAXDrawerRole))
      return WindowFamilyRole::Drawer;
    if (CFEqual(role, kAXMenuRole))
      return WindowFamilyRole::Menu;
    if (CFEqual(role, kAXPopoverRole))
      return WindowFamilyRole::Popover;
    if (CFEqual(role, kAXHelpTagRole))
      return WindowFamilyRole::Tooltip;
    if (CFEqual(role, kAXWindowRole) && subrole && CFGetTypeID(subrole) == CFStringGetTypeID() &&
        (CFEqual(subrole, kAXDialogSubrole) || CFEqual(subrole, kAXSystemDialogSubrole)))
      return WindowFamilyRole::Dialog;
    return {};
  }
  static std::optional<WindowFamilyRole> surfaceRole(AXUIElementRef window)
  {
    CF<CFTypeRef> role(attribute(window, kAXRoleAttribute));
    // An unsupported subrole is still work for the source's AX bridge. Only
    // actual Window roles need it to distinguish a Dialog from a normal window.
    CF<CFTypeRef> subrole(
        role && CFEqual(role.get(), kAXWindowRole) ? attribute(window, kAXSubroleAttribute) : nullptr
    );
    return surfaceRole(role.get(), subrole.get());
  }
  static bool attachedTo(AXUIElementRef child, AXUIElementRef parent, pid_t process)
  {
    if (!child || !parent || CFEqual(child, parent))
      return false;
    pid_t childPid = 0, parentPid = 0;
    if (AXUIElementGetPid(child, &childPid) != kAXErrorSuccess || childPid != process ||
        AXUIElementGetPid(parent, &parentPid) != kAXErrorSuccess || parentPid != process)
      return false;
    const auto role = surfaceRole(child);
    if (role == WindowFamilyRole::Sheet || role == WindowFamilyRole::Drawer) {
      CF<CFTypeRef> attached(attribute(child, kAXWindowAttribute));
      if (element(attached.get()) && CFEqual(attached.get(), parent))
        return true;
    }
    // Walk actual AX ancestry, with both a depth and wall-clock budget. A
    // matching application, title or rectangle cannot establish ownership.
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
    CF<CFTypeRef> cursor(CFRetain(child));
    for (unsigned depth = 0; depth < 24 && element(cursor.get()) && std::chrono::steady_clock::now() < deadline;
         ++depth) {
      pid_t pid = 0;
      if (AXUIElementGetPid(element(cursor.get()), &pid) != kAXErrorSuccess || pid != process)
        return false;
      AXUIElementSetMessagingTimeout(element(cursor.get()), 0.05f);
      CF<CFTypeRef> next(attribute(element(cursor.get()), kAXParentAttribute));
      if (!element(next.get()) || CFEqual(next.get(), cursor.get()))
        return false;
      if (CFEqual(next.get(), parent))
        return true;
      cursor = std::move(next);
    }
    return false;
  }
  bool focusedWithinNativeSource(const WindowIdentity &expected, AXUIElementRef source, AXUIElementRef focused) const
  {
    if (!source || !focused)
      return false;
    const QPointer<NativeHost> alive(q);
    CF<AXUIElementRef> retained(static_cast<AXUIElementRef>(CFRetain(source)));
    // A focused independently backed child must always take the full path,
    // including one that AXFocusedWindow reports as part of its parent.
    CF<CFTypeRef> top(attribute(focused, kAXTopLevelUIElementAttribute));
    CGWindowID focusedId = 0;
    bool focusedWithinSource = alive && top && CFEqual(top.get(), retained.get()) &&
                               axWindowId(focused, focusedId) == kAXErrorSuccess && focusedId == expected.id;
    if (!focusedWithinSource && alive) {
      // Qt controls can expose an exact native ID and AXParent while omitting
      // AXTopLevelUIElement. Prove the same ownership through fresh ancestry;
      // never substitute AXFocusedWindow, a matching PID, title or rectangle.
      CF<CFTypeRef> cursor(CFRetain(focused));
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
      for (unsigned depth = 0;
           alive && depth < 24 && element(cursor.get()) && std::chrono::steady_clock::now() < deadline; ++depth) {
        pid_t pid = 0;
        if (AXUIElementGetPid(element(cursor.get()), &pid) != kAXErrorSuccess || pid != expected.pid)
          break;
        if (CFEqual(cursor.get(), retained.get())) {
          focusedWithinSource = true;
          break;
        }
        AXUIElementSetMessagingTimeout(element(cursor.get()), 0.05f);
        const auto observed =
            readNativeAttributes(element(cursor.get()), std::array{kAXRoleAttribute, kAXParentAttribute});
        const auto role = observed.get(0);
        CF<CFTypeRef> subrole(
            role && CFEqual(role, kAXWindowRole) ? attribute(element(cursor.get()), kAXSubroleAttribute) : nullptr
        );
        if (!role)
          break;
        if (surfaceRole(role, subrole.get())) {
          CGWindowID window = 0;
          if (axWindowId(element(cursor.get()), window) != kAXErrorSuccess || window != expected.id)
            break;
        }
        CF<CFTypeRef> next(observed.copy(1));
        if (!element(next.get()) || CFEqual(next.get(), cursor.get()))
          break;
        cursor = std::move(next);
      }
    }
    if (!alive || !focusedWithinSource)
      return false;
    return true;
  }
  bool noIndependentAttachedSurface(
      const WindowIdentity &expected, AXUIElementRef source, AXUIElementRef app, AXUIElementRef focused,
      QString &reason, std::optional<NativeSurfaceInventoryCheck> *finalInventory = nullptr,
      const std::shared_ptr<const SurfaceReferences> &references = {},
      std::shared_ptr<const SurfaceReferences> *discovered = nullptr
  ) const
  {
    const auto started = std::chrono::steady_clock::now();
    auto checkpoint = started;
    QJsonObject durations;
    const auto measured = [&](const char *stage) {
      const auto now = std::chrono::steady_clock::now();
      durations.insert(stage, qint64(std::chrono::duration_cast<std::chrono::microseconds>(now - checkpoint).count()));
      checkpoint = now;
    };
    const auto timing = qScopeGuard([&] {
      const auto elapsed = std::chrono::steady_clock::now() - started;
      if (elapsed >= std::chrono::milliseconds(5)) {
        durations.insert("elapsedUs", qint64(std::chrono::duration_cast<std::chrono::microseconds>(elapsed).count()));
        durations.insert("reason", reason);
        lifecycleDiagnostic(
            "Host", "input.surface-inventory-timing", "slow", "Fresh native inventory stages", durations
        );
      }
    });
    const auto incomplete = [&](const char *message) {
      reason = message;
      return false;
    };
    const QPointer<NativeHost> alive(q);
    CF<AXUIElementRef> retained(static_cast<AXUIElementRef>(CFRetain(source)));
    if (!finalInventory && !focusedWithinNativeSource(expected, source, focused))
      return incomplete("Focused native surface has no proven source ancestry");
    measured("focusOwnershipUs");
    // Discovery uses a fresh on-screen inventory to exclude dormant backing
    // windows. Once references exist, freshly classify them without another
    // preliminary WindowServer round trip. The later full native snapshot is
    // still mandatory and must exactly match this event's AX classification.
    const bool reuseReferences = finalInventory && references;
    const auto before = finalInventory ? std::optional<NativeWindowInventory>{} : nativeWindowInventory(expected.pid);
    const auto visible =
        finalInventory && !reuseReferences ? nativeVisibleWindowIds() : std::optional<std::vector<std::uint32_t>>{};
    measured("inventoryBeforeUs");
    if (!alive || (!reuseReferences && (finalInventory ? !visible : !before)))
      return incomplete("Initial native inventory unavailable");
    const auto *initialIds = reuseReferences ? nullptr : finalInventory ? &*visible : &before->ids;
    if (initialIds && std::find(initialIds->begin(), initialIds->end(), expected.id) == initialIds->end())
      return incomplete("Initial native inventory has no source window");
    CF<CFTypeRef> windows(reuseReferences ? CFRetain(references->windows.get()) : attribute(app, kAXWindowsAttribute));
    measured("axWindowsUs");
    durations.insert("referenceLookupReuse", reuseReferences);
    if (!alive || !windows || CFGetTypeID(windows.get()) != CFArrayGetTypeID())
      return incomplete("Application AX window list unavailable");
    const auto array = static_cast<CFArrayRef>(windows.get());
    if (CFArrayGetCount(array) > 64)
      return incomplete("Application AX window list exceeded its bound");
    std::vector<std::uint32_t> unrelated;
    std::vector<const void *> siblingReferences;
    std::chrono::microseconds idTime{}, attributesTime{};
    for (CFIndex i = 0; i < CFArrayGetCount(array); ++i) {
      const auto window = element(CFArrayGetValueAtIndex(array, i));
      // The exact retained source receives fresh frame, focus/ancestry and
      // WindowServer identity checks later in this same input call. Do not
      // repeat its native-ID query while discovering sibling candidates.
      if (window && CFEqual(window, retained.get()))
        continue;
      CGWindowID number = 0;
      const auto idStarted = std::chrono::steady_clock::now();
      if (!window || axWindowId(window, number) != kAXErrorSuccess || !alive)
        return incomplete("AX window has no exact native identity");
      idTime += std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - idStarted);
      if (number == expected.id ||
          (initialIds && std::find(initialIds->begin(), initialIds->end(), number) == initialIds->end()))
        continue;
      const auto attributesStarted = std::chrono::steady_clock::now();
      AXUIElementSetMessagingTimeout(window, 0.05f);
      const auto observed = readNativeAttributes(
          window, std::array{kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute, kAXModalAttribute}
      );
      const auto role = observed.get(0), subrole = observed.get(1), ancestor = observed.get(2);
      auto kind = NativeRootWindowKind::Unknown;
      if (role && subrole && CFEqual(role, kAXWindowRole)) {
        if (CFEqual(subrole, kAXStandardWindowSubrole))
          kind = NativeRootWindowKind::Standard;
        else if (CFEqual(subrole, kAXDialogSubrole) || CFEqual(subrole, kAXSystemDialogSubrole))
          kind = NativeRootWindowKind::Dialog;
      }
      const auto modalValue = observed.get(3);
      const std::optional<bool> modal =
          modalValue && CFGetTypeID(modalValue) == CFBooleanGetTypeID()
              ? std::optional<bool>(CFBooleanGetValue(static_cast<CFBooleanRef>(modalValue)))
              : std::nullopt;
      const bool applicationParent = element(ancestor) && CFEqual(ancestor, app);
      if (!alive || !unrelatedApplicationWindow(kind, applicationParent, modal)) {
        reason = QString("Native window %1 is not unrelated (kind=%2, applicationParent=%3, modal=%4)")
                     .arg(number)
                     .arg(int(kind))
                     .arg(applicationParent)
                     .arg(modal ? (*modal ? "true" : "false") : "unknown");
        return false;
      }
      unrelated.push_back(number);
      siblingReferences.push_back(window);
      attributesTime +=
          std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - attributesStarted);
    }
    measured("classifyUs");
    durations.insert("windowIdsUs", qint64(idTime.count()));
    durations.insert("windowAttributesUs", qint64(attributesTime.count()));
    durations.insert("axWindows", qint64(CFArrayGetCount(array)));
    std::vector<std::uint32_t> classified = unrelated;
    classified.push_back(expected.id);
    NativeSurfaceInventoryCheck inspection{expected.id, finalInventory ? classified : before->ids, unrelated, visible};
    if (finalInventory) {
      // Classification is provisional: the final process snapshot must account
      // for every native source-process window. During discovery the preliminary
      // global list must also remain unchanged. Retained references substitute
      // only for discovery, never for this event's fresh AX/native observations.
      if (!inspection.finish(expected.id, classified, visible.value_or(std::vector<std::uint32_t>{})))
        return incomplete("Initial native inventory or AX classification is ambiguous");
    } else {
      const auto after = nativeWindowInventory(expected.pid);
      measured("inventoryAfterUs");
      if (!alive || !after || !inspection.finish(expected.id, after->ids))
        return incomplete("Native window inventory changed or contains an unclassified surface");
    }
    if (finalInventory) {
      // The caller performs the strict fresh focus/ancestry proof after its
      // window-state read, then joins the final inventory and source identity.
      // This provisional classification alone cannot authorize an event.
      *finalInventory = std::move(inspection);
    } else {
      CF<CFTypeRef> fresh(attribute(app, kAXFocusedUIElementAttribute));
      measured("finalFocusUs");
      if (!alive || !fresh || !CFEqual(fresh.get(), focused))
        return incomplete("Focused element changed while inspecting native windows");
    }
    reason = finalInventory ? "Native surface classification awaits the final per-input identity snapshot"
                            : "Every independent native window is the source or freshly proven unrelated";
    if (finalInventory && discovered) {
      if (reuseReferences) {
        *discovered = references;
      } else {
        // Dormant backing windows need no per-input lookup. A new visible window
        // will be unclassified in the final snapshot and deny the next event;
        // stale references cannot silently omit it or authorize another owner.
        CF<CFArrayRef> siblings(
            CFArrayCreate(nullptr, siblingReferences.data(), siblingReferences.size(), &kCFTypeArrayCallBacks)
        );
        if (siblings)
          *discovered = std::make_shared<SurfaceReferences>(siblings.get());
      }
    }
    return true;
  }
  std::shared_ptr<AttachedSurface>
  focusedChild(const Entry &parent, std::optional<NativeSurfaceInventoryCheck> *finalInventory = nullptr) const
  {
    const QPointer<NativeHost> alive(q);
    const auto expected = parent.identity;
    const Owner owner{parent.session.id, parent.session.epoch};
    const auto references = parent.surfaceReferences;
    CF<AXUIElementRef> retained(static_cast<AXUIElementRef>(CFRetain(parent.window)));
    const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!active || active.processIdentifier != expected.pid || launchTime(expected.pid) != expected.launch)
      return {};
    CF<AXUIElementRef> app(AXUIElementCreateApplication(expected.pid));
    AXUIElementSetMessagingTimeout(app.get(), 0.05f);
    CF<CFTypeRef> focused;
    if (!finalInventory) {
      focused = CF<CFTypeRef>(attribute(app.get(), kAXFocusedUIElementAttribute));
      if (!alive || !element(focused.get()))
        return {};
    }
    // No tree scan is needed when every independent native window is freshly
    // accounted for. Menus, popovers, tooltips, dialogs, sheets, missing AX
    // entries or a changing native inventory conservatively use the full scan.
    QString inventoryReason;
    std::shared_ptr<const SurfaceReferences> discovered;
    const bool completeInventory = noIndependentAttachedSurface(
        expected, retained.get(), app.get(), element(focused.get()), inventoryReason, finalInventory, references,
        &discovered
    );
    if (alive) {
      const auto *current = entry(owner.session, owner.epoch);
      if (current && current->identity.id == expected.id && current->identity.pid == expected.pid &&
          current->identity.launch == expected.launch) {
        if (!completeInventory)
          current->surfaceReferences.reset();
        else if (discovered)
          current->surfaceReferences = std::move(discovered);
      }
      if (current && (current->surfaceInventoryLogged != completeInventory ||
                      current->surfaceInventoryReasonLogged != inventoryReason)) {
        current->surfaceInventoryLogged = completeInventory;
        current->surfaceInventoryReasonLogged = inventoryReason;
        lifecycleDiagnostic(
            "Host", "input.surface-inventory", "observed", inventoryReason,
            {{"sourceWindowId", qint64(expected.id)}, {"fullTreeSearchRequired", !completeInventory}}
        );
      }
    }
    if (completeInventory || !alive)
      return {};
    // Deferred classification does not use an initial focus observation.
    // Its caller proves fresh focused-source ancestry after the window-state
    // read and before the final native inventory. An incomplete inventory
    // still takes the ordinary full child search using a fresh focus read.
    if (!focused)
      focused = CF<CFTypeRef>(attribute(app.get(), kAXFocusedUIElementAttribute));
    if (!alive || !element(focused.get()))
      return {};
    CF<CFTypeRef> cursor(CFRetain(focused.get()));
    std::shared_ptr<AttachedSurface> result;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
    unsigned childrenVisited = 0;
    const auto observe = [&](AXUIElementRef candidate, bool focusedPath, std::optional<WindowFamilyRole> role) {
      if (!candidate || CFEqual(candidate, retained.get()) || (!focusedPath && result))
        return;
      AXUIElementSetMessagingTimeout(candidate, 0.05f);
      if (!role || !attachedTo(candidate, retained.get(), expected.pid))
        return;
      CGWindowID window = 0;
      axWindowId(candidate, window);
      // Controls rendered inside the existing native window already appear in
      // its capture. Never invent a second destination for an HTML dialog.
      if (window == expected.id)
        return;
      if (!focusedPath) {
        const auto native = identity(window);
        if (!native || !native->onScreen || native->pid != expected.pid || native->launch != expected.launch)
          return; // AX may retain dormant menu descriptions after dismissal.
      }
      result = std::make_shared<AttachedSurface>();
      result->parent = owner;
      result->window = CF<AXUIElementRef>(static_cast<AXUIElementRef>(CFRetain(candidate)));
      result->role = *role;
      result->id = window;
    };
    for (unsigned depth = 0;
         alive && depth < 24 && element(cursor.get()) && std::chrono::steady_clock::now() < deadline; ++depth) {
      AXUIElementSetMessagingTimeout(element(cursor.get()), 0.05f);
      // All of these fields belong to this exact retained AX object. Read
      // them in one fresh round trip instead of interrupting the source app
      // separately for its role, children and parent on every scroll event.
      const auto observed = readNativeAttributes(
          element(cursor.get()), std::array{kAXRoleAttribute, kAXChildrenAttribute, kAXParentAttribute}
      );
      const auto role = observed.get(0);
      CF<CFTypeRef> subrole(
          !CFEqual(cursor.get(), retained.get()) && role && CFEqual(role, kAXWindowRole)
              ? attribute(element(cursor.get()), kAXSubroleAttribute)
              : nullptr
      );
      observe(element(cursor.get()), true, surfaceRole(role, subrole.get()));
      // Cocoa menus/help tags need not become AXFocusedUIElement. Inspect the
      // focused control's actual ancestors and their immediate AX children,
      // bounded to 64 nodes, and accept only a live independent native surface.
      CF<CFTypeRef> children(observed.copy(1));
      if (children && CFGetTypeID(children.get()) == CFArrayGetTypeID()) {
        const auto array = static_cast<CFArrayRef>(children.get());
        for (CFIndex i = 0;
             i < CFArrayGetCount(array) && childrenVisited++ < 64 && std::chrono::steady_clock::now() < deadline; ++i) {
          const auto child = element(CFArrayGetValueAtIndex(array, i));
          if (child && !CFEqual(child, retained.get()) && !result) {
            AXUIElementSetMessagingTimeout(child, 0.05f);
            observe(child, false, surfaceRole(child));
          }
        }
      }
      if (CFEqual(cursor.get(), retained.get()))
        break;
      CF<CFTypeRef> next(observed.copy(2));
      if (!element(next.get()) || CFEqual(next.get(), cursor.get()))
        break;
      cursor = std::move(next);
    }
    CF<CFTypeRef> fresh(attribute(app.get(), kAXFocusedUIElementAttribute));
    return alive && fresh && CFEqual(fresh.get(), focused.get()) ? result : nullptr;
  }
  bool familyBlocked(const Entry &e) const
  {
    const auto pendingBlocks = [](const Entry &item) {
      return item.pendingChild && WindowFamily{{}, 0, item.pendingChild->role, {}}.blocksParent();
    };
    if (pendingBlocks(e) || e.associatedReturn.blocked())
      return true;
    const Owner owner{e.session.id, e.session.epoch};
    for (const auto &[id, child] : entries) {
      if (!child->family || (!pendingBlocks(*child) && !child->family->blocksParent()))
        continue;
      auto parent = child->family->parent;
      for (unsigned depth = 0; depth < maxSessions; ++depth) {
        if (parent == owner)
          return true;
        const auto *item = entry(parent.session, parent.epoch);
        if (!item || !item->family)
          break;
        parent = item->family->parent;
      }
    }
    return false;
  }
  bool familyContains(Owner owner, Owner ancestor) const
  {
    for (unsigned depth = 0; depth < maxSessions; ++depth) {
      if (owner == ancestor)
        return true;
      const auto *e = entry(owner.session, owner.epoch);
      if (!e || !e->family)
        return false;
      owner = e->family->parent;
    }
    return false;
  }
  bool familyPresented(const Entry &e) const
  {
    auto owner = Owner{e.session.id, e.session.epoch};
    for (unsigned depth = 0; depth < maxSessions; ++depth) {
      const auto *ancestor = entry(owner.session, owner.epoch);
      if (!ancestor || !ancestor->visible || (depth && ancestor->session.phase != Phase::Remote))
        return false;
      if (!ancestor->family)
        return true;
      owner = ancestor->family->parent;
    }
    return false;
  }
  bool familyCurrent(const Entry &e, bool cleanup = false) const
  {
    if (!e.family)
      return true;
    const auto family = *e.family;
    const auto expected = e.identity;
    CF<AXUIElementRef> child(static_cast<AXUIElementRef>(CFRetain(e.window)));
    const auto *parent = entry(family.parent.session, family.parent.epoch);
    if (!parent ||
        (parent->session.phase != Phase::Remote && (!cleanup || parent->session.phase != Phase::Returning)) ||
        parent->identity.pid != expected.pid || parent->identity.launch != expected.launch)
      return false;
    const QPointer<NativeHost> alive(q);
    CF<AXUIElementRef> retainedParent(static_cast<AXUIElementRef>(CFRetain(parent->window)));
    CGWindowID childId = 0;
    pid_t childPid = 0;
    const auto native = identity(expected.id);
    return alive && native && (cleanup || native->onScreen) && native->pid == expected.pid &&
           native->launch == expected.launch && AXUIElementGetPid(child.get(), &childPid) == kAXErrorSuccess &&
           childPid == expected.pid && axWindowId(child.get(), childId) == kAXErrorSuccess && childId == expected.id &&
           surfaceRole(child.get()) == family.role && attachedTo(child.get(), retainedParent.get(), expected.pid) &&
           alive;
  }
  bool focusMatches(const Entry &e, bool cleanup = false, QJsonObject *diagnostic = nullptr) const
  {
    const auto denied = [&](const char *reason) {
      if (diagnostic)
        diagnostic->insert("reason", reason);
      return false;
    };
    if (familyBlocked(e))
      return denied("attached-family-blocked");
    if (!familyCurrent(e, cleanup))
      return denied("attached-family-not-current");
    CF<AXUIElementRef> app(AXUIElementCreateApplication(e.identity.pid));
    AXUIElementSetMessagingTimeout(app.get(), 0.05f);
    CF<CFTypeRef> focused(attribute(app.get(), kAXFocusedUIElementAttribute));
    if (!element(focused.get()))
      return denied("focused-element-unavailable");
    CF<CFTypeRef> top(attribute(element(focused.get()), kAXTopLevelUIElementAttribute));
    if (element(top.get()) && CFEqual(top.get(), e.window)) {
      CGWindowID focusedId = 0;
      if (axWindowId(element(focused.get()), focusedId) == kAXErrorSuccess && focusedId == e.identity.id)
        return true;
    }
    CF<CFTypeRef> cursor(focused ? CFRetain(focused.get()) : nullptr);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
    for (unsigned depth = 0; depth < 24 && element(cursor.get()) && std::chrono::steady_clock::now() < deadline;
         ++depth) {
      AXUIElementSetMessagingTimeout(element(cursor.get()), 0.05f);
      if (CFEqual(cursor.get(), e.window))
        return true;
      if (surfaceRole(element(cursor.get()))) {
        CGWindowID window = 0;
        if (axWindowId(element(cursor.get()), window) != kAXErrorSuccess || window != e.identity.id)
          return denied("focused-ancestry-has-another-surface");
      }
      CF<CFTypeRef> next(attribute(element(cursor.get()), kAXParentAttribute));
      if (!element(next.get()) || CFEqual(next.get(), cursor.get()))
        break;
      cursor = std::move(next);
    }
    // A child must appear in the exact focused UI ancestry. AXFocusedWindow
    // alone can name its parent even while the child consumes AppKit keys.
    if (e.family)
      return denied("attached-window-not-in-focused-ancestry");
    CF<CFTypeRef> window(attribute(app.get(), kAXFocusedWindowAttribute));
    if (!window)
      return denied("focused-window-unavailable");
    return CFEqual(window.get(), e.window) || denied("focused-window-is-another-window");
  }
  Owner familyRoot(Owner owner) const
  {
    for (unsigned depth = 0; depth < maxSessions; ++depth) {
      const auto *e = entry(owner.session, owner.epoch);
      if (!e || !e->family)
        return e ? owner : Owner{};
      owner = e->family->parent;
    }
    return {};
  }
  void returnFamilyWhenIdle(Owner owner)
  {
    if (!entry(owner.session, owner.epoch))
      return;
    if (callbackDepth) {
      QTimer::singleShot(10, q, [this, owner] { returnFamilyWhenIdle(owner); });
      return;
    }
    restore(owner.session, false);
  }
  void failFamily(Owner owner, QString reason)
  {
    const auto root = familyRoot(owner);
    auto *e = entry(root.session, root.epoch);
    if (!e || e->session.phase == Phase::Returning)
      return;
    e->session.beginReturn();
    // Retire outside any NativeHost callback that retains an Entry.
    QTimer::singleShot(0, q, [this, root, reason] {
      const QPointer<NativeHost> alive(q);
      if (!entry(root.session, root.epoch))
        return;
      if (callbackDepth) {
        QTimer::singleShot(10, q, [this, root] { returnFamilyWhenIdle(root); });
        return;
      }
      error(reason + "; returning the attached window family to the Mac");
      if (alive)
        restore(root.session, false);
    });
  }
  void completeChild(const std::shared_ptr<AttachedSurface> &candidate, SCShareableContent *content)
  {
    const auto admitted = lifecycle->admission();
    auto *parent = entry(candidate->parent.session, candidate->parent.epoch);
    if (!admitted || !parent || parent->pendingChild != candidate || parent->session.phase != Phase::Remote)
      return;
    if (!familyPresented(*parent)) {
      parent->pendingChild.reset();
      return;
    }
    const auto fresh = focusedChild(*parent);
    if (!fresh || fresh->id != candidate->id || !CFEqual(fresh->window.get(), candidate->window.get())) {
      parent->pendingChild.reset(); // It was dismissed before capture began.
      return;
    }
    const auto native = identity(candidate->id, nullptr, IdentityDetail::Full);
    const auto frame = bounds(candidate->window.get());
    SCWindow *shareable = nil;
    for (SCWindow *window in content.windows)
      if (window.windowID == candidate->id && window.owningApplication.processID == parent->identity.pid) {
        if (shareable) {
          shareable = nil;
          break;
        }
        shareable = window;
      }
    if (!native || !native->onScreen || native->pid != parent->identity.pid ||
        native->launch != parent->identity.launch || !frame || !sameGeometry(*frame, native->frame) || !shareable ||
        !sameGeometry(*frame, rect(shareable.frame)) || entries.size() >= maxSessions ||
        familyRelation == maxJsonInteger || !targetedPointerAvailable()) {
      failFamily(candidate->parent, "The exact attached surface cannot be captured and targeted independently");
      return;
    }
    auto child = std::make_unique<Entry>();
    child->identity = *native;
    child->window = static_cast<AXUIElementRef>(CFRetain(candidate->window.get()));
    child->shareable = shareable;
    do {
      child->session.id = QRandomGenerator::system()->generate64() & maxJsonInteger;
    } while (!child->session.id || entries.count(child->session.id));
    const auto root = familyRoot(candidate->parent);
    const auto *recoveryOwner = entry(root.session, root.epoch);
    if (!recoveryOwner || recoveryOwner->session.phase != Phase::Remote || !recoveryOwner->session.journaled) {
      failFamily(candidate->parent, "Attached surface lost its durable recovery owner");
      return;
    }
    child->session.prepareAttached(1, *frame, recoveryOwner->session);
    child->family = WindowFamily{
        candidate->parent,
        ++familyRelation,
        candidate->role,
        {frame->x - parent->session.source.x, frame->y - parent->session.source.y}
    };
    const Owner owner{child->session.id, child->session.epoch};
    const QPointer<NativeHost> alive(q);
    startCapture(std::move(child), admitted);
    if (!alive)
      return;
    parent = entry(candidate->parent.session, candidate->parent.epoch);
    if (!parent || parent->pendingChild != candidate)
      return;
    parent->pendingChild.reset();
    if (!entry(owner.session, owner.epoch))
      failFamily(candidate->parent, "Attached surface capture failed");
  }
  bool handleAssociatedChild(Owner owner, std::optional<NativeSurfaceInventoryCheck> *finalInventory = nullptr)
  {
    const SlowOperationDiagnostic timing("Host", "native.associated-child");
    if (!familiesEnabled)
      return handleLegacyAttachedChild(owner);
    auto *parent = entry(owner.session, owner.epoch);
    if (!parent || !lifecycle->admission() || destroying)
      return true;
    if (!familyPresented(*parent))
      return true;
    if (parent->session.phase == Phase::Returning || !familyCurrent(*parent))
      return true;
    if (parent->pendingChild)
      return familyBlocked(*parent);
    const auto candidate = focusedChild(*parent, parent->family ? nullptr : finalInventory);
    if (!candidate)
      return familyBlocked(*parent);
    for (const auto &[id, existing] : entries)
      if (existing->identity.id == candidate->id)
        return familyBlocked(*parent);
    parent->pendingChild = candidate; // Fence before revoking or any callback.
    const QPointer<NativeHost> alive(q);
    if (candidate->role != WindowFamilyRole::Tooltip)
      releases(owner, KeyboardRouteReason::FocusChanged);
    if (!alive)
      return true;
    parent = entry(owner.session, owner.epoch);
    if (!parent || parent->pendingChild != candidate)
      return true;
    if (!candidate->id || parent->session.phase != Phase::Remote) {
      failFamily(owner, "Attached surface has no independent capture identity");
      return true;
    }
    auto life = lifetime;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:YES
                               onScreenWindowsOnly:NO
                                 completionHandler:^(SCShareableContent *content, NSError *) {
                                   std::lock_guard lock(life->mutex);
                                   if (life->receiver)
                                     QMetaObject::invokeMethod(
                                         life->receiver,
                                         [this, candidate, content] { completeChild(candidate, content); },
                                         Qt::QueuedConnection
                                     );
                                 }];
    QTimer::singleShot(3000, q, [this, candidate] {
      const auto *e = entry(candidate->parent.session, candidate->parent.epoch);
      if (e && e->pendingChild == candidate)
        failFamily(candidate->parent, "Attached surface enumeration timed out");
    });
    const auto *current = entry(owner.session, owner.epoch);
    return !current || familyBlocked(*current);
  }
  bool handleLegacyAttachedChild(Owner owner)
  {
    const auto started = std::chrono::steady_clock::now();
    auto checkpoint = started;
    QJsonObject durations;
    const auto measured = [&](const char *stage) {
      const auto now = std::chrono::steady_clock::now();
      durations.insert(stage, qint64(std::chrono::duration_cast<std::chrono::microseconds>(now - checkpoint).count()));
      checkpoint = now;
    };
    const auto timing = qScopeGuard([&] {
      const auto elapsed =
          std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - started).count();
      if (elapsed >= 5000) {
        durations.insert("elapsedUs", qint64(elapsed));
        lifecycleDiagnostic("Host", "input.attached-window", "slow", "Attached window check timing", durations);
      }
    });
    if (QThread::currentThread() != q->thread())
      return false;
    const auto admitted = lifecycle->admission();
    auto *e = entry(owner.session, owner.epoch);
    if (!e)
      return false;
    if (e->associatedReturn.blocked())
      return true;
    if (!admitted || destroying || !e->visible || !e->window ||
        (e->session.phase != Phase::Preparing && e->session.phase != Phase::Remote))
      return false;
    const QPointer<NativeHost> alive(q);
    const auto fence = lifecycle;
    const NativeAssociatedParent parent{owner, e->identity.id, e->identity.pid, e->identity.launch};
    CF<AXUIElementRef> retained(static_cast<AXUIElementRef>(CFRetain(e->window)));
    const auto current = [&] {
      if (!alive || !fence->current(admitted))
        return false;
      const auto *item = alive->m_impl->entry(owner.session, owner.epoch);
      return item && !alive->m_impl->destroying && item->identity.id == parent.window &&
             item->identity.pid == parent.process && item->identity.launch == parent.birth &&
             CFEqual(item->window, retained.get()) && !item->associatedReturn.blocked() &&
             (item->session.phase == Phase::Preparing || item->session.phase == Phase::Remote);
    };
    if (!current() || launchTime(parent.process) != parent.birth)
      return false;
    measured("lifetimeUs");
    CF<AXUIElementRef> app(AXUIElementCreateApplication(parent.process));
    if (!current() || !app)
      return false;
    AXUIElementSetMessagingTimeout(app.get(), 0.25f);
    if (!current())
      return false;
    const auto element = [](CFTypeRef value) {
      return value && CFGetTypeID(value) == AXUIElementGetTypeID() ? static_cast<AXUIElementRef>(value) : nullptr;
    };
    CF<CFTypeRef> focused(attribute(app.get(), kAXFocusedUIElementAttribute));
    measured("focusedElementUs");
    if (!current() || !element(focused.get()))
      return false;
    const auto focusedAttributes =
        readNativeAttributes(element(focused.get()), std::array{kAXTopLevelUIElementAttribute, kAXRoleAttribute});
    CF<CFTypeRef> top(focusedAttributes.copy(0));
    measured("topLevelUs");
    if (!current())
      return false;
    if (!element(top.get()) || CFEqual(top.get(), retained.get())) {
      // Some apps focus the Sheet/Drawer itself. Its parent shortcut can then
      // name the Window; retain the explicitly typed focused object instead.
      CF<CFTypeRef> focusedRole(focusedAttributes.copy(1));
      measured("focusedRoleUs");
      if (!current() || !focusedRole || CFGetTypeID(focusedRole.get()) != CFStringGetTypeID() ||
          (!CFEqual(focusedRole.get(), kAXSheetRole) && !CFEqual(focusedRole.get(), kAXDrawerRole)))
        return false;
      top = CF<CFTypeRef>(CFRetain(focused.get()));
    }
    if (!element(top.get()) || CFEqual(top.get(), retained.get()))
      return false;
    CF<CFTypeRef> role(attribute(element(top.get()), kAXRoleAttribute));
    if (!current() || !role || CFGetTypeID(role.get()) != CFStringGetTypeID())
      return false;
    const auto kind = CFEqual(role.get(), kAXSheetRole)    ? NativeAssociatedRole::Sheet
                      : CFEqual(role.get(), kAXDrawerRole) ? NativeAssociatedRole::Drawer
                                                           : NativeAssociatedRole::Other;
    if (kind == NativeAssociatedRole::Other)
      return false;
    // Merely inspecting an AX element cannot return a window or admit input.
    // Do the expensive permission/foreground/WindowServer join only after an
    // actual Sheet/Drawer candidate exists. Both exact identity observations
    // and the final focus/foreground rechecks still precede the return fence.
    if (!AXIsProcessTrusted() || !current())
      return false;
    const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!current() || !active || active.processIdentifier != parent.process)
      return false;
    const auto native = identity(parent.window);
    if (!current() || !native || native->pid != parent.process || native->launch != parent.birth)
      return false;
    // Apple's AXAttributeConstants.h specifies AXWindow as the attached Window
    // parent of a Sheet/Drawer, while AXTopLevelUIElement names that child. A
    // matching process alone is never sufficient to return an exported window.
    CF<CFTypeRef> attached(attribute(element(top.get()), kAXWindowAttribute));
    if (!current() || !element(attached.get()) || !CFEqual(attached.get(), retained.get()))
      return false;
    for (const auto item : {element(focused.get()), element(top.get()), element(attached.get())}) {
      pid_t pid = 0;
      if (AXUIElementGetPid(item, &pid) != kAXErrorSuccess || !current() || pid != parent.process)
        return false;
    }
    CF<CFTypeRef> freshFocus(attribute(app.get(), kAXFocusedUIElementAttribute));
    if (!current() || !freshFocus || !CFEqual(freshFocus.get(), focused.get()))
      return false;
    CF<CFTypeRef> freshParent(attribute(element(top.get()), kAXWindowAttribute));
    if (!current() || !freshParent || !CFEqual(freshParent.get(), retained.get()))
      return false;
    const auto freshNative = identity(parent.window);
    if (!current() || !freshNative || freshNative->pid != parent.process || freshNative->launch != parent.birth)
      return false;
    const auto freshActive = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!current() || !freshActive || freshActive.processIdentifier != parent.process)
      return false;
    e = entry(owner.session, owner.epoch);
    const NativeAssociatedEvidence evidence{{owner, native->id, native->pid, native->launch}, kind, true, true};
    if (!e || !e->associatedReturn.observe(parent, evidence))
      return false;
    // Fence first, before queueing restoration or invoking any user callback.
    // Existing owned releases can still run, but there is no new focus/input,
    // clipboard, capture relocation or re-export for this session incarnation.
    e->session.beginReturn();
    QTimer::singleShot(0, q, [this, parent] { completeAssociatedReturn(parent); });
    releases(owner, KeyboardRouteReason::FocusChanged);
    if (alive)
      error(
          kind == NativeAssociatedRole::Sheet
              ? "Attached macOS sheet interaction is unsupported remotely; returning its exact parent to the Mac"
              : "Attached macOS drawer interaction is unsupported remotely; returning its exact parent to the Mac"
      );
    return true;
  }
  bool qtInputEmpty() const
  {
    return ledger.size() == 0 && keys.empty() &&
           std::all_of(entries.begin(), entries.end(), [](const auto &item) { return item.second->buttons.empty(); });
  }
  bool quiesceKeyboard(const KeyboardRouteBinding &binding)
  {
    return keyboardAdmission.quiesce(
        binding, keyboardRouteCandidate(binding.owner.session, binding.owner.epoch, binding.generation, binding.scope),
        qtInputEmpty()
    );
  }
  bool keyboardRouteQuiesced(const KeyboardRouteBinding &binding) const
  {
    return keyboardAdmission.quiesced(
        binding, keyboardRouteCandidate(binding.owner.session, binding.owner.epoch, binding.generation, binding.scope),
        qtInputEmpty()
    );
  }
  bool keyboardRouteFenced(const KeyboardRouteBinding &binding) const
  {
    return QThread::currentThread() == q->thread() && !destroying && !callbackDepth && lifecycle->admission() &&
           keyboardAdmission.fenced(binding, qtInputEmpty());
  }
  bool originalInputPending(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch) const
  {
    if (QThread::currentThread() != q->thread() || destroying || callbackDepth || originalCleanupFailed ||
        !lifecycle->admission() || binding.scope != ForwardingScope::All ||
        !originalInput.current(binding, captureEpoch) || !originalTarget || originalTarget->binding != binding ||
        !keyboardAdmission.fenced(binding, qtInputEmpty()))
      return false;
    const auto *e = entry(binding.owner.session, binding.owner.epoch);
    return e && e->visible && e->session.phase == Phase::Remote && !familyBlocked(*e) &&
           e->session.geometry == binding.geometry && focusOwnerRequest == binding.focusRequest &&
           focusOwnerRevision == binding.focusRevision && focusOwner == binding.owner &&
           focus.permits(binding.owner, binding.focusRevision) && e->capture && !e->capture->stopped &&
           !e->capture->failurePending && CFEqual(e->window, originalTarget->window.get()) &&
           sameGeometry(e->session.source, originalTarget->frame);
  }
  bool originalInputCurrent(
      const KeyboardRouteBinding &binding, std::uint64_t captureEpoch, bool inspectAssociated = false
  ) const
  {
    const auto started = std::chrono::steady_clock::now();
    auto candidateFinished = started;
    auto identityFinished = started;
    const auto timing = qScopeGuard([&] {
      const auto now = std::chrono::steady_clock::now();
      const auto micros = [](auto duration) {
        return qint64(std::chrono::duration_cast<std::chrono::microseconds>(duration).count());
      };
      if (now - started >= std::chrono::milliseconds(5))
        lifecycleDiagnostic(
            "Host", "input.native-authority", "slow", "Original input native authority check timing",
            {{"elapsedUs", micros(now - started)},
             {"candidateUs", micros(candidateFinished - started)},
             {"identityUs", micros(identityFinished - candidateFinished)}}
        );
    });
    const auto admitted = lifecycle->admission();
    if (!admitted || QThread::currentThread() != q->thread() || destroying || callbackDepth || originalCleanupFailed ||
        binding.scope != ForwardingScope::All || !originalInput.current(binding, captureEpoch) || !originalTarget ||
        originalTarget->binding != binding)
      return false;
    QPointer<NativeHost> alive(q);
    const auto target = originalTarget;
    Rect frame;
    std::optional<NativeSurfaceInventoryCheck> finalInventory;
    const auto candidate = keyboardRouteCandidate(
        binding.owner.session, binding.owner.epoch, binding.generation, ForwardingScope::All, &frame, inspectAssociated,
        &finalInventory
    );
    candidateFinished = identityFinished = std::chrono::steady_clock::now();
    if (!alive || !keyboardAdmission.quiesced(binding, candidate, qtInputEmpty()))
      return false;
    // Titles and bundle metadata cannot authorize delivery. Avoid the unused
    // LaunchServices lookup while retaining the exact WindowServer ID, PID,
    // process birth and bounds reads for each authority check.
    std::optional<WindowIdentity> current;
    if (finalInventory) {
      // This is later than both the AX classification and candidate checks.
      // A single fresh public snapshot supplies the final inventory AND exact
      // source ID/PID/bounds; process birth is read from the live process next.
      // A popup, missing source, duplicate ID or changed inventory denies input.
      const auto final = nativeWindowInventory(target->identity.pid);
      if (final && finalInventory->finish(target->identity.id, final->ids, final->allIds))
        current = final->source(target->identity.id);
      else if (alive)
        if (const auto *item = entry(binding.owner.session, binding.owner.epoch))
          item->surfaceReferences.reset();
    } else {
      current = identity(target->identity.id, nullptr, IdentityDetail::Authority);
    }
    identityFinished = std::chrono::steady_clock::now();
    if (!alive)
      return false;
    const auto *e = entry(binding.owner.session, binding.owner.epoch);
    return lifecycle->current(admitted) && originalTarget == target && originalInput.current(binding, captureEpoch) &&
           current && e && e->capture && !e->capture->stopped && !e->capture->failurePending &&
           CFEqual(e->window, target->window.get()) && current->pid == target->identity.pid &&
           current->launch == target->identity.launch && sameGeometry(frame, target->frame) &&
           sameGeometry(current->frame, target->frame) && sameGeometry(e->session.source, target->frame);
  }
  bool establishOriginalInput(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch)
  {
    const auto admitted = lifecycle->admission();
    if (!admitted || QThread::currentThread() != q->thread() || destroying || callbackDepth || originalCleanupFailed ||
        !captureEpoch || binding.scope != ForwardingScope::All)
      return false;
    if (originalInput.binding())
      return originalInputCurrent(binding, captureEpoch, true);
    QPointer<NativeHost> alive(q);
    // Staging the retained target grants no input. The full native check below
    // validates it before success; repeating that AX walk here stalls cutover.
    if (!keyboardRouteFenced(binding) || !alive)
      return false;
    const auto *e = entry(binding.owner.session, binding.owner.epoch);
    if (!e || !e->window || !eventSource || !targetedPointerAvailable() || !lifecycle->current(admitted))
      return false;
    auto target = std::make_shared<OriginalTarget>(binding, captureEpoch, *e);
    if (!originalInput.establish(binding, captureEpoch))
      return false;
    originalTarget = std::move(target);
    if (originalInputCurrent(binding, captureEpoch, true) && lifecycle->current(admitted))
      return true;
    if (alive)
      revokeOriginalInput(binding);
    return false;
  }
  void revokeOriginalInput(const KeyboardRouteBinding &binding)
  {
    const auto target = originalTarget;
    const auto cleanup = originalInput.revoke(binding);
    if (!cleanup)
      return;
    if (inputWatchdog)
      inputWatchdog->clear();
    originalTarget.reset();
    if (!target || target->binding != binding)
      return;
    // The endpoint is already dead before any native cleanup. Its retained AX
    // object/process birth names the destination. AppKit routes keyboard input
    // through its key window despite an event's window annotation, so a key
    // release also requires that exact original window to remain focused.
    // https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/EventArchitecture/EventArchitecture.html
    // Never redirect cleanup or raise/refocus a window to make it possible.
    const auto timestamp = std::max(cleanup->timestamp, localInputMonotonicNs());
    const auto postCleanup = [&](const OriginalInputRelease *release, const OriginalInputRecord *scroll) {
      bool missing = false;
      const auto current = identity(target->identity.id, &missing);
      if (missing || (current && (current->pid != target->identity.pid || current->launch != target->identity.launch)))
        return true; // The original recipient is gone, never send to its replacement.
      const auto frame = bounds(target->window.get());
      if (!current || !frame || !closeEnough(*frame, current->frame) || !AXIsProcessTrusted() ||
          launchTime(target->identity.pid) != target->identity.launch)
        return false;
      const bool keyboard = release && std::holds_alternative<OriginalInputKey>(release->press.payload);
      const auto keyDestinationCurrent = [&] {
        if (!keyboard)
          return true;
        const auto *owner = entry(target->binding.owner.session, target->binding.owner.epoch);
        return owner && focusMatches(*owner, true);
      };
      if (!keyDestinationCurrent())
        return false;
      const Point point{
          std::clamp(cleanup->point.x, 0.0, std::nextafter(frame->width, 0.0)),
          std::clamp(cleanup->point.y, 0.0, std::nextafter(frame->height, 0.0))
      };
      const auto global = CGPointMake(frame->x + point.x, frame->y + point.y);
      CF<CGEventRef> raw;
      std::int64_t number = 0;
      int clicks = 0;
      if (release) {
        raw = CF<CGEventRef>(createOriginalInputRelease(*release, timestamp, global, eventSource));
        if (const auto *button = std::get_if<OriginalInputButton>(&release->press.payload)) {
          number = target->buttons[button->button];
          clicks = int(button->clickCount);
        }
      } else {
        auto ending = *scroll;
        ending.sourceTimestampNs = timestamp;
        raw = CF<CGEventRef>(createOriginalInputEvent(ending, global, eventSource));
      }
      CF<CGEventRef> event(
          targetedOriginalInputEvent(raw.get(), eventSource, target->identity.id, *frame, point, number, clicks)
      );
      if (!event || !AXIsProcessTrusted() || launchTime(target->identity.pid) != target->identity.launch ||
          !keyDestinationCurrent())
        return false;
      CGEventPostToPid(target->identity.pid, event.get());
      return true;
    };
    bool complete = true;
    if (cleanup->scroll)
      complete = postCleanup(nullptr, &*cleanup->scroll);
    for (const auto &release : cleanup->releases)
      complete = postCleanup(&release, nullptr) && complete;
    if (!complete) {
      // Never reopen Qt acquisition over a native press whose release could
      // not be verified/submitted. Restart/recovery remains available.
      originalCleanupFailed = true;
      // Report after cleanup callers have unwound: onError may destroy the
      // host or initiate another restore, but the safety latch is immediate.
      const QPointer<NativeHost> alive(q);
      QTimer::singleShot(0, q, [alive] {
        if (alive)
          alive->m_impl->error("Original-input owner release could not be submitted; input admission remains closed");
      });
    }
  }
  bool deliverOriginalInput(
      const KeyboardRouteBinding &binding, const OriginalInputRecord &record, const LocalInputMappedPoint &point
  )
  {
    const auto started = std::chrono::steady_clock::now();
    auto constructed = started, authorized = started, submitted = started;
    const auto timing = qScopeGuard([&] {
      const auto finished = std::chrono::steady_clock::now();
      const auto us = [](auto duration) {
        return qint64(std::chrono::duration_cast<std::chrono::microseconds>(duration).count());
      };
      if (finished - started >= std::chrono::milliseconds(5))
        lifecycleDiagnostic(
            "Host", "input.delivery-timing", "slow", "Original input construction, validation and submission timing",
            {{"elapsedUs", us(finished - started)},
             {"constructionUs", us(constructed - started)},
             {"authorityUs", us(authorized - constructed)},
             {"postUs", us(submitted - authorized)},
             {"completionUs", us(finished - submitted)}}
        );
    });
    const auto admitted = lifecycle->admission();
    if (!admitted || QThread::currentThread() != q->thread() || !originalInput.current(binding, record.epoch))
      return false;
    QPointer<NativeHost> alive(q);
    const auto deny = [&](const char *reason) {
      lifecycleDiagnostic(
          "Host", "input.native-delivery", "denied", reason,
          {{"routeGeneration", QString::number(binding.generation)},
           {"receiptRemainingUs", qint64(point.deadlineNs) / 1000 - qint64(localInputMonotonicNs()) / 1000}}
      );
      if (alive)
        revokeOriginalInput(binding);
      return false;
    };
    const auto target = originalTarget;
    // Constructing a pending event grants no input. The retained target only
    // supplies construction data; fresh native authority is checked below,
    // immediately before posting. Repeated AX walks here consume the receipt.
    if (!target || target->binding != binding || !lifecycle->current(admitted))
      return deny("Retained native target is no longer current");
    const auto requestedQos = qos_class_self();
    const InputScheduling scheduling;
    const bool firstDelivery = !std::exchange(target->deliveryLogged, true);
    const auto trace = [&](const char *state) {
      if (firstDelivery)
        lifecycleDiagnostic(
            "Host", "input.native-first-delivery", state, "First original input native delivery",
            {{"routeGeneration", QString::number(binding.generation)},
             {"captureSequence", QString::number(record.sequence)},
             {"payloadKind", int(record.payload.index())},
             {"requestedThreadQos", int(requestedQos)},
             {"interactiveScheduling", scheduling.active()},
             {"receiptRemainingUs", qint64(point.deadlineNs) / 1000 - qint64(localInputMonotonicNs()) / 1000}}
        );
    };
    trace("received");
    const auto prepared = originalInput.prepare(binding, record, point, target->frame.width, target->frame.height);
    if (!prepared)
      return deny("Native input state or mapped receipt refused preparation");
    std::int64_t number = 0;
    int clicks = 0;
    std::optional<std::uint8_t> buttonSlot;
    bool buttonDown = false;
    if (const auto *button = std::get_if<OriginalInputButton>(&record.payload)) {
      buttonSlot = button->button;
      buttonDown = button->down;
      if (buttonDown && mouseSequence == std::numeric_limits<std::int64_t>::max())
        return deny("Native button identity exhausted");
      number = buttonDown ? mouseSequence + 1 : target->buttons[*buttonSlot];
      clicks = int(button->clickCount);
    } else if (const auto *motion = std::get_if<OriginalInputMotion>(&record.payload);
               motion && motion->dragButton < originalInputButtonCount) {
      number = target->buttons[motion->dragButton];
      clicks = int(std::get<OriginalInputButton>(prepared->press->payload).clickCount);
    }
    CF<CGEventRef> event;
    if (prepared->posts) {
      CF<CGEventRef> raw(createOriginalInputEvent(
          record, CGPointMake(target->frame.x + point.x, target->frame.y + point.y), eventSource
      ));
      event = CF<CGEventRef>(targetedOriginalInputEvent(
          raw.get(), eventSource, target->identity.id, target->frame, {point.x, point.y}, number, clicks
      ));
      if (!event)
        return deny("Original event construction failed");
    }
    constructed = authorized = submitted = std::chrono::steady_clock::now();
    // Native identity/focus reads may block. The receipt is never renewed by
    // them; recheck it and the pending exact owner immediately before posting.
    // Preflight only admits preparation under the exact established local
    // fence. All fresh native identity/focus/geometry and associated-surface
    // observations happen here, once, after construction and before posting.
    if (!originalInputCurrent(binding, record.epoch, true) || !alive || !liveLocalInputMappedPoint(point) ||
        originalTarget != target || !originalInput.pending(prepared->token) || !lifecycle->current(admitted))
      return deny("Fresh native authority or mapped receipt changed before submission");
    authorized = submitted = std::chrono::steady_clock::now();
    trace("authorized");
    if (prepared->posts)
      CGEventPostToPid(target->identity.pid, event.get());
    submitted = std::chrono::steady_clock::now();
    // CGEventPostToPid is a synchronous submission and runs no application/Qt
    // callbacks. Record the submitted press before any further native queries.
    if (!originalInput.submitted(prepared->token))
      return deny("Native submission no longer owns its pending record");
    trace("submitted");
    if (const auto *key = std::get_if<OriginalInputKey>(&record.payload);
        key && key->transition == OriginalKeyTransition::Repeat && !target->repeatLogged) {
      target->repeatLogged = true;
      lifecycleDiagnostic(
          "Host", "input.native-repeat", "submitted", "First repeat submitted for this input owner",
          {{"routeGeneration", QString::number(binding.generation)},
           {"captureSequence", QString::number(record.sequence)}}
      );
    }
    if (buttonSlot) {
      target->buttons[*buttonSlot] = buttonDown ? number : 0;
      if (buttonDown)
        mouseSequence = number;
    }
    // Submission cannot dispatch Qt callbacks. Keep the lifetime/owner/deadline
    // checks without a second blocking native walk after the event was sent.
    if (!liveLocalInputMappedPoint(point) || originalTarget != target ||
        !originalInput.current(binding, record.epoch) || !lifecycle->current(admitted))
      return deny("Native submission lost its lifetime, owner, or receipt");
    inputWatchdog->completed(binding, record.epoch);
    return true;
  }
  bool inputCoversNativeWatchdog(Owner owner) const
  {
    const auto target = originalTarget;
    const auto *e = entry(owner.session, owner.epoch);
    return inputWatchdog && target && target->binding.owner == owner && e && !e->family && !e->pendingChild &&
           !e->relocating && !e->holdingPending && originalInputPending(target->binding, target->captureEpoch) &&
           inputWatchdog->covered(target->binding, target->captureEpoch);
  }
  bool preparationOwnsNativeObservation(Owner owner) const
  {
    const auto *e = entry(owner.session, owner.epoch);
    // These transactions cannot enable input. Display creation re-enters
    // ready(), and relocation verifies fresh native identity/frame/paint both
    // before mutation and before commit, under their existing deadlines.
    // Do not run a second WindowServer/AX walk on the input thread while
    // those observations are pending.
    return e && e->session.phase == Phase::Preparing && !e->family &&
           (e->holdingPending || (e->relocating && (e->placement || e->windowObservation)));
  }
  static bool awaitingDragReleaseFrame(const Entry &e)
  {
    // A provisional drag owns only a single-window stream. It cannot admit
    // input, adopt a child or move the source until the real up and the
    // subsequent native frame observation. ready() checks the full inventory
    // then, before reserving a commit.
    return e.windowDrag && e.session.phase == Phase::Preparing && !e.dragReleaseFrameObserved && !e.family &&
           !e.pendingChild && !e.moved && !e.relocating && !e.holdingPending;
  }
  void invalidateKeyboard(KeyboardRouteReason reason, std::optional<Owner> owner = std::nullopt)
  {
    if (const auto binding = originalInput.binding(); binding && (!owner || binding->owner == *owner))
      revokeOriginalInput(*binding);
    const auto binding = keyboardAdmission.invalidate(owner);
    if (binding && !destroying && q->onKeyboardRouteInvalidated) {
      CallbackScope scope(*this);
      const auto callback = q->onKeyboardRouteInvalidated;
      callback(*binding, reason);
    }
  }
  static std::optional<MacWindowFrame> windowFrame(AXUIElementRef window, Rect source)
  {
    // Ask the exact window, not the frontmost app. A custom title bar with
    // no standard controls must never acquire synthetic close targets.
    const auto attrs = readNativeAttributes(
        window,
        std::array<CFStringRef, 6>{
            kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, kAXTitleUIElementAttribute,
            CFSTR("AXToolbar"), kAXSubroleAttribute
        }
    );
    if (!attrs.get(5) || !CFEqual(attrs.get(5), kAXStandardWindowSubrole))
      return {};
    MacWindowFrame result;
    const auto relative = [source](Rect r) {
      return QRect(qRound(r.x - source.x), qRound(r.y - source.y), qRound(r.width), qRound(r.height));
    };
    for (int i = 0; i < MacWindowFrame::Count; ++i) {
      auto button = element(attrs.get(i));
      if (!button)
        return {};
      auto box = bounds(button);
      if (!box)
        return {};
      result.controls[i] = relative(*box);
      CF<CFTypeRef> enabled(attribute(button, kAXEnabledAttribute));
      if (enabled && CFEqual(enabled.get(), kCFBooleanTrue))
        result.enabled |= 1 << i;
    }
    if (attrs.get(4) || result.height() > 36) {
      const auto label = element(attrs.get(3));
      const auto box = label ? bounds(label) : std::nullopt;
      if (!box)
        return {};
      result.title = relative(*box);
    }
    if (@available(macOS 26.0, *))
      result.radius = 16;
    else
      result.radius = 10;
    return result.valid({source.width, source.height}) ? std::optional(result) : std::nullopt;
  }

  QJsonObject metadata(const Entry &e) const
  {
    const auto root = familyRoot({e.session.id, e.session.epoch});
    const auto *source = entry(root.session, root.epoch);
    QJsonObject result{
        {"title", e.identity.title.left(512)},
        {"windowId", double(e.identity.id)},
        {"width", qRound(e.session.source.width)},
        {"height", qRound(e.session.source.height)},
        {"pixelWidth", e.pixelWidth},
        {"pixelHeight", e.pixelHeight},
        {"geometry", double(e.session.geometry)},
        {"codec", "h264"},
        {"phase", e.session.phase == Phase::Remote ? "remote" : "preparing"},
        {"sourceVisible", source ? !source->moved : !e.moved},
        {"windowDrag", e.windowDrag ? double(e.windowDrag->binding().drag) : 0},
        {"dragAnchorX", e.dragAnchor.x()},
        {"dragAnchorY", e.dragAnchor.y()},
        {"resizeRequest", double(e.resizeRequest)},
        {"hardwareEncoder", e.capture && e.capture->hardware.load()}
    };
    if (e.family)
      result.insert("family", windowFamilyJson(*e.family));
    if (e.macFrame) {
      const auto size = QSizeF(e.session.source.width, e.session.source.height);
      auto frame = *e.macFrame;
      // A unified title can span almost the entire width. Keep its hit
      // region inside the new source when the user narrows the viewer.
      if (frame.title)
        frame.title = frame.title->intersected(QRect(QPoint(), size.toSize()));
      if (frame.valid(size)) {
        result.insert("macFrame", frame.json());
        result.insert("macButtonAtlas", QString::fromLatin1(e.buttonPixels.toBase64()));
      }
    }
    return result;
  }
  void opened(const Entry &e)
  {
    if (lifecycle->admission() && q->onOpened) {
      CallbackScope scope(*this);
      q->onOpened(e.session.id, e.session.epoch, metadata(e));
    }
  }
  QJsonObject journalRecord(const Entry &e) const
  {
    return {
        {"windowId", double(e.identity.id)},
        {"pid", e.identity.pid},
        {"launch", double(e.identity.launch)},
        {"bundle", e.identity.bundle},
        {"title", e.identity.title},
        {"original", json(e.session.original)},
        {"session", double(e.session.id)},
        {"epoch", double(e.session.epoch)},
        {"restoreRequired", e.sourceTransaction->journalRestoreRequired()}
    };
  }
  bool writeJournal()
  {
    QJsonArray records = recovery;
    for (const auto &[id, e] : entries)
      if (e->session.journaled)
        records.append(journalRecord(*e));
    QString diagnostic;
    if (!persistJournal(journalPath, records, &diagnostic)) {
      error(std::move(diagnostic));
      return false;
    }
    return true;
  }
  void recoverJournal()
  {
    if (recovered)
      return;
    QFile file(journalPath);
    if (!file.exists()) {
      recovered = true;
      return;
    }
    if (!file.open(QIODevice::ReadOnly) || file.size() > maxJournalBytes) {
      error("Cannot read window recovery journal; export disabled");
      return;
    }
    QJsonParseError parse;
    const auto document = QJsonDocument::fromJson(file.readAll(), &parse);
    if (parse.error != QJsonParseError::NoError || !document.isObject() || document["version"].toInt() != 1 ||
        !document["windows"].isArray() || document["windows"].toArray().size() > maxSessions * 2) {
      error("Invalid window recovery journal; preserve it and recover windows manually before exporting");
      return;
    }
    const auto records = document["windows"].toArray();
    recovery = {};
    for (const auto &value : records) {
      const auto record = value.toObject();
      const auto id = integer(record["windowId"], UINT32_MAX), pid = integer(record["pid"], INT_MAX),
                 launch = integer(record["launch"]);
      const auto original = rect(record["original"].toObject());
      const auto restoreRequired = nativeJournalRestoreRequired(record);
      const auto savedSession = integer(record["session"]), savedEpoch = integer(record["epoch"]);
      if (!id || !*id || !pid || !*pid || !launch || !*launch || !original.valid() || !restoreRequired ||
          (!*restoreRequired && (!savedSession || !*savedSession || !savedEpoch || !*savedEpoch))) {
        recovery.append(value);
        error("Recovery journal contains an invalid window entry; export disabled");
        continue;
      }
      // A durable untouched preparation has never owned native placement or
      // remote input. Retire only its record; do not query/move/raise the source
      // or disturb a local drag that continued after this host exited.
      if (!*restoreRequired)
        continue;
      if (!AXIsProcessTrusted()) {
        recovery.append(value);
        error("Accessibility permission is required to restore journaled windows; grant it and rerun --recover");
        continue;
      }
      bool missing = false;
      auto current = identity(CGWindowID(*id), &missing);
      // An exited process/window needs no restoration. Never move a replacement
      // process merely because it reused the saved PID or window number.
      if (missing || (current && (current->pid != pid_t(*pid) || current->launch != qint64(*launch))))
        continue;
      if (!current) {
        recovery.append(value);
        error("Cannot verify a journaled window's identity; recovery entry retained");
        continue;
      }
      CF<AXUIElementRef> window(matchAX(*current));
      const auto destination = recoverFrame(original);
      if (!window || !destination || !setBounds(window.get(), *destination, {}, "source.recover-place")) {
        recovery.append(value);
        error(QString("Could not restore %1; recovery journal retained").arg(record["title"].toString()));
      } else
        AXUIElementPerformAction(window.get(), kAXRaiseAction);
    }
    // A failed durable rewrite must remain a failed --recover result. Retrying
    // the original journal is safe even if some of its windows already moved.
    recovered = writeJournal();
  }
  void queueLifecycleRestore()
  {
    // Owner-thread/event-tap path: no mutex, native queries, I/O or waits.
    if (lifecycle->cleanup() && lifecycle->claimQueue() &&
        !QMetaObject::invokeMethod(q, [this] { restoreLifecycle(); }, Qt::QueuedConnection))
      lifecycle->releaseQueue();
  }
  void restoreLifecycle()
  {
    const auto fence = lifecycle;
    const auto ticket = fence->cleanup();
    const QPointer<NativeHost> alive(q);
    if (ticket) {
      restoreAll(KeyboardRouteReason::AuthorityLost);
      if (!alive) {
        fence->releaseQueue();
        return;
      }
      // A failed original release or unresolved restoration never reopens
      // admission merely because the desktop became active again.
      if (entries.empty() && recovery.isEmpty() && recovered && !originalCleanupFailed && writeJournal() && alive)
        fence->complete(ticket);
    }
    fence->releaseQueue();
    // A notification during restoration needs fresh cleanup. Failure of this
    // same ticket stays closed without spinning an unbounded retry queue.
    if (alive && fence->cleanup() && fence->cleanup() != ticket)
      queueLifecycleRestore();
  }
  void installSafetyHooks()
  {
    auto life = lifetime;
    auto fence = lifecycle;
    auto notify = ^(NativeHostLifecycle::Event event) {
      // Do this before acquiring the enqueue/destruction mutex. Even a busy
      // owner thread immediately loses its old admission/relocation token.
      fence->signal(event);
      if (!fence->claimQueue())
        return;
      std::lock_guard lock(life->mutex);
      if (!life->receiver ||
          !QMetaObject::invokeMethod(
              life->receiver, [owner = life->receiver] { owner->m_impl->restoreLifecycle(); }, Qt::QueuedConnection
          ))
        fence->releaseQueue();
    };
    auto center = NSWorkspace.sharedWorkspace.notificationCenter;
    sleepObserver = [center addObserverForName:NSWorkspaceWillSleepNotification
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *) {
                                      notify(NativeHostLifecycle::Event::Sleep);
                                    }];
    wakeObserver = [center addObserverForName:NSWorkspaceDidWakeNotification
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *) {
                                     notify(NativeHostLifecycle::Event::Wake);
                                   }];
    sessionObserver = [center addObserverForName:NSWorkspaceSessionDidResignActiveNotification
                                          object:nil
                                           queue:nil
                                      usingBlock:^(NSNotification *) {
                                        notify(NativeHostLifecycle::Event::Deactivate);
                                      }];
    activeObserver = [center addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification
                                         object:nil
                                          queue:nil
                                     usingBlock:^(NSNotification *) {
                                       notify(NativeHostLifecycle::Event::Activate);
                                     }];
    installTap();
  }
  void installTap()
  {
    if (tap || !AXIsProcessTrusted())
      return;
    tap = CGEventTapCreate(
        kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, CGEventMaskBit(kCGEventKeyDown),
        emergency, this
    );
    if (!tap) {
      error("Emergency restore hotkey unavailable; use --recover or disconnect to restore windows");
      return;
    }
    tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (tapSource)
      CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
  }
  static CGEventRef emergency(CGEventTapProxy, CGEventType type, CGEventRef event, void *context)
  {
    auto *self = static_cast<Impl *>(context);
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
      if (self->tap)
        CGEventTapEnable(self->tap, true);
      return event;
    }
    if (type != kCGEventKeyDown || CGEventGetIntegerValueField(event, kCGEventSourceUserData) == syntheticEventTag)
      return event;
    const auto modifiers = CGEventGetFlags(event);
    const auto required = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) == kVK_Escape &&
        (modifiers & required) == required) {
      // No AX calls, I/O, or waits in an event tap.
      self->lifecycle->signal(NativeHostLifecycle::Event::Emergency);
      self->queueLifecycleRestore();
    }
    return event;
  }
  static bool capturable(SCWindow *window)
  {
    return window.windowLayer == 0 && window.owningApplication && window.owningApplication.processID != getpid() &&
           window.frame.size.width >= 32 && window.frame.size.height >= 32;
  }
  // While approaching, read only the overlap already hidden by the
  // verified rising window. The top rows wait for the real pinned frame.
  // A sideways move or changed output discards the unmatched region.
  std::unique_ptr<NativeDragSlice> sliceFor(SCWindow *source, const Rect &r, bool approaching)
  {
    if (!source || !titlebarOutputs || !r.valid() || r.width > 4096 || r.height > 2160)
      return {};
    const QRect current(qRound(r.x), qRound(r.y), qRound(r.width), qRound(r.height));
    for (const auto &output : *titlebarOutputs) {
      const auto &b = output.bounds;
      const QRect physical(qRound(b.x), qRound(b.y), qRound(b.width), qRound(b.height));
      if (!physical.contains(current) || current.y() - physical.y() > (approaching ? 170 : 100))
        continue;
      QRect frame = current;
      if (approaching) {
        bool located = false;
        for (NSScreen *screen in NSScreen.screens) {
          if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] != output.displayId)
            continue;
          const auto visible = returnWorkArea(b, rect(screen.frame), rect(screen.visibleFrame));
          if (visible && qRound(visible->y) <= current.y()) {
            frame.moveTop(qRound(visible->y));
            located = true;
          }
          break;
        }
        if (!located || !physical.contains(frame))
          return {};
      }
      const auto area = physical.intersected(frame.adjusted(-18, 0, 18, 24));
      for (SCDisplay *display in captureOutputs) {
        if (display.displayID != output.displayId ||
            !CGRectEqualToRect(display.frame, CGRectMake(b.x, b.y, b.width, b.height)))
          continue;
        if (current != frame) {
          if (pinnedSlice || !dormant || dormant->overlapRequested)
            return {};
          const auto tail = WindowDragSplit::coveredTail(area, physical.intersected(current.adjusted(-18, 0, 18, 24)));
          if (tail.isEmpty())
            return {};
          dormant->overlapRequested = true;
          return std::make_unique<NativeDragSlice>(source, display, area, frame, tail);
        }
        if (pinnedSlice && pinnedSlice->matches(source, display, area, current)) {
          pinnedSlice->seal(source, display, captureHost);
          return std::move(pinnedSlice);
        }
        pinnedSlice.reset();
        return std::make_unique<NativeDragSlice>(source, display, area, current);
      }
    }
    return {};
  }
  static void connectWindowPixels(const std::shared_ptr<Capture> &capture, NativeDragSlice &surface)
  {
    const auto pixels = surface.windowPixels();
    dispatch_async(capture->queue, ^{
      capture->dragPixels = pixels;
      if (auto sink = pixels.lock(); sink && capture->lastImage)
        sink->update(capture->lastImage);
    });
  }
  void warmPinnedSlice(std::uint64_t revision, int attempts)
  {
    if (destroying || revision != titlebarObservationRevision || !dormant || !dormant->primed ||
        (pinnedSlice && pinnedSlice->sealed()) || !titlebar || !titlebarOutputs || !titlebarPress ||
        !lifecycle->admission() || !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) ||
        WindowDragTransaction::Clock::now() >= titlebarDeadline)
      return;
    const auto retry = [this, revision, attempts] {
      if (attempts > 0)
        QTimer::singleShot(16, q, [this, revision, attempts] { warmPinnedSlice(revision, attempts - 1); });
    };
    CF<CGEventRef> cursor(CGEventCreate(nullptr));
    if (!cursor)
      return;
    const auto point = CGEventGetLocation(cursor.get());
    if (std::none_of(titlebarOutputs->begin(), titlebarOutputs->end(), [&](const auto &output) {
          return output.bounds.contains({point.x, point.y}) &&
                 point.y <= output.bounds.y + (dormant->overlapRequested ? 55 : 165);
        }))
      return retry();
    const QPointer<NativeHost> alive(q);
    const auto observation = titlebar;
    const auto snap = observation->read();
    if (!alive || !snap || observation != titlebar || revision != titlebarObservationRevision || !dormant ||
        !dormant->primed || !snap->moved || snap->current.y >= snap->initial.y ||
        snap->window != dormant->source.windowID || snap->process != dormant->source.owningApplication.processID ||
        !lifecycle->admission() || !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
      return;
    auto next = sliceFor(dormant->source, snap->current, true);
    if (!next)
      return retry();
    pinnedSlice = std::move(next);
    auto *panel = pinnedSlice.get();
    if (!dormant->preparedSurface && followPinnedGrip && q->onTopApproach) {
      dormant->preparedSurface = true;
      // The exact retained titlebar already moved toward this physical
      // edge. A hint can start the peer's map animation, never a stream.
      QTimer::singleShot(0, q, [this, revision, slice = QPointer<NativeDragSlice>(panel)] {
        if (!destroying && revision == titlebarObservationRevision && slice && slice == pinnedSlice.get() &&
            followPinnedGrip && dormant && dormant->primed && q->onTopApproach && lifecycle->admission() &&
            WindowDragTransaction::Clock::now() < titlebarDeadline &&
            CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) {
          CallbackScope scope(*this);
          q->onTopApproach();
        }
      });
    }
    if (!pinnedSlice->sealed()) {
      windowDragDiagnostic("drag.patch", "overlap", "Preparing only the region inside the moving window");
      connectWindowPixels(dormant->capture, *panel);
      QTimer::singleShot(0, panel, [panel] { panel->preparePanel(); });
      QTimer::singleShot(600, q, [this, revision, surface = QPointer<NativeDragSlice>(panel)] {
        if (revision == titlebarObservationRevision && surface && pinnedSlice.get() == surface && !surface->sealed())
          pinnedSlice.reset();
      });
      return retry();
    }
    windowDragDiagnostic("drag.patch", "preparing", "Matched the pinned title bar before the edge");
    connectWindowPixels(dormant->capture, *panel);
    const QPoint grip(
        qRound(snap->current.x + titlebarPress->x - snap->initial.x),
        qRound(snap->current.y + titlebarPress->y - snap->initial.y)
    );
    QTimer::singleShot(0, panel, [panel, grip, follow = followPinnedGrip] {
      panel->preparePanel();
      if (follow)
        panel->followPin(grip);
    });
    QTimer::singleShot(450, q, [this, revision, surface = QPointer<NativeDragSlice>(panel)] {
      if (revision == titlebarObservationRevision && surface && pinnedSlice.get() == surface)
        pinnedSlice.reset();
    });
  }
  // Only a real upward drag of this exact standard title bar may prime
  // one local sample. An ordinary click, a different press and a timeout
  // cannot start a stream. Publish nothing before the normal edge join.
  void primeApproach(std::uint64_t revision, int attempts)
  {
    if (destroying || revision != titlebarObservationRevision || !dormant || dormant->primed || !titlebar ||
        !titlebarOutputs || !titlebarPress || !lifecycle->admission() ||
        !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) ||
        WindowDragTransaction::Clock::now() >= titlebarDeadline)
      return;
    const auto retry = [this, revision, attempts] {
      if (attempts > 0)
        QTimer::singleShot(32, q, [this, revision, attempts] { primeApproach(revision, attempts - 1); });
    };
    CF<CGEventRef> cursor(CGEventCreate(nullptr));
    if (!cursor || dispatch_group_wait(dormant->build, DISPATCH_TIME_NOW) != 0)
      return retry();
    const auto point = CGEventGetLocation(cursor.get());
    if (point.y > titlebarPress->y - 12 ||
        std::none_of(titlebarOutputs->begin(), titlebarOutputs->end(), [&](const auto &output) {
          return output.bounds.contains({point.x, point.y}) && point.y <= output.bounds.y + 240;
        }))
      return retry();
    const QPointer<NativeHost> alive(q);
    const auto observation = titlebar;
    const auto snap = observation->read();
    if (!alive || !snap || observation != titlebar || revision != titlebarObservationRevision || !dormant ||
        !dormant->stream || dormant->primed || snap->process != dormant->source.owningApplication.processID ||
        snap->window != dormant->source.windowID || !lifecycle->admission() ||
        !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
      return;
    if (!snap->moved || snap->current.y >= snap->initial.y)
      return retry();
    auto prepared = dormant;
    const auto capture = prepared->capture;
    capture->expectedWidth = int(prepared->configuration.width);
    capture->expectedHeight = int(prepared->configuration.height);
    capture->frameRate = static_cast<unsigned>(prepared->configuration.minimumFrameInterval.timescale);
    capture->staging = true;
    NSError *error = nil;
    if (![prepared->stream addStreamOutput:prepared->delegate
                                      type:SCStreamOutputTypeScreen
                        sampleHandlerQueue:capture->queue
                                     error:&error]) {
      dormant.reset();
      return;
    }
    prepared->primed = true;
    windowDragDiagnostic("drag.prime", "started", "Keeping one local sample of the approaching window");
    startStream(prepared->stream, capture);
    if (@available(macOS 14.0, *))
      warmPinnedSlice(revision, 70);
    QTimer::singleShot(1400, q, [this, revision] {
      if (revision == titlebarObservationRevision && dormant && dormant->primed)
        dormant.reset();
    });
  }
  void warmTitlebar(SCWindow *source)
  {
    if (!source || !capturable(source) || !titlebarPress || source.windowID != titlebarPress->window || !titlebar ||
        destroying || !holdingEnabled || !lifecycle->admission() ||
        !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) ||
        dispatch_group_wait(warming, DISPATCH_TIME_NOW) != 0)
      return;
    Entry size;
    size.shareable = source;
    size.session.source = rect(source.frame);
    if (!size.session.source.valid())
      return;
    auto prepared = std::make_shared<DormantCapture>();
    prepared->source = source;
    prepared->configuration = configuration(size, true);
    prepared->delegate = [[DFWindowStream alloc] init];
    prepared->delegate->capture = prepared->capture;
    prepared->capture->settings = captureSettings;
    const auto rate = static_cast<unsigned>(prepared->configuration.minimumFrameInterval.timescale);
    const int width = size.pixelWidth, height = size.pixelHeight;
    const auto group = warming;
    dormant = prepared;
    // Both costs can be paid concurrently. No stream output is attached,
    // no sample is requested and no frame callback exists at this stage.
    dispatch_group_enter(group);
    dispatch_group_async(prepared->build, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
        auto filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:source];
        prepared->stream = [[SCStream alloc] initWithFilter:filter
                                              configuration:prepared->configuration
                                                   delegate:prepared->delegate];
      }
      dispatch_group_leave(group);
    });
    dispatch_group_async(group, prepared->capture->queue, ^{
      @autoreleasepool {
        makeEncoder(prepared->capture, width, height, rate);
      }
    });
    if (qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") == 1)
      primeApproach(titlebarObservationRevision, 55);
  }
  // The picker snapshot can predate the window under the pointer.
  void resolveTitlebar(CGWindowID lookupOnly = 0)
  {
    if (resolvingTitlebar || destroying || !lifecycle->admission())
      return;
    if (!lookupOnly && (!titlebarPress || !titlebar || WindowDragTransaction::Clock::now() >= titlebarDeadline))
      return;
    const auto id = lookupOnly ? lookupOnly : titlebarPress->window;
    if (const auto source = catalog.find(id); source != catalog.end()) {
      if (!lookupOnly && CGPreflightScreenCaptureAccess())
        warmTitlebar(source->second);
      return;
    }
    resolvingTitlebar = true;
    const auto revision = titlebarObservationRevision;
    auto life = lifetime;
    auto finish = ^(SCShareableContent *content, NSError *failure) {
      SCWindow *match = nil;
      if (content && !failure) {
        for (SCWindow *window in content.windows) {
          if (window.windowID == id && capturable(window)) {
            match = window;
            break;
          }
        }
      }
      std::lock_guard lock(life->mutex);
      if (!life->receiver)
        return;
      QMetaObject::invokeMethod(
          life->receiver,
          [this, revision, id, match, outputs = content.displays, host = native::dragPanelProcess(content)] {
            resolvingTitlebar = false;
            if (revision != titlebarObservationRevision)
              return resolveTitlebar(); // Coalesce onto the latest press only.
            if (destroying || !lifecycle->admission() || !titlebar || !titlebarPress || titlebarPress->window != id ||
                WindowDragTransaction::Clock::now() >= titlebarDeadline)
              return;
            if (match) {
              captureOutputs = outputs;
              captureHost = host;
            }
            titlebarShareable = match;
            warmTitlebar(match);
            windowDragDiagnostic(
                "drag.lookup", match ? "observed" : "refused", "Resolved the pressed window outside the picker"
            );
          },
          Qt::QueuedConnection
      );
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess())
          return finish(nil, nil);
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                                   onScreenWindowsOnly:NO
                                                     completionHandler:finish];
      }
    });
  }
  void refresh()
  {
    if (refreshing)
      return;
    if (!CGPreflightScreenCaptureAccess()) {
      error(
          "Screen Recording permission is required; use --request-permissions and enable Deskflow Windowshare in "
          "System Settings"
      );
      return;
    }
    refreshing = true;
    auto life = lifetime;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:YES
                               onScreenWindowsOnly:NO
                                 completionHandler:^(SCShareableContent *content, NSError *failure) {
                                   std::lock_guard lock(life->mutex);
                                   if (!life->receiver)
                                     return;
                                   QMetaObject::invokeMethod(
                                       life->receiver,
                                       [this, content, failure] {
                                         refreshing = false;
                                         if (failure || !content) {
                                           error(
                                               "Cannot enumerate capturable windows: " +
                                               string(failure.localizedDescription)
                                           );
                                           return;
                                         }
                                         captureOutputs = content.displays;
                                         captureHost = native::dragPanelProcess(content);
                                         catalog.clear();
                                         QVector<Candidate> candidates;
                                         for (SCWindow *window in content.windows) {
                                           if (!capturable(window))
                                             continue;
                                           catalog[window.windowID] = window;
                                           const auto application = string(window.owningApplication.applicationName);
                                           auto title = string(window.title);
                                           if (title.isEmpty())
                                             title = application;
                                           else
                                             title = application + " — " + title;
                                           candidates.push_back({window.windowID, title});
                                         }
                                         if (q->onCatalog) {
                                           CallbackScope scope(*this);
                                           q->onCatalog(std::move(candidates));
                                         }
                                       },
                                       Qt::QueuedConnection
                                   );
                                 }];
  }
  SCStreamConfiguration *configuration(Entry &e, bool active)
  {
    auto config = [[SCStreamConfiguration alloc] init];
    double scale = 1;
    if (@available(macOS 14.0, *)) {
      auto filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:e.shareable];
      scale = std::clamp(double(filter.pointPixelScale), 1.0, 2.0);
    }
    const auto pixels = captureSettings.pixels(e.session.source.width, e.session.source.height, scale, e.moved);
    e.pixelWidth = pixels.width;
    e.pixelHeight = pixels.height;
    config.width = e.pixelWidth;
    config.height = e.pixelHeight;
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    config.minimumFrameInterval = CMTimeMake(1, effectiveCaptureRate(captureSettings.frameRate, active, e.visible));
    config.queueDepth = 3;
    config.showsCursor = NO;
    config.scalesToFit = YES;
    config.capturesAudio = NO;
    config.colorSpaceName = kCGColorSpaceSRGB;
    config.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    if (@available(macOS 14.0, *)) {
      if (captureSettings.retina)
        config.captureResolution = SCCaptureResolutionBest;
      config.ignoreShadowsSingleWindow = YES;
      config.ignoreGlobalClipSingleWindow = YES;
      config.preservesAspectRatio = NO;
    }
    if (@available(macOS 14.2, *))
      config.includeChildWindows = !familiesEnabled;
    return config;
  }
  void updateCapture(Entry &e)
  {
    if (!e.stream)
      return;
    e.configuration = configuration(e, focusOwner == Owner{e.session.id, e.session.epoch});
    auto capture = e.capture;
    const auto revision = e.session.geometry;
    const int width = e.pixelWidth, height = e.pixelHeight;
    const auto rate = static_cast<unsigned>(e.configuration.minimumFrameInterval.timescale);
    const bool changed = capture->configure(revision, width, height, rate);
    const auto configurationGeneration = capture->configurationGeneration.load();
    [e.stream updateConfiguration:e.configuration
                completionHandler:^(NSError *failure) {
                  if (failure) {
                    capture->fail("Cannot update window capture: " + string(failure.localizedDescription));
                    return;
                  }
                  if (changed)
                    dispatch_async(capture->queue, ^{
                      std::lock_guard lock(capture->mutex);
                      if (capture->stopped || capture->geometry != revision || capture->expectedWidth != width ||
                          capture->expectedHeight != height || capture->frameRate != rate ||
                          capture->configurationGeneration != configurationGeneration)
                        return;
                      // The output serial queue drains older callbacks before accepting the
                      // updated configuration. Dimensions independently reject stale buffers.
                      capture->acceptingFrames = true;
                      capture->forceKeyframe = true;
                    });
                }];
    capture->forceKeyframe = true;
  }
  void exportWindow(
      std::uint32_t id, unsigned attempt = 0, std::optional<WindowDragBinding> drag = std::nullopt,
      std::shared_ptr<NativeDragPreflight> dragPermission = {}
  )
  {
    lifecycleDiagnostic(
        "Host", "source.identify", "started", "Identify the source before export",
        {{"windowId", qint64(id)}, {"attempt", qint64(attempt)}}
    );
    const auto admitted = lifecycle->admission();
    const QPointer<NativeHost> alive(q);
    if (!admitted || destroying)
      return;
    recoverJournal();
    if (!alive || !lifecycle->current(admitted))
      return;
    if (!recovered || !recovery.isEmpty()) {
      error("Unresolved recovery journal entries prevent a new export");
      return;
    }
    const auto currentOutputs = physicalOutputSnapshot();
    if (!lifecycle->current(admitted))
      return;
    if (!currentOutputs) {
      error("Cannot verify active physical monitor identity/mode; export disabled");
      return;
    }
    if (entries.empty())
      physicalAtExport = *currentOutputs;
    else if (!physicalAtExport || !samePhysicalOutputLayout(*physicalAtExport, *currentOutputs)) {
      error("Physical output identity/mode changed during export; restoring old sessions");
      restoreAll(KeyboardRouteReason::AuthorityLost);
      return;
    }
    if (drag)
      windowDragDiagnostic("drag.source", "display", "Checked the physical output layout");
    const auto preflight = std::chrono::steady_clock::now();
    // Each drag brings one fresh read from this exact synchronous
    // preparation. Discard a late result, never borrow from another
    // attempt or extend the deadline to wait for a worker.
    const bool canCapture = drag ? dragPermission && dragPermission->consume(*drag, titlebarObservationRevision) &&
                                       WindowDragTransaction::Clock::now() < titlebarDeadline &&
                                       lifecycle->current(admitted) && !destroying
                                 : CGPreflightScreenCaptureAccess();
    const auto captureChecked = std::chrono::steady_clock::now();
    if (!canCapture || !AXIsProcessTrusted()) {
      error("Export requires Screen Recording and Accessibility permission");
      return;
    }
    if (drag && windowDragDiagnosticsEnabled()) {
      const auto us = [](auto duration) {
        return qint64(std::chrono::duration_cast<std::chrono::microseconds>(duration).count());
      };
      windowDragDiagnostic(
          "drag.source", "authorized", "Verified the display and capture permissions",
          {{"captureWaitUs", us(captureChecked - preflight)},
           {"accessibilityUs", us(std::chrono::steady_clock::now() - captureChecked)}}
      );
    }
    if (!eventSource) {
      error("Cannot create private input event source");
      return;
    }
    if (!targetedPointerAvailable()) {
      error("Targeted pointer input requires unavailable private macOS window-location API; export disabled");
      return;
    }
    if (entries.size() >= maxSessions) {
      error("At most 16 windows may be exported at once");
      return;
    }
    for (const auto &[session, e] : entries)
      if (e->identity.id == id) {
        error("This window is already exported");
        return;
      }
    const auto found = catalog.find(id);
    SCWindow *shareable = found == catalog.end() ? nil : found->second;
    if (drag && titlebarPress && titlebarPress->window == id && titlebarShareable.windowID == id)
      shareable = titlebarShareable;
    if (!shareable) {
      error("Window is no longer in the capture catalog; refresh and retry");
      return;
    }
    // The SCWindow already holds this application's bundle identifier.
    // Keep the title, owner and process birth fresh without a synchronous
    // LaunchServices lookup on the path to the first drag frame.
    auto current = identity(id, nullptr, drag ? IdentityDetail::Title : IdentityDetail::Full);
    if (!current || current->pid != shareable.owningApplication.processID) {
      error("Window identity changed; refresh and retry");
      return;
    }
    if (drag) {
      current->bundle = string(shareable.owningApplication.bundleIdentifier);
      windowDragDiagnostic("drag.source", "identified", "Matched the source and WindowServer owner");
    }
    auto e = std::make_unique<Entry>();
    QString diagnostic;
    bool retryable = false;
    // An ordinary drag already holds the exact AX object from the hit
    // test. Never select a fresh one by scanning a busy application's
    // windows during the crossing. The read below checks the live AX ID,
    // WindowServer owner, process birth, visibility and dimensions again.
    if (drag)
      e->window = titlebar ? titlebar->copyRetainedWindow() : nullptr;
    else
      e->window = matchAX(*current, &diagnostic, &retryable);
    if (!alive || !lifecycle->current(admitted))
      return;
    if (!e->window) {
      if (!drag && retryable && attempt < 3) {
        const auto generation = exportGeneration;
        QTimer::singleShot(250, q, [this, id, attempt, generation, admitted] {
          if (generation == exportGeneration && lifecycle->current(admitted))
            exportWindow(id, attempt + 1);
        });
        return;
      }
      error(QString("Cannot unambiguously match selected window %1 (process %2) through Accessibility: %3")
                .arg(id)
                .arg(current->pid)
                .arg(diagnostic));
      return;
    }
    if (drag) {
      const auto retainedTitlebar = titlebar;
      const auto observed = retainedTitlebar ? retainedTitlebar->read() : std::nullopt;
      if (!alive || !lifecycle->current(admitted))
        return;
      if (!observed || titlebar != retainedTitlebar || observed->window != id || observed->process != current->pid ||
          !retainedTitlebar->matchesNativeWindow(e->window) ||
          WindowDragTransaction::Clock::now() >= titlebarDeadline) {
        error("Titlebar identity changed before drag preparation; preserving the source window");
        return;
      }
      if (!titlebarPress || !observed->initial.valid())
        return;
      e->dragAnchor = {
          (titlebarPress->x - observed->initial.x) / observed->initial.width,
          (titlebarPress->y - observed->initial.y) / observed->initial.height
      };
      if (!std::isfinite(e->dragAnchor.x()) || !std::isfinite(e->dragAnchor.y()) || e->dragAnchor.x() < 0 ||
          e->dragAnchor.y() < 0 || e->dragAnchor.x() > 1 || e->dragAnchor.y() > 1)
        return;
    }
    CF<CFTypeRef> minimized(attribute(e->window, kAXMinimizedAttribute));
    if (minimized && CFEqual(minimized.get(), kCFBooleanTrue)) {
      error("Unminimize this window before exporting it");
      return;
    }
    e->identity = *current;
    e->shareable = shareable;
    auto axFrame = bounds(e->window);
    if (!lifecycle->current(admitted))
      return;
    if (!axFrame) {
      error("Cannot read this window's Accessibility geometry");
      return;
    }
    do {
      e->session.id = QRandomGenerator::system()->generate64() & maxJsonInteger;
    } while (!e->session.id || entries.count(e->session.id));
    e->session.original = *axFrame;
    e->session.journaled = true;
    e->session.prepare(1, *axFrame, *axFrame);
    if (drag)
      windowDragDiagnostic("drag.source", "verified", "Checked the retained native source");
    e->macFrame = windowFrame(e->window, *axFrame);
    if (e->macFrame) {
      e->buttonPixels = windowButtons.render(*e->macFrame);
      if (e->buttonPixels.isEmpty())
        e->macFrame.reset();
    }
    if (!alive || !lifecycle->current(admitted))
      return;
    lifecycleDiagnostic(
        "Host", "source.identify", "completed", "Source identity and original frame retained",
        {{"windowId", qint64(id)}, {"sourcePid", qint64(e->identity.pid)}, {"originalFrame", diagnosticRect(*axFrame)}}
    );
    if (drag) {
      e->windowDrag = std::make_shared<WindowDragTransaction>();
      if (!e->windowDrag->begin(*drag, e->session.geometry))
        return;
    }
    startCapture(std::move(e), admitted);
  }
  void startCapture(std::unique_ptr<Entry> e, NativeHostLifecycle::Admission admitted)
  {
    e->activity = std::make_unique<SharingActivity>();
    lifecycleDiagnostic(
        "Host", "sharing.activity", e->activity->active() ? "started" : "failed",
        "Acquire interactive window sharing activity while allowing normal sleep",
        {{"windowId", qint64(e->identity.id)}}
    );
    if (!e->activity->active()) {
      error("Cannot keep the interactive window sharing helper responsive");
      return;
    }
    lifecycleDiagnostic(
        "Host", "capture.start", "started", "Start source window capture", {{"windowId", qint64(e->identity.id)}}
    );
    const QPointer<NativeHost> alive(q);
    e->started = QDateTime::currentMSecsSinceEpoch();
    e->configuration = configuration(*e, true);
    std::shared_ptr<DormantCapture> prepared;
    if (e->windowDrag && dormant && dormant->source == e->shareable &&
        dormant->configuration.width == e->configuration.width &&
        dormant->configuration.height == e->configuration.height &&
        CMTimeCompare(dormant->configuration.minimumFrameInterval, e->configuration.minimumFrameInterval) == 0 &&
        dormant->capture->settings == captureSettings) {
      prepared = std::exchange(dormant, {});
      if (prepared->primed)
        e->stream = prepared->stream;
    }
    e->capture = prepared ? prepared->capture : std::make_shared<Capture>();
    if (!prepared)
      e->capture->settings = captureSettings;
    {
      std::lock_guard lock(e->capture->mutex);
      e->capture->receiver = q;
    }
    const auto session = e->session.id, epoch = e->session.epoch;
    e->capture->frame = [this, session, epoch](std::uint64_t geometry, QByteArray bytes) {
      auto *entry = this->entry(session, epoch);
      if (!lifecycle->admission() || !entry || geometry != entry->session.geometry ||
          (entry->session.phase != Phase::Preparing && entry->session.phase != Phase::Remote))
        return;
      entry->producedGeometry = geometry;
      if (entry->windowDrag && entry->session.phase == Phase::Preparing && !entry->windowDrag->produced(geometry))
        return;
      if (!entry->session.firstFrame) {
        entry->session.frameReady(epoch);
        lifecycleDiagnostic(
            "Host", "capture.first-frame", "completed", "First source frame produced",
            {{"windowId", qint64(entry->identity.id)}, {"geometry", QString::number(geometry)}}
        );
      }
      if (q->onFrame) {
        CallbackScope scope(*this);
        q->onFrame(session, epoch, geometry, std::move(bytes));
      }
    };
    e->capture->error = [this, session, epoch](QString message) {
      const QPointer<NativeHost> alive(q);
      if (!entry(session, epoch))
        return;
      releases(Owner{session, epoch}, KeyboardRouteReason::Failed);
      if (!alive || !entry(session, epoch))
        return;
      error(std::move(message));
      if (alive && entry(session, epoch))
        restore(session);
    };
    e->delegate = prepared ? prepared->delegate : [[DFWindowStream alloc] init];
    if (!prepared)
      e->delegate->capture = e->capture;
    e->capture->geometry = e->session.geometry;
    e->capture->expectedWidth = e->pixelWidth;
    e->capture->expectedHeight = e->pixelHeight;
    e->capture->frameRate = static_cast<unsigned>(e->configuration.minimumFrameInterval.timescale);
    const auto capture = e->capture;
    const auto makeStream = [capture, prepared, shareable = e->shareable, config = e->configuration,
                             delegate = e->delegate](QString &reason) -> SCStream * {
      SCStream *stream = prepared ? prepared->stream : nil;
      if (!stream) {
        auto filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:shareable];
        stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:delegate];
      }
      NSError *failure = nil;
      if (![stream addStreamOutput:delegate
                              type:SCStreamOutputTypeScreen
                sampleHandlerQueue:capture->queue
                             error:&failure]) {
        reason = "Cannot attach window capture output: " + string(failure.localizedDescription);
        return nil;
      }
      return stream;
    };
    if (!e->windowDrag) {
      QString reason;
      e->stream = makeStream(reason);
      if (!e->stream)
        return error(reason);
    }
    if (!lifecycle->current(admitted)) {
      e->capture->shutdown();
      return;
    }
    entries.emplace(session, std::move(e));
    const bool persisted = writeJournal();
    if (!alive)
      return;
    if (!persisted) {
      auto it = entries.find(session);
      if (it != entries.end()) {
        it->second->capture->shutdown();
        entries.erase(it);
      }
      return;
    }
    if (!lifecycle->current(admitted))
      return;
    auto &stored = *entries.at(session);
    if (prepared)
      prepared->claimed = true;
    opened(stored);
    if (!alive || !lifecycle->current(admitted))
      return;
    auto *stillOpen = entry(session, epoch);
    if (!stillOpen)
      return;
    if (!stillOpen->windowDrag)
      return startStream(stillOpen->stream, capture);
    // SCStream construction can block longer than the drag heartbeat. Keep
    // draining real ups, holds and cancellations on the Host while a dormant
    // stream is configured. Only the owning Qt thread may start capture.
    const auto binding = stillOpen->windowDrag->binding();
    windowDragDiagnostic("drag.warm", prepared ? "claimed" : "cold", "Checked dormant resources for the exact source");
    if (prepared && prepared->primed) {
      if (!stillOpen->windowDrag->current(binding) || !stillOpen->windowDrag->held() || stillOpen->dragRealRelease ||
          !titlebar || !titlebar->matchesNativeWindow(stillOpen->window) ||
          !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
        return (void)restore(session);
      dispatch_async(capture->queue, ^{
        @autoreleasepool {
          if (capture->stopped)
            return;
          std::optional<Capture::EncodedFrame> first;
          {
            std::lock_guard lock(capture->mutex);
            if (capture->stopped)
              return;
            first = std::exchange(capture->staged, {});
            if (first && (first->geometry != capture->geometry || first->generation != capture->generation))
              first.reset();
            // Retire any outstanding speculative callback before opening
            // the live stream. The next sample starts a fresh GOP.
            ++capture->generation;
            capture->forceKeyframe = true;
            capture->staging = false;
          }
          windowDragDiagnostic("drag.prime", first ? "ready" : "pending", "Claimed the verified source stream");
          if (first) {
            capture->lastSample = QDateTime::currentMSecsSinceEpoch();
            capture->deliver(std::move(first->bytes), true, first->geometry, first->generation + 1);
          } else if (capture->lastImage) {
            encodeImage(capture, capture->lastImage, true);
          }
        }
      });
      return;
    }
    const auto build = prepared ? prepared->build : dispatch_group_create();
    dispatch_group_notify(build, capture->queue, ^{
      @autoreleasepool {
        if (capture->stopped)
          return;
        QString reason;
        auto stream = makeStream(reason);
        if (!stream)
          return capture->fail(reason);
        std::lock_guard lock(capture->mutex);
        if (!capture->receiver || capture->stopped)
          return;
        QMetaObject::invokeMethod(
            capture->receiver,
            [this, stream, capture, session, epoch, admitted, binding] {
              auto *item = entry(session, epoch);
              if (!item || item->capture != capture || capture->stopped || !lifecycle->current(admitted))
                return;
              if (item->session.phase != Phase::Preparing || !item->windowDrag ||
                  item->windowDrag->binding() != binding || !item->windowDrag->current(binding) ||
                  !item->windowDrag->held() || item->dragRealRelease || !titlebar ||
                  !titlebar->matchesNativeWindow(item->window) ||
                  !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
                return (void)restore(session);
              item->stream = stream;
              startStream(stream, capture);
            },
            Qt::QueuedConnection
        );
      }
    });
  }
  // Only for the exact admitted Mac window. This filter never captures a
  // display. The local background patch has a separate, one-way sink.
  // Race the first real-time sample when the speculative stream missed
  // the edge. The serial capture queue picks the first valid source frame.
  static void requestDragFrame(SCWindow *window, SCStreamConfiguration *config, const std::shared_ptr<Capture> &capture)
  {
    if (@available(macOS 14.0, *)) {
      const std::weak_ptr<Capture> weak = capture;
      const auto geometry = capture->geometry.load(), generation = capture->generation.load();
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
          auto source = weak.lock();
          if (!source || source->stopped || source->generation != generation ||
              !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
            return;
          auto filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
          [SCScreenshotManager
              captureSampleBufferWithFilter:filter
                              configuration:config
                          completionHandler:^(CMSampleBufferRef sample, NSError *error) {
                            auto active = weak.lock();
                            if (!active || error || !sample || !CMSampleBufferIsValid(sample) ||
                                !CMSampleBufferDataIsReady(sample) || active->stopped)
                              return;
                            const auto time = CMSampleBufferGetPresentationTimeStamp(sample);
                            auto image = CMSampleBufferGetImageBuffer(sample);
                            if (!image || !CaptureTimeline::valid(time) ||
                                CVPixelBufferGetPixelFormatType(image) != config.pixelFormat)
                              return;
                            const auto duration = CMSampleBufferGetDuration(sample);
                            CVPixelBufferRetain(image);
                            dispatch_async(active->queue, ^{
                              @autoreleasepool {
                                if (!active->stopped && active->acceptingFrames && !active->staging &&
                                    !active->lastImage && active->geometry == geometry &&
                                    active->generation == generation &&
                                    CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) {
                                  active->waitingForStream = true;
                                  encodeImage(active, image, false, time, duration);
                                  if (active->lastImage == image) {
                                    if (auto pixels = active->dragPixels.lock())
                                      pixels->update(image);
                                    windowDragDiagnostic(
                                        "drag.frame", "captured", "First window sample arrived before the stream"
                                    );
                                  } else {
                                    active->waitingForStream = false;
                                  }
                                }
                                CVPixelBufferRelease(image);
                              }
                            });
                          }];
        }
      });
    }
  }
  static void startStream(SCStream *stream, std::shared_ptr<Capture> capture)
  {
    [stream startCaptureWithCompletionHandler:^(NSError *failure) {
      if (failure)
        capture->fail("Cannot start window capture: " + string(failure.localizedDescription));
      lifecycleDiagnostic(
          "Host", "capture.start", failure ? "failed" : "completed",
          failure ? string(failure.localizedDescription) : "Window capture started"
      );
    }];
  }
  void observeReleasedWindow(
      Owner owner, WindowDragBinding binding, const std::shared_ptr<WindowDragTransaction> &drag, unsigned retries
  )
  {
    const auto admitted = lifecycle->admission();
    const auto current = [&]() -> Entry * {
      auto *item = entry(owner.session, owner.epoch);
      return item && !destroying && lifecycle->current(admitted) && item->windowDrag == drag &&
                     item->session.phase == Phase::Preparing && !item->dragReleaseFrameObserved &&
                     item->dragRealRelease && drag->phase() == WindowDragTransaction::Phase::Released &&
                     drag->current(binding)
                 ? item
                 : nullptr;
    };
    auto *item = current();
    if (!item)
      return;
    const auto expected = item->identity;
    CF<AXUIElementRef> window(static_cast<AXUIElementRef>(CFRetain(item->window)));
    const QPointer<NativeHost> alive(q);
    AXError frameError = kAXErrorSuccess;
    const auto actual = bounds(window.get(), {}, &frameError);
    const auto observed = identity(expected.id);
    if (!alive || !(item = current()))
      return;
    const bool sameOwner = observed && observed->pid == expected.pid && observed->launch == expected.launch &&
                           CFEqual(window.get(), item->window);
    const bool sameFrame = actual && observed && closeEnough(*actual, observed->frame);
    const bool sameSize = actual && std::abs(actual->width - item->session.source.width) < 0.25 &&
                          std::abs(actual->height - item->session.source.height) < 0.25;
    const bool pressed = CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft);
    if (!sameOwner || !sameFrame || !sameSize || pressed) {
      if (sameOwner && !pressed && actual && observed->onScreen &&
          retryTitlebarPosition(item->session.source, *actual, observed->frame, retries)) {
        if (!retries)
          windowDragDiagnostic("drag.release-frame", "pending", "Waiting for the released window origins to agree");
        // One outstanding observation. The original absolute drop deadline
        // and the released transaction are rechecked around every AX query.
        QTimer::singleShot(20, q, [this, owner, binding, drag, retries] {
          observeReleasedWindow(owner, binding, drag, retries + 1);
        });
        return;
      }
      windowDragDiagnostic(
          "drag.release-frame", "rejected", "Could not confirm the native window after release",
          {{"axError", int(frameError)},
           {"observed", bool(observed)},
           {"sameOwner", sameOwner},
           {"sameFrame", sameFrame},
           {"sameSize", sameSize},
           {"pressed", pressed},
           {"retries", int(retries)}}
      );
      q->cancelWindowDrag(binding);
      return;
    }
    if (retries)
      windowDragDiagnostic(
          "drag.release-frame", "confirmed", "Native window frames agree", {{"retries", int(retries)}}
      );
    // Roll back to the observed local frame, never an intermediate position
    // from the moving preview.
    item->session.original = *actual;
    item->session.source = *actual;
    item->dragReleaseFrameObserved = true;
    if (drag->paintedGeometry())
      ready(owner.session, owner.epoch, drag->paintedGeometry());
  }
  void
  ready(std::uint64_t session, std::uint64_t epoch, std::uint64_t paintedGeometry, bool holdingContinuation = false)
  {
    if (QThread::currentThread() != q->thread() || destroying || !lifecycle->admission())
      return;
    if (auto *preview = entry(session, epoch); preview && !holdingContinuation && awaitingDragReleaseFrame(*preview)) {
      // Remember the actual paint only. releaseWindowDrag() re-enters ready()
      // with this exact geometry after verifying the released source. Avoid
      // blocking the drag heartbeat with a duplicate full AX window walk.
      if (preview->session.firstFrame && paintedGeometry && paintedGeometry == preview->session.geometry &&
          preview->producedGeometry == paintedGeometry)
        preview->windowDrag->painted(paintedGeometry);
      return;
    }
    const QPointer<NativeHost> childGuard(q);
    if (handleAssociatedChild({session, epoch}) || !childGuard)
      return;
    const auto admitted = lifecycle->admission();
    if (!admitted || QThread::currentThread() != q->thread() || destroying)
      return;
    auto *e = entry(session, epoch);
    if (!e || e->session.phase != Phase::Preparing || !e->session.firstFrame || !paintedGeometry ||
        paintedGeometry != e->session.geometry || e->producedGeometry != paintedGeometry || e->relocating)
      return;
    if (e->holdingPending) {
      // Preserve the latest real Viewer acknowledgement while display creation
      // yields to native events. Never manufacture a paint after it completes.
      e->holdingPaintedGeometry = paintedGeometry;
      return;
    }
    lifecycleDiagnostic(
        "Host", "viewer.first-paint", "completed", "Viewer acknowledged the source frame",
        {{"windowId", qint64(e->identity.id)}, {"geometry", QString::number(paintedGeometry)}}
    );
    if (e->family) {
      const auto native = identity(e->identity.id);
      const auto frame = bounds(e->window);
      if (!familyCurrent(*e) || !native || native->pid != e->identity.pid || native->launch != e->identity.launch ||
          !frame || !sameGeometry(*frame, e->session.source) || !sameGeometry(native->frame, *frame)) {
        failFamily({session, epoch}, "Attached surface changed before its first painted frame");
        return;
      }
      const auto root = familyRoot({session, epoch});
      const auto *recoveryOwner = entry(root.session, root.epoch);
      if (!recoveryOwner || !recoveryOwner->session.journaled) {
        failFamily({session, epoch}, "Attached surface lost its durable recovery owner");
        return;
      }
      e->session.commitAttached(epoch, recoveryOwner->session);
      const QPointer<NativeHost> alive(q);
      opened(*e);
      if (alive && entry(session, epoch) && q->onCommitted) {
        CallbackScope scope(*this);
        q->onCommitted(session, epoch);
      }
      return;
    }
    const auto drag = e->windowDrag;
    if (drag) {
      const bool reserved =
          holdingContinuation
              ? drag->committing(drag->binding()) && drag->geometry() == paintedGeometry &&
                    drag->paintedGeometry() == paintedGeometry
              : drag->painted(paintedGeometry) && e->dragReleaseFrameObserved && drag->reserveCommit(drag->binding());
      if (!reserved)
        return; // A painted preview cannot end the original native drag.
    }
    if (holdingEnabled && !holding.available()) {
      if (std::any_of(entries.begin(), entries.end(), [](const auto &item) { return item.second->moved; })) {
        error("Holding display changed while sources were exported; restoring all windows");
        if (childGuard)
          restoreAll(KeyboardRouteReason::AuthorityLost);
        return;
      }
      const auto sourceTransaction = e->sourceTransaction;
      const auto expected = e->identity;
      const auto observed = identity(expected.id);
      const auto frame = bounds(e->window, "source.holding.prepare");
      CF<CFTypeRef> minimized(attribute(e->window, kAXMinimizedAttribute, "source.holding.prepare.minimized"));
      const auto outputs = physicalOutputSnapshot();
      const auto stillPreparing = [&]() -> Entry * {
        if (!childGuard || !lifecycle->current(admitted))
          return nullptr;
        auto *item = entry(session, epoch);
        return item && item->session.phase == Phase::Preparing && item->sourceTransaction == sourceTransaction &&
                       item->identity.id == expected.id && item->identity.pid == expected.pid &&
                       item->identity.launch == expected.launch && item->session.geometry == paintedGeometry &&
                       item->producedGeometry == paintedGeometry && item->visible && item->windowDrag == drag &&
                       (!drag || drag->committing(drag->binding())) &&
                       (!drag || !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) &&
                       !item->capture->stopped && !item->capture->failurePending
                   ? item
                   : nullptr;
      };
      e = stillPreparing();
      if (!e || !observed || observed->pid != expected.pid || observed->launch != expected.launch || !frame ||
          !sameGeometry(*frame, e->session.source) || !closeEnough(*frame, observed->frame) || !outputs ||
          !physicalAtExport || !samePhysicalOutputLayout(*physicalAtExport, *outputs) ||
          (minimized && CFEqual(minimized.get(), kCFBooleanTrue)) || !AXIsProcessTrusted() ||
          !CGPreflightScreenCaptureAccess()) {
        error("Source identity, frame or physical layout changed before display creation");
        if (childGuard && entry(session, epoch))
          restore(session);
        return;
      }
      lifecycleDiagnostic(
          "Host", "holding.recovery", "started", "Persist recovery before asynchronous display creation"
      );
      if (!sourceTransaction->armMutation([&] { return stillPreparing() && writeJournal() && stillPreparing(); })) {
        error("Cannot persist source recovery before holding-display creation");
        if (childGuard && entry(session, epoch))
          restore(session);
        return;
      }
      lifecycleDiagnostic("Host", "holding.recovery", "completed", "Display-change recovery intent is durable");
      e = stillPreparing();
      if (!e)
        return;
      e->holdingPending = true;
      e->holdingPaintedGeometry = paintedGeometry;
      holding.createAsync(
          [this, childGuard, admitted, session, epoch, sourceTransaction, expected,
           drag](bool success, QString reason) {
            if (!childGuard || destroying || !lifecycle->current(admitted))
              return;
            auto *item = entry(session, epoch);
            if (!item || !item->holdingPending || item->session.phase != Phase::Preparing ||
                item->sourceTransaction != sourceTransaction || item->windowDrag != drag ||
                item->identity.id != expected.id || item->identity.pid != expected.pid ||
                item->identity.launch != expected.launch)
              return;
            const auto painted = item->holdingPaintedGeometry;
            item->holdingPending = false;
            item->holdingPaintedGeometry = 0;
            if (!success) {
              lifecycleDiagnostic("Host", "source.holding", "failed", reason);
              error("Holding-display setup failed: " + reason);
              if (childGuard && entry(session, epoch))
                restore(session);
              return;
            }
            ready(session, epoch, painted, true); // Revalidate owner, actual frame and paint before placement.
          },
          captureSettings.holdingMode()
      );
      return;
    }
    const QPointer<NativeHost> alive(q);
    const auto expected = e->identity;
    const auto paintedSource = e->session.source;
    const auto window = std::make_shared<CF<AXUIElementRef>>(static_cast<AXUIElementRef>(CFRetain(e->window)));
    const auto capture = e->capture;
    const auto sourceTransaction = e->sourceTransaction;
    const auto placementStarted = std::make_shared<bool>(false);
    e->relocating = true; // A nested/duplicate Ready cannot own the same move.
    const auto firstGuardFailure = std::make_shared<QString>();
    const auto guardFailed = [firstGuardFailure, expected](const QString &reason) -> Entry * {
      if (firstGuardFailure->isEmpty()) {
        *firstGuardFailure = reason;
        lifecycleDiagnostic("Host", "source.holding.guard", "failed", reason, {{"windowId", qint64(expected.id)}});
      }
      return nullptr;
    };
    const auto current = [this, alive, admitted, session, epoch, drag, paintedGeometry, capture, sourceTransaction,
                          expected, window, guardFailed]() -> Entry * {
      if (!alive)
        return guardFailed("Native host was destroyed during placement");
      if (!lifecycle->current(admitted))
        return guardFailed("Lifecycle admission changed during placement");
      auto *item = entry(session, epoch);
      if (!item)
        return guardFailed("Exact source session no longer exists");
      if (item->session.phase != Phase::Preparing || !item->relocating || !item->visible)
        return guardFailed("Source is no longer visible and preparing relocation");
      if (item->windowDrag != drag || (drag && !drag->committing(drag->binding())))
        return guardFailed("Window drag ownership changed during placement");
      if (drag && CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
        return guardFailed("Physical drag button is still held");
      if (item->session.geometry != paintedGeometry || item->producedGeometry != paintedGeometry)
        return guardFailed("Painted or produced geometry changed during placement");
      if (item->capture != capture || item->sourceTransaction != sourceTransaction)
        return guardFailed("Capture or source transaction was replaced");
      if (capture->stopped || capture->failurePending)
        return guardFailed("Capture stopped or has a pending failure");
      if (item->identity.id != expected.id || item->identity.pid != expected.pid ||
          item->identity.launch != expected.launch || !CFEqual(item->window, window->get()))
        return guardFailed("Retained window or process identity changed");
      return item;
    };
    // Only immutable identity, a retained native reference and native read
    // results cross this worker boundary. Lifecycle/geometry ownership stays
    // on the Host thread and is checked again when the observation returns.
    const auto inspectWindow = [expected, window](bool placementStarted) {
      @autoreleasepool {
        lifecycleDiagnostic(
            "Host", "source.holding.window", "started", "Read source identity and native frame",
            {{"windowId", qint64(expected.id)}, {"placementStarted", placementStarted}}
        );
        HoldingWindowObservation result;
        result.identity = identity(expected.id);
        lifecycleDiagnostic(
            "Host", "source.holding.identity", "observed", "WindowServer identity query returned",
            {{"windowId", qint64(expected.id)},
             {"found", bool(result.identity)},
             {"frame",
              result.identity ? QJsonValue(diagnosticRect(result.identity->frame)) : QJsonValue(QJsonValue::Null)}}
        );
        result.frame = bounds(window->get(), "source.holding.window", &result.frameError);
        CF<CFTypeRef> minimized(
            attribute(window->get(), kAXMinimizedAttribute, "source.holding.window.minimized", &result.minimizedError)
        );
        result.minimizedKnown = minimized && CFGetTypeID(minimized.get()) == CFBooleanGetTypeID();
        result.minimized = result.minimizedKnown && CFEqual(minimized.get(), kCFBooleanTrue);
        result.permissions = AXIsProcessTrusted() && CGPreflightScreenCaptureAccess();
        return result;
      }
    };
    const auto readWindow = [current, expected, paintedSource, placementStarted, session, epoch, paintedGeometry](
                                const HoldingWindowObservation &read, bool *pending = nullptr
                            ) -> std::optional<HoldingRelocationWindow> {
      if (pending)
        *pending = false;
      const auto &observed = read.identity;
      const auto &actual = read.frame;
      const auto frameError = read.frameError, minimizedError = read.minimizedError;
      const QJsonObject details{
          {"windowId", qint64(expected.id)},
          {"placementStarted", *placementStarted},
          {"frameError", int(frameError)},
          {"minimizedError", int(minimizedError)},
          {"paintedFrame", diagnosticRect(paintedSource)},
          {"axFrame", actual ? QJsonValue(diagnosticRect(*actual)) : QJsonValue(QJsonValue::Null)},
          {"windowServerFrame", observed ? QJsonValue(diagnosticRect(observed->frame)) : QJsonValue(QJsonValue::Null)},
          {"minimizedKnown", read.minimizedKnown},
          {"minimized", read.minimized}
      };
      const auto rejected = [&](const QString &reason) -> std::optional<HoldingRelocationWindow> {
        lifecycleDiagnostic("Host", "source.holding.window", "failed", reason, details);
        return std::nullopt;
      };
      if (!current())
        return rejected("Source authority changed during native reads");
      if (!observed || observed->pid != expected.pid || observed->launch != expected.launch)
        return rejected("WindowServer no longer identifies the exact source process");
      if (!read.permissions)
        return rejected("Accessibility or screen capture permission is unavailable");
      for (const auto error : {frameError, minimizedError})
        if (error != kAXErrorSuccess && error != kAXErrorCannotComplete)
          return rejected(QString("Native window read failed: %1").arg(error));
      if (frameError == kAXErrorCannotComplete || minimizedError == kAXErrorCannotComplete) {
        if (pending)
          *pending = true;
        lifecycleDiagnostic(
            "Host", "source.holding.window", "pending", "Native window read is temporarily unavailable", details
        );
        return std::nullopt;
      }
      if (!actual)
        return rejected("Accessibility did not return a valid source frame");
      if (!closeEnough(*actual, observed->frame))
        return rejected("Accessibility and WindowServer frames disagree");
      if (!*placementStarted && !sameGeometry(*actual, paintedSource))
        return rejected("Source frame changed before the explicit placement began");
      if (!read.minimizedKnown || read.minimized)
        return rejected("Source unminimized state is unavailable or false");
      lifecycleDiagnostic("Host", "source.holding.window", "completed", "Source identity and frame verified", details);
      return HoldingRelocationWindow{{session, epoch}, paintedGeometry, paintedGeometry, *actual};
    };
    const auto layoutCurrent = [this, current] {
      if (!current())
        return false;
      lifecycleDiagnostic("Host", "source.holding.layout", "started", "Read physical display layout");
      const auto outputs = physicalOutputSnapshot();
      const bool verified =
          current() && physicalAtExport && outputs && samePhysicalOutputLayout(*physicalAtExport, *outputs);
      lifecycleDiagnostic(
          "Host", "source.holding.layout", verified ? "completed" : "failed",
          "Physical display layout verification returned",
          {{"baselinePresent", bool(physicalAtExport)}, {"snapshotPresent", bool(outputs)}, {"verified", verified}}
      );
      return verified;
    };
    const auto failed = [this, alive, session, epoch, expected](QString message, bool all = false) {
      lifecycleDiagnostic("Host", "source.holding", "failed", message, {{"windowId", qint64(expected.id)}});
      if (!alive)
        return;
      if (auto *item = entry(session, epoch))
        item->relocating = false;
      error(std::move(message));
      if (!alive)
        return;
      if (all)
        restoreAll(KeyboardRouteReason::AuthorityLost);
      else if (entry(session, epoch))
        restore(session);
    };
    const auto commit = [this, alive, admitted, session, epoch, sourceTransaction, drag, failed] {
      // The default source-visible fallback never parks a window off-screen.
      if (!alive)
        return;
      auto *e = entry(session, epoch);
      if (!e || !e->relocating || e->session.phase != Phase::Preparing || !lifecycle->current(admitted))
        return;
      // A source-visible committed session can still receive native input and
      // resize/focus changes. Persist its recovery intent before enabling those
      // operations, just as for a holding-display mutation.
      if (e->sourceTransaction != sourceTransaction || !sourceTransaction->arm([&] {
            const auto *item = entry(session, epoch);
            return item && item->sourceTransaction == sourceTransaction && writeJournal() && alive;
          })) {
        failed("Cannot persist source recovery before committing the export");
        return;
      }
      if (!alive || !lifecycle->current(admitted))
        return;
      e = entry(session, epoch);
      if (!e || e->sourceTransaction != sourceTransaction || e->session.phase != Phase::Preparing || !e->relocating ||
          !sourceTransaction->commit())
        return;
      if (drag && !drag->committed(drag->binding())) {
        failed("Window drag expired during source relocation; restoring source");
        return;
      }
      e->relocating = false;
      e->dragSlice.reset();
      e->session.commit(epoch);
      lifecycleDiagnostic(
          "Host", "source.commit", "completed", "Source export committed",
          {{"windowId", qint64(e->identity.id)}, {"hidden", e->moved}}
      );
      opened(*e);
      if (alive && lifecycle->current(admitted) && entry(session, epoch) && q->onCommitted) {
        CallbackScope scope(*this);
        q->onCommitted(session, epoch);
      }
    };
    if (!holdingEnabled && (!current() || !readWindow(inspectWindow(*placementStarted)))) {
      failed("Source identity or geometry changed after the painted frame; preserving its physical visibility");
      return;
    }
    if (!layoutCurrent()) {
      failed("Physical monitor topology changed before source relocation; restoring all exported windows", true);
      return;
    }
    if (holdingEnabled) {
      lifecycleDiagnostic(
          "Host", "source.holding", "started", "Place the source on a verified hidden display",
          {{"windowId", qint64(expected.id)}, {"beforeFrame", diagnosticRect(paintedSource)}}
      );
      if (holding.available()) {
        // Creating the virtual holding display can itself rearrange existing
        // physical outputs. Never move a window using a stale source layout.
        if (!alive)
          return;
        if (!layoutCurrent()) {
          failed("Physical outputs changed during holding-display creation; restoring sources", true);
          return;
        }
        HoldingRelocationAccess access;
        access.observeWindow = [current, readWindow, inspectWindow, placementStarted,
                                expected](HoldingRelocationAccess::WindowCompletion complete) {
          auto *item = current();
          if (!item) {
            complete(std::nullopt);
            return;
          }
          const auto observed = std::make_shared<std::optional<HoldingRelocationWindow>>();
          if (!item->windowReader)
            item->windowReader = std::make_unique<AsyncNativeInspection<HoldingWindowObservation, 2000>>();
          item->windowObservation = std::make_unique<NativePlacementVerification>(
              NativePlacementVerification::AsyncProbe([current, readWindow, inspectWindow, placementStarted, observed](
                                                          NativePlacementVerification::ObservationCompletion finish
                                                      ) {
                using Observation = NativePlacementVerification::Observation;
                auto *item = current();
                if (!item) {
                  finish(Observation::Invalid, "Source authority changed before the native read");
                  return;
                }
                const bool accepted = item->windowReader->request(
                    [inspectWindow, started = *placementStarted] { return inspectWindow(started); },
                    [current, readWindow, observed, finish](std::optional<HoldingWindowObservation> read) {
                      if (!read || !current()) {
                        finish(Observation::Invalid, "Native window read expired or source authority changed");
                        return;
                      }
                      bool pending = false;
                      *observed = readWindow(*read, &pending);
                      finish(
                          *observed ? Observation::Verified
                          : pending ? Observation::Pending
                                    : Observation::Invalid,
                          pending ? "Native window read is temporarily unavailable" : "Native window read was rejected"
                      );
                    }
                );
                if (!accepted)
                  finish(
                      Observation::Invalid, "Native window read is busy or process inspection capacity is exhausted"
                  );
              }),
              [current, observed, expected, complete = std::move(complete)](bool success, QString reason) {
                lifecycleDiagnostic(
                    "Host", "source.holding.window.wait", success ? "completed" : "failed",
                    success ? "Fresh window observation completed" : reason, {{"windowId", qint64(expected.id)}}
                );
                auto *item = current();
                if (item)
                  item->windowObservation.reset();
                complete(success && item ? *observed : std::nullopt);
              }
          );
          item->windowObservation->issued();
        };
        access.display = [this, layoutCurrent]() -> std::optional<HoldingResizeDisplay> {
          if (!layoutCurrent())
            return std::nullopt;
          QString reason;
          const auto observed = holding.verifiedSnapshot(&reason);
          if (!observed) {
            lifecycleDiagnostic("Host", "source.holding.display", "failed", reason);
            return std::nullopt;
          }
          return observed;
        };
        access.persist = [this, current, sourceTransaction] {
          lifecycleDiagnostic("Host", "source.holding.journal", "started", "Persist window placement intent");
          const bool persisted = current() && current()->session.journaled &&
                                 sourceTransaction->arm([&] { return current() && writeJournal() && current(); });
          lifecycleDiagnostic(
              "Host", "source.holding.journal", persisted ? "completed" : "failed", "Placement journal returned"
          );
          return persisted;
        };
        access.placeAndObserve = [this, current, layoutCurrent, sourceTransaction, placementStarted, window,
                                  guardFailed, expected, confirm = access.observeWindow](
                                     HoldingPlacement plan, HoldingRelocationAccess::WindowCompletion complete
                                 ) {
          if (!current() || !sourceTransaction->attemptMutation()) {
            complete(std::nullopt);
            return;
          }
          *placementStarted = true;
          QString displayReason;
          const auto display = holding.verifiedSnapshot(&displayReason);
          if (!display) {
            guardFailed(displayReason);
            complete(std::nullopt);
            return;
          }
          const auto placementCurrent = [this, current, layoutCurrent, display, guardFailed] {
            const auto refused = [&](const QString &reason) {
              guardFailed(reason);
              return false;
            };
            if (!layoutCurrent())
              return refused("Source authority or physical layout changed during placement");
            // The just-completed placement worker observed both permissions
            // and exact source identity. Keep owner/layout/holding checks here;
            // repeating TCC IPC on this thread would block its watchdog again.
            if (!current())
              return false;
            QString reason;
            const auto observed = holding.verifiedSnapshot(&reason);
            if (!observed)
              return refused(reason);
            if (observed->id != display->id || !sameGeometry(observed->bounds, display->bounds)) {
              lifecycleDiagnostic(
                  "Host", "source.holding.display-change", "failed", "Compare retained and current holding display",
                  {{"expectedId", qint64(display->id)},
                   {"observedId", qint64(observed->id)},
                   {"expectedBounds", diagnosticRect(display->bounds)},
                   {"observedBounds", diagnosticRect(observed->bounds)}}
              );
              return refused("The verified holding display identity or bounds changed during placement");
            }
            return current() != nullptr;
          };
          auto placement = std::make_shared<ObservedPlacement>(
              window->get(), expected, plan.destination, [current] { return current() != nullptr; }, placementCurrent,
              confirm, std::move(complete)
          );
          current()->placement = placement;
          placement->start(plan.resize);
        };
        relocateHoldingWindow(
            {session, epoch}, paintedGeometry, std::move(access),
            [this, alive, current, expected, firstGuardFailure, failed, commit](HoldingRelocationResult result) {
              if (!alive)
                return;
              auto *e = current();
              if (e)
                e->placement.reset();
              if (!e || result.status != HoldingRelocationResult::Status::Applied) {
                lifecycleDiagnostic(
                    "Host", "source.holding.transaction", "failed", "Holding placement transaction did not complete",
                    {{"failureStep", QString::fromLatin1(result.failureStep)},
                     {"status", int(result.status)},
                     {"firstGuardFailure", *firstGuardFailure}}
                );
                failed("Holding display placement did not verify; restoring source window");
                return;
              }
              e->session.source = result.actual;
              e->moved = true;
              QJsonArray physicalBounds;
              if (physicalAtExport)
                for (const auto &output : *physicalAtExport)
                  physicalBounds.append(diagnosticRect(output.bounds));
              lifecycleDiagnostic(
                  "Host", "source.hidden", "completed", "Source placement verified on the hidden display",
                  {{"windowId", qint64(expected.id)},
                   {"sourcePid", qint64(expected.pid)},
                   {"actualFrame", diagnosticRect(result.actual)},
                   {"holdingBounds", diagnosticRect(holding.bounds())},
                   {"physicalBounds", physicalBounds}}
              );
              ++e->session.geometry;
              updateCapture(*e);
              commit();
            }
        );
        return;
      } else {
        failed("Holding display changed before placement; restoring source");
        return;
      }
    }
    commit();
  }
  bool post(
      Entry &e, CGEventRef event, CGEventFlags modifiers, NativeHostLifecycle::Admission admitted, bool cleanup = false
  )
  {
    const bool keyboard =
        event && (CGEventGetType(event) == kCGEventKeyDown || CGEventGetType(event) == kCGEventKeyUp ||
                  CGEventGetType(event) == kCGEventFlagsChanged);
    if (cleanup) {
      bool missing = false;
      const auto observed = identity(e.identity.id, &missing);
      if (missing || (observed && (observed->pid != e.identity.pid || observed->launch != e.identity.launch)))
        return true; // Natural child dismissal cannot post to a replacement.
    }
    if (keyboard && !focusMatches(e, cleanup)) {
      // A sheet can share its parent's AXFocusedWindow while owning AppKit key
      // dispatch. Do not redirect the parent's release into that child or claim
      // successful cleanup. Restore remains possible with this latch closed.
      if (cleanup)
        originalCleanupFailed = true;
      return false;
    }
    if (!event || (!cleanup && !lifecycle->current(admitted)) || !AXIsProcessTrusted() ||
        launchTime(e.identity.pid) != e.identity.launch)
      return false;
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, syntheticEventTag);
    CGEventSetFlags(event, modifiers);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, e.identity.id);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, e.identity.id);
    if (!cleanup && !lifecycle->current(admitted))
      return false;
    CGEventPostToPid(e.identity.pid, event);
    return true;
  }
  CGEventRef pointerEvent(
      Entry &e, CGEventType type, std::uint32_t button, CGEventFlags modifiers, std::int64_t eventNumber = 0,
      int clicks = 0
  )
  {
    auto event = targetedPointerEvent(
        eventSource, e.identity.id, e.session.source, {e.pointer.x(), e.pointer.y()}, type, button, modifiers,
        eventNumber, clicks
    );
    if (!event) {
      // Native construction can fail while a caller retains an Entry. Report
      // after that caller unwinds rather than allowing onError to destroy it.
      QTimer::singleShot(0, q, [this] {
        error("macOS targeted pointer construction failed; private window-location API required");
      });
    }
    return event;
  }
  bool
  key(Entry &e, const KeyPress &press, bool down, bool repeat = false, NativeHostLifecycle::Admission admitted = {})
  {
    CF<CGEventRef> event(CGEventCreateKeyboardEvent(eventSource, press.code, down));
    if (!event)
      return false;
    if (modifier(press.code))
      CGEventSetType(event.get(), kCGEventFlagsChanged);
    CGEventSetIntegerValueField(event.get(), kCGKeyboardEventAutorepeat, repeat);
    if (!press.text.isEmpty() && !(press.flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl))) {
      CGEventKeyboardSetUnicodeString(
          event.get(), press.text.size(), reinterpret_cast<const UniChar *>(press.text.utf16())
      );
    }
    return post(e, event.get(), press.flags, admitted, !down);
  }
  bool button(
      Entry &e, std::uint32_t code, bool down, CGEventFlags modifiers = 0, int clicks = 1,
      NativeHostLifecycle::Admission admitted = {}
  )
  {
    const CGEventType type = code == 0   ? (down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp)
                             : code == 1 ? (down ? kCGEventRightMouseDown : kCGEventRightMouseUp)
                                         : (down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp);
    if (down)
      e.buttons[code] = {++mouseSequence, clicks};
    const auto found = e.buttons.find(code);
    const auto number = found == e.buttons.end() ? ++mouseSequence : found->second.first;
    if (!down && found != e.buttons.end()) {
      clicks = found->second.second;
      e.buttons.erase(found);
    }
    CF<CGEventRef> event(pointerEvent(e, type, code, modifiers, number, clicks));
    if (event) {
      CGEventSetIntegerValueField(event.get(), kCGMouseEventClickState, clicks);
      if (post(e, event.get(), modifiers, admitted, !down))
        return true;
    }
    if (down)
      e.buttons.erase(code);
    return false;
  }
  void
  releases(std::optional<Owner> owner = std::nullopt, KeyboardRouteReason reason = KeyboardRouteReason::FocusChanged)
  {
    const QPointer<NativeHost> alive(q);
    if (!owner || *owner == focusOwner)
      clipboardMonitor->resetBaseline();
    if (const auto binding = originalInput.binding(); binding && (!owner || binding->owner == *owner))
      revokeOriginalInput(*binding);
    Owner revoked;
    std::uint64_t revokedRequest = 0;
    if (!owner || *owner == focusOwner) {
      revoked = focusOwner;
      revokedRequest = focusOwnerRequest;
      focus.revoke();
      focusOwner = {};
      focusOwnerRequest = 0;
      focusOwnerRevision = 0;
    }
    for (const auto &press : ledger.release(owner)) {
      auto *e = entry(press.owner.session, press.owner.epoch);
      if (press.keyboard) {
        const auto saved = keys.find({press.owner.session, press.code});
        if (saved != keys.end()) {
          auto release = saved->second;
          release.flags = 0;
          if (e)
            key(*e, release, false);
          keys.erase(saved);
        }
      } else if (e)
        button(*e, press.code, false);
    }
    invalidateKeyboard(reason, owner);
    if (alive && revoked.session && revokedRequest && !destroying && q->onFocused) {
      // Revoke the acknowledged request, not a newer request already received
      // by input(). Clear ownership before the callback can echo a release.
      CallbackScope scope(*this);
      q->onFocused(revoked.session, revoked.epoch, 0, revokedRequest);
    }
  }
  bool setFocus(Entry &e, std::uint64_t request, NativeHostLifecycle::Admission admitted)
  {
    if (!lifecycle->current(admitted))
      return false;
    const QPointer<NativeHost> alive(q);
    const Owner owner{e.session.id, e.session.epoch};
    const auto pid = e.identity.pid;
    CF<AXUIElementRef> window(static_cast<AXUIElementRef>(CFRetain(e.window)));
    releases();
    // A release/invalidation callback may have processed a newer focus request.
    // Do not overwrite that lease or acknowledge the now-obsolete request.
    const auto current = [&]() -> Entry * {
      if (!alive || !lifecycle->current(admitted))
        return nullptr;
      auto *item = entry(owner.session, owner.epoch);
      return item && item->session.phase == Phase::Remote && item->focusRequest == request && !focusOwner.session &&
                     CFEqual(item->window, window.get())
                 ? item
                 : nullptr;
    };
    if (!current())
      return false;
    CF<AXUIElementRef> app(AXUIElementCreateApplication(pid));
    if (!app)
      return false;
    AXUIElementSetMessagingTimeout(app.get(), 0.25f);
    if (!current()->family) {
      AXUIElementPerformAction(window.get(), kAXRaiseAction);
      if (!current())
        return false;
      AXUIElementSetAttributeValue(window.get(), kAXMainAttribute, kCFBooleanTrue);
      if (!current())
        return false;
      AXUIElementSetAttributeValue(app.get(), kAXFocusedWindowAttribute, window.get());
      if (!current())
        return false;
      [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] activateWithOptions:0];
    }
    // Attached sheets/menus already own the native application's interaction.
    // Raising or making the parent key here could dismiss the very child whose
    // Viewer requested focus. Accept only its existing exact focus ancestry.
    if (!current())
      return false;
    if (handleAssociatedChild(owner) || !alive)
      return false;
    CF<CFTypeRef> focused(attribute(app.get(), kAXFocusedWindowAttribute));
    if (!current())
      return false;
    if (!focusMatches(*current())) {
      error("The app did not accept focus for this window");
      return false;
    }
    focusOwner = owner;
    const auto revision = focus.request(focusOwner);
    focus.acknowledge(focusOwner, revision);
    focusOwnerRequest = request;
    focusOwnerRevision = revision;
    clipboardMonitor->resetBaseline();
    for (auto &[id, other] : entries)
      updateCapture(*other);
    if (lifecycle->current(admitted) && q->onFocused) {
      CallbackScope scope(*this);
      q->onFocused(owner.session, owner.epoch, revision, request);
    }
    return true;
  }
  void pressClose(Owner owner, std::uint64_t geometry, std::uint64_t revision, NativeHostLifecycle::Admission admitted)
  {
    // Only a deliberate red-button release asks AppKit to close a document.
    // The viewer's own Close, disconnect and cancellation still restore it.
    const QPointer<NativeHost> alive(q);
    const auto current = [&]() -> Entry * {
      if (!alive || !lifecycle->current(admitted) || callbackDepth || keyboardAdmission.blocksPointers() ||
          ledger.size() || !focus.permits(owner, revision) || focusOwner != owner)
        return nullptr;
      auto *item = entry(owner.session, owner.epoch);
      return item && !item->family && !familyBlocked(*item) && item->visible && item->macFrame &&
                     (item->macFrame->enabled & (1 << MacWindowFrame::Close)) &&
                     item->session.acceptsInput(owner.epoch, geometry) && item->capture && !item->capture->stopped &&
                     !item->capture->failurePending
                 ? item
                 : nullptr;
    };
    const auto *e = current();
    if (!e)
      return;
    const auto expected = e->identity;
    const auto frame = e->session.source;
    CF<AXUIElementRef> window(static_cast<AXUIElementRef>(CFRetain(e->window)));
    CF<CFTypeRef> candidate(attribute(window.get(), kAXCloseButtonAttribute));
    const auto button = element(candidate.get());
    if (!button)
      return;
    const auto attributes = readNativeAttributes(
        button,
        std::array<CFStringRef, 4>{kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXWindowAttribute}
    );
    CGWindowID id = 0;
    if (!attributes.get(0) || !CFEqual(attributes.get(0), kAXButtonRole) || !attributes.get(1) ||
        !CFEqual(attributes.get(1), kAXCloseButtonSubrole) || attributes.get(2) != kCFBooleanTrue ||
        !attributes.get(3) || !CFEqual(attributes.get(3), window.get()) || axWindowId(button, id) != kAXErrorSuccess ||
        id != expected.id)
      return;
    const auto actual = bounds(window.get());
    const auto native = identity(expected.id);
    const auto app = NSWorkspace.sharedWorkspace.frontmostApplication;
    e = current();
    if (!e || !actual || !native || !app || app.processIdentifier != expected.pid || native->pid != expected.pid ||
        native->launch != expected.launch || !sameGeometry(native->frame, frame) || !sameGeometry(*actual, frame) ||
        !CFEqual(e->window, window.get()) || !focusMatches(*e) || !current())
      return;
    const auto status = AXUIElementPerformAction(button, kAXPressAction);
    windowDragDiagnostic(
        "window.close", status == kAXErrorSuccess ? "pressed" : "failed", "Requested close on the exact AppKit window"
    );
  }
  void input(std::uint64_t session, std::uint64_t epoch, const QJsonObject &event)
  {
    const SlowOperationDiagnostic timing("Host", "native.input");
    const auto admitted = lifecycle->admission();
    const QPointer<NativeHost> alive(q);
    auto *e = entry(session, epoch);
    if (!e)
      return;
    const Owner owner{session, epoch};
    const auto kind = event["kind"].toString();
    if (kind == "dismiss") {
      if (!admitted || callbackDepth || !familiesEnabled || !e->family || !e->family->dismissible() ||
          !familyPresented(*e) || e->session.phase != Phase::Remote ||
          integer(event["geometry"]) != e->session.geometry || !familyCurrent(*e))
        return;
      const auto expected = e->identity;
      CF<AXUIElementRef> window(static_cast<AXUIElementRef>(CFRetain(e->window)));
      const auto valid = [&] {
        if (!alive || !lifecycle->current(admitted))
          return false;
        const auto *current = entry(session, epoch);
        const auto native = identity(expected.id);
        const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
        const auto frame = bounds(window.get());
        return current && familyCurrent(*current) && native && native->pid == expected.pid &&
               native->launch == expected.launch && frame && sameGeometry(*frame, current->session.source) &&
               sameGeometry(native->frame, *frame) && active && active.processIdentifier == expected.pid &&
               CFEqual(current->window, window.get());
      };
      if (!valid())
        return;
      if (familyRoot(focusOwner) == familyRoot(owner))
        releases(focusOwner, KeyboardRouteReason::FocusChanged);
      if (!valid())
        return;
      CFArrayRef actions = nullptr;
      const auto copied = AXUIElementCopyActionNames(window.get(), &actions);
      CF<CFArrayRef> ownedActions(actions);
      if (!valid())
        return;
      if (copied != kAXErrorSuccess || !actions ||
          !CFArrayContainsValue(actions, CFRangeMake(0, CFArrayGetCount(actions)), kAXCancelAction) ||
          AXUIElementPerformAction(window.get(), kAXCancelAction) != kAXErrorSuccess) {
        failFamily(owner, "The attached popup does not expose exact Accessibility cancellation");
      }
      return;
    }
    if (kind != "release" && kind != "visibility") {
      if (handleAssociatedChild(owner) || !alive)
        return;
      e = entry(session, epoch);
      if (!e)
        return;
    }
    // Owner releases remain valid after geometry/focus changes and never release
    // another session's keys. This is also the focus-cancellation path.
    if (kind == "release") {
      releases(owner);
      return;
    }
    if (kind == "visibility") {
      if (!event["visible"].isBool())
        return;
      e->visible = event["visible"].toBool();
      if (!e->visible) {
        if (focusOwner != owner && familyContains(focusOwner, owner)) {
          releases(focusOwner, KeyboardRouteReason::Hidden);
          if (!alive)
            return;
        }
        releases(owner, KeyboardRouteReason::Hidden);
      }
      if (alive)
        if (auto *current = entry(session, epoch))
          updateCapture(*current);
      return;
    }
    const auto code = integer(event["code"], 0x01ffffff);
    const bool down = event["down"].toBool();
    // Up events follow the ledger owner, even if the focus lease was superseded.
    if ((kind == "key" || kind == "button") && event["down"].isBool() && !down && code) {
      if (!ledger.up(kind == "key", std::uint32_t(*code), owner))
        return;
      if (kind == "key") {
        auto saved = keys.find({session, std::uint32_t(*code)});
        if (saved != keys.end()) {
          auto release = saved->second;
          release.flags = flags(integer(event["modifiers"], UINT32_MAX).value_or(0));
          key(*e, release, false);
          keys.erase(saved);
        }
      } else if (*code <= 15) {
        const auto x = event["x"].toDouble(NAN), y = event["y"].toDouble(NAN);
        if (std::isfinite(x) && std::isfinite(y) && x >= 0 && y >= 0 && x < e->session.source.width &&
            y < e->session.source.height)
          e->pointer = QPointF(x, y);
        button(
            *e, std::uint32_t(*code), false, flags(integer(event["modifiers"], UINT32_MAX).value_or(0)),
            int(std::clamp(integer(event["clickCount"], 3).value_or(1), std::uint64_t(1), std::uint64_t(3)))
        );
      }
      return;
    }
    if (!admitted)
      return;
    auto geometry = integer(event["geometry"]);
    if (!geometry || !e->session.acceptsInput(epoch, *geometry) || !AXIsProcessTrusted())
      return;
    if (kind == "focus") {
      const auto request = integer(event["request"]);
      if (request && *request > e->focusRequest) {
        e->focusRequest = *request;
        setFocus(*e, *request, admitted);
      }
      return;
    }
    auto revision = integer(event["focusRevision"]);
    const bool permitted = revision && focus.permits(owner, *revision);
    if (!permitted)
      return;
    if (kind == "window-close") {
      if (event.size() == 3)
        pressClose(owner, *geometry, *revision, admitted);
      return;
    }
    const auto modifiers = flags(integer(event["modifiers"], UINT32_MAX).value_or(0));
    if (kind == "key") {
      if (keyboardAdmission.blocksKeys() || !code || !event["down"].isBool() || !down)
        return;
      auto text = event["text"].toString().left(32);
      auto native = keyCode(std::uint32_t(*code));
      if (!native && text.isEmpty())
        return;
      // A printable Unicode fallback is safe for text insertion. Guessing a
      // physical key for a shortcut could execute an unrelated app command.
      if (!native && (modifiers & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl)))
        return;
      const bool repeat = event["repeat"].toBool();
      auto saved = keys.find({session, std::uint32_t(*code)});
      if (repeat) {
        if (ledger.ownerOf(true, std::uint32_t(*code)) == owner && saved != keys.end()) {
          // The physical key owner survives a modifier change. Its repeated
          // characters and flags must follow the current validated event.
          saved->second.flags = modifiers;
          saved->second.text = text;
          key(*e, saved->second, true, true, admitted);
        }
        return;
      }
      if (!ledger.down(true, std::uint32_t(*code), owner))
        return;
      KeyPress press{native.value_or(CGKeyCode(kVK_ANSI_A)), text, modifiers};
      keys[{session, std::uint32_t(*code)}] = press;
      if (!key(*e, press, true, false, admitted)) {
        ledger.up(true, std::uint32_t(*code), owner);
        keys.erase({session, std::uint32_t(*code)});
      }
      return;
    }
    if (keyboardAdmission.blocksPointers())
      return;
    const auto x = event["x"].toDouble(NAN), y = event["y"].toDouble(NAN);
    if (!std::isfinite(x) || !std::isfinite(y) || x < 0 || y < 0 || x >= e->session.source.width ||
        y >= e->session.source.height)
      return;
    e->pointer = QPointF(x, y);
    if (kind == "button") {
      if (code && *code <= 15 && event["down"].isBool() && down && ledger.down(false, std::uint32_t(*code), owner)) {
        if (!button(
                *e, std::uint32_t(*code), true, modifiers,
                int(std::clamp(integer(event["clickCount"], 3).value_or(1), std::uint64_t(1), std::uint64_t(3))),
                admitted
            ))
          ledger.up(false, std::uint32_t(*code), owner);
      }
    } else if (kind == "move") {
      CGEventType type = kCGEventMouseMoved;
      CGMouseButton active = kCGMouseButtonLeft;
      for (unsigned button = 0; button <= 15; ++button)
        if (ledger.ownerOf(false, button) == owner) {
          active = CGMouseButton(button);
          type = button == 0   ? kCGEventLeftMouseDragged
                 : button == 1 ? kCGEventRightMouseDragged
                               : kCGEventOtherMouseDragged;
          break;
        }
      CF<CGEventRef> motion(pointerEvent(*e, type, active, modifiers));
      post(*e, motion.get(), modifiers, admitted);
    } else if (kind == "scroll") {
      const double dx = event["dx"].toDouble(NAN), dy = event["dy"].toDouble(NAN);
      if (!std::isfinite(dx) || !std::isfinite(dy) || std::abs(dx) > 10000 || std::abs(dy) > 10000)
        return;
      CF<CGEventRef> source(
          CGEventCreateScrollWheelEvent(eventSource, kCGScrollEventUnitPixel, 2, qRound(dy), qRound(dx))
      );
      CF<CGEventRef> scroll(pointerEvent(*e, kCGEventScrollWheel, 0, modifiers));
      if (scroll && source) {
        for (const auto field :
             {kCGScrollWheelEventDeltaAxis1, kCGScrollWheelEventDeltaAxis2, kCGScrollWheelEventPointDeltaAxis1,
              kCGScrollWheelEventPointDeltaAxis2, kCGScrollWheelEventIsContinuous, kCGScrollWheelEventScrollPhase,
              kCGScrollWheelEventMomentumPhase})
          CGEventSetIntegerValueField(scroll.get(), field, CGEventGetIntegerValueField(source.get(), field));
        for (const auto field : {kCGScrollWheelEventFixedPtDeltaAxis1, kCGScrollWheelEventFixedPtDeltaAxis2})
          CGEventSetDoubleValueField(scroll.get(), field, CGEventGetDoubleValueField(source.get(), field));
        post(*e, scroll.get(), modifiers, admitted);
      }
    }
  }
  void resizeWindow(std::uint64_t session, std::uint64_t epoch, int width, int height, std::uint64_t request)
  {
    const auto admitted = lifecycle->admission();
    const QPointer<NativeHost> alive(q);
    auto *e = entry(session, epoch);
    if (!admitted || !e || e->family || familyBlocked(*e) || e->session.phase != Phase::Remote || width < 64 ||
        height < 64 || width > 8192 || height > 8192 || request > maxJsonInteger)
      return;
    if (e->moved) {
      const auto current = [&]() -> Entry * {
        if (!alive || !lifecycle->current(admitted))
          return nullptr;
        auto *item = entry(session, epoch);
        return item && item->moved && item->session.phase == Phase::Remote &&
                       launchTime(item->identity.pid) == item->identity.launch
                   ? item
                   : nullptr;
      };
      HoldingResizeAccess access;
      access.display = [&]() -> std::optional<HoldingResizeDisplay> {
        const auto outputs = physicalOutputSnapshot();
        if (!current() || !holding.available() || !physicalAtExport || !outputs ||
            !samePhysicalOutputLayout(*physicalAtExport, *outputs))
          return std::nullopt;
        return HoldingResizeDisplay{holding.displayId(), holding.bounds()};
      };
      access.window = [&]() -> std::optional<Rect> {
        auto *item = current();
        return item ? bounds(item->window) : std::nullopt;
      };
      access.persist = [&] {
        releases(Owner{session, epoch}, KeyboardRouteReason::GeometryChanged);
        auto *item = current();
        return item && item->session.journaled && writeJournal();
      };
      access.move = [&](Point point) {
        auto *item = current();
        CGPoint position{point.x, point.y};
        CF<AXValueRef> value(AXValueCreate(kAXValueTypeCGPoint, &position));
        return item && value &&
               AXUIElementSetAttributeValue(item->window, kAXPositionAttribute, value.get()) == kAXErrorSuccess;
      };
      access.resize = [&](double requestedWidth, double requestedHeight) {
        auto *item = current();
        CGSize size{requestedWidth, requestedHeight};
        CF<AXValueRef> value(AXValueCreate(kAXValueTypeCGSize, &size));
        return item && value &&
               AXUIElementSetAttributeValue(item->window, kAXSizeAttribute, value.get()) == kAXErrorSuccess;
      };
      const auto fitted = captureSettings.holdingResize(width, height);
      const auto result = resizeHoldingWindow(fitted.width, fitted.height, access);
      if (!alive)
        return;
      if (result.status == HoldingResizeResult::Status::Restore) {
        error("Holding-display resize did not verify; restoring the source window");
        if (alive)
          restore(session);
        return;
      }
      e = current();
      if (!e)
        return;
      e->resizeRequest = request;
      if (result.status == HoldingResizeResult::Status::Applied) {
        e->session.source = result.actual;
        ++e->session.geometry;
        updateCapture(*e);
      } else {
        error("Requested source size cannot be safely applied inside the holding display");
        e = current();
        if (!e)
          return;
      }
      opened(*e);
      return;
    }
    releases(Owner{session, epoch}, KeyboardRouteReason::GeometryChanged);
    if (!alive || !lifecycle->current(admitted))
      return;
    e = entry(session, epoch);
    if (!e || !e->session.journaled || !writeJournal() || !alive || !lifecycle->current(admitted))
      return;
    e->resizeRequest = request;
    CGSize size{CGFloat(width), CGFloat(height)};
    CF<AXValueRef> value(AXValueCreate(kAXValueTypeCGSize, &size));
    if (AXUIElementSetAttributeValue(e->window, kAXSizeAttribute, value.get()) != kAXErrorSuccess) {
      error("This app window does not support resizing through Accessibility");
      if (alive)
        if (auto *current = entry(session, epoch))
          opened(*current);
      return;
    }
    if (auto actual = bounds(e->window))
      e->session.source = *actual;
    if (!lifecycle->current(admitted))
      return;
    ++e->session.geometry;
    updateCapture(*e);
    opened(*e);
  }
  void requestKeyframe(std::uint64_t session, std::uint64_t epoch)
  {
    if (!lifecycle->admission())
      return;
    auto *e = entry(session, epoch);
    if (!e || !e->capture)
      return;
    auto capture = e->capture;
    capture->restartGop();
    dispatch_async(capture->queue, ^{
      if (!capture->stopped && capture->lastImage)
        encodeImage(capture, capture->lastImage, true);
    });
  }
  void retireChild(Owner owner)
  {
    auto *e = entry(owner.session, owner.epoch);
    if (!e || !e->family)
      return;
    if (e->session.phase != Phase::Returning)
      e->session.beginReturn();
    if (callbackDepth) {
      QTimer::singleShot(10, q, [this, owner] { retireChild(owner); });
      return;
    }
    const QPointer<NativeHost> alive(q);
    std::vector<Owner> children;
    for (const auto &[id, child] : entries)
      if (child->family && child->family->parent == owner)
        children.push_back({id, child->session.epoch});
    for (const auto child : children) {
      retireChild(child);
      if (!alive)
        return;
    }
    releases(owner, KeyboardRouteReason::Returned);
    if (!alive || !(e = entry(owner.session, owner.epoch)))
      return;
    const auto capture = e->capture;
    SCStream *stream = e->stream;
    DFWindowStream *delegate = e->delegate;
    capture->shutdown();
    [stream stopCaptureWithCompletionHandler:^(NSError *) {
      (void)stream;
      (void)delegate;
    }];
    entries.erase(owner.session);
    if (!destroying && q->onClosed) {
      CallbackScope scope(*this);
      q->onClosed(owner.session);
    }
  }
  NativeSourceReturnResult restore(std::uint64_t session, bool raise = true, std::optional<Rect> requested = {})
  {
    lifecycleDiagnostic(
        "Host", "source.restore", "started", "Restore source and release input", {{"session", QString::number(session)}}
    );
    const QPointer<NativeHost> alive(q);
    auto found = entries.find(session);
    if (found == entries.end())
      return NativeSourceReturnResult::Aborted;
    if (found->second->family) {
      const auto root = familyRoot({session, found->second->session.epoch});
      if (root.session && root.session != session)
        return restore(root.session, raise, requested);
      retireChild({session, found->second->session.epoch});
      return NativeSourceReturnResult::Closed;
    }
    const Owner root{session, found->second->session.epoch};
    if (windowDragDiagnosticsEnabled() && found->second->windowDrag &&
        found->second->session.phase == Phase::Preparing) {
      const auto &preview = *found->second;
      windowDragDiagnostic(
          "drag.rollback", "observed", "Returning a provisional window before commit",
          {{"sample", preview.capture && preview.capture->lastSample.load() != 0},
           {"firstFrame", preview.session.firstFrame},
           {"painted", preview.windowDrag->paintedGeometry() == preview.session.geometry},
           {"buttonUp", preview.dragRealRelease.has_value()},
           {"releaseFrame", preview.dragReleaseFrameObserved},
           {"relocating", preview.relocating}}
      );
    }
    if (found->second->session.phase != Phase::Returning)
      found->second->session.beginReturn();
    found->second->pendingChild.reset();
    found->second->windowObservation.reset();
    if (found->second->windowReader)
      found->second->windowReader->cancel();
    if (found->second->placement) {
      found->second->placement->cancel();
      found->second->placement.reset();
    }
    std::vector<Owner> children;
    for (const auto &[id, child] : entries)
      if (child->family && child->family->parent == root)
        children.push_back({id, child->session.epoch});
    for (const auto child : children) {
      retireChild(child);
      if (!alive)
        return NativeSourceReturnResult::Aborted;
    }
    found = entries.find(session);
    if (found == entries.end())
      return NativeSourceReturnResult::Aborted;
    const auto &e = *found->second;
    if (e.windowDrag)
      e.windowDrag->cancel();
    const Owner owner{session, e.session.epoch};
    const auto transaction = e.sourceTransaction;
    const auto expected = e.identity;
    const auto original = e.session.original;
    CF<AXUIElementRef> window(e.window ? static_cast<AXUIElementRef>(CFRetain(e.window)) : nullptr);
    const auto capture = e.capture;
    SCStream *stream = e.stream;
    DFWindowStream *delegate = e.delegate;
    raise = raise && !e.associatedReturn.blocked();
    const auto current = [&]() -> Entry * {
      if (!alive)
        return nullptr;
      auto *item = entry(owner.session, owner.epoch);
      return item && item->sourceTransaction == transaction && item->capture == capture ? item : nullptr;
    };
    const auto mayPlace = [&] {
      if (!current())
        return false;
      if (!requested)
        return true;
      const auto outputs = physicalOutputSnapshot();
      return !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft) && physicalAtExport &&
             outputs && samePhysicalOutputLayout(*physicalAtExport, *outputs);
    };
    NativeSourceReturnAccess access;
    access.current = [&] { return current() != nullptr; };
    access.fence = [&] {
      if (auto *item = current(); item && item->session.phase != Phase::Returning)
        item->session.beginReturn();
    };
    access.releaseInput = [&] {
      lifecycleDiagnostic("Host", "input.release", "started", "Release owned source input");
      releases(owner, KeyboardRouteReason::Returned);
      lifecycleDiagnostic("Host", "input.release", "completed", "Source input release returned");
    };
    access.stopCapture = [capture, stream, delegate] {
      lifecycleDiagnostic("Host", "capture.stop", "started", "Stop source capture");
      capture->shutdown();
      [stream stopCaptureWithCompletionHandler:^(NSError *failure) {
        lifecycleDiagnostic(
            "Host", "capture.stop", failure ? "failed" : "completed",
            failure ? string(failure.localizedDescription) : "Capture stop completed"
        );
        // Keep the stream and its output alive until asynchronous teardown ends.
        (void)stream;
        (void)delegate;
      }];
    };
    access.restoreSource = [&] {
      bool missing = false;
      const auto observed = identity(expected.id, &missing);
      if (!current())
        return false;
      if (missing || (observed && (observed->pid != expected.pid || observed->launch != expected.launch)))
        return true; // The old recipient is gone, never mutate its replacement.
      // A failed WindowServer query is not proof that the window disappeared.
      // Restoration can use retained AX identity only at the same process birth.
      const auto destination = requested ? requested : recoverFrame(original);
      if (!current() || !destination || launchTime(expected.pid) != expected.launch || !current() || !mayPlace())
        return false;
      if (requested ? !placeReturnedWindow(window.get(), expected, *requested, mayPlace)
                    : !setBounds(window.get(), *destination, mayPlace, "source.restore-place"))
        return false;
      if (mayPlace() && raise) {
        AXUIElementPerformAction(window.get(), kAXRaiseAction);
        if (requested && mayPlace())
          [[NSRunningApplication runningApplicationWithProcessIdentifier:expected.pid] activateWithOptions:0];
      }
      return current() != nullptr;
    };
    access.retainFailure = [&] {
      if (const auto *item = current()) {
        recovery.append(journalRecord(*item));
        error("Could not restore " + expected.title + "; journal retained for --recover");
      }
    };
    access.finish = [&] {
      if (!current())
        return;
      entries.erase(owner.session);
      writeJournal();
      if (!alive)
        return;
      if (!keepDragDisplay && entries.empty() && recovery.isEmpty())
        holding.shutdown();
      if (!destroying && q->onClosed) {
        CallbackScope scope(*this);
        q->onClosed(owner.session);
      }
    };
    const auto result = returnNativeSource(*transaction, access);
    lifecycleDiagnostic(
        "Host", "source.restore", result == NativeSourceReturnResult::Closed ? "completed" : "failed",
        result == NativeSourceReturnResult::Closed ? "Source return completed" : "Source return incomplete",
        {{"session", QString::number(session)}, {"result", int(result)}}
    );
    return result;
  }
  void restoreAll(KeyboardRouteReason reason = KeyboardRouteReason::Returned)
  {
    const QPointer<NativeHost> alive(q);
    keepDragDisplay = false;
    ++exportGeneration; // cancel pending AX-startup retries on disconnect/restore
    if (titlebarObservationRevision != std::numeric_limits<std::uint64_t>::max())
      ++titlebarObservationRevision;
    titlebar.reset();
    titlebarPress.reset();
    titlebarShareable = nil;
    dormant.reset();
    pinnedSlice.reset();
    titlebarOutputs.reset();
    releases(std::nullopt, reason);
    if (!alive)
      return;
    std::vector<std::uint64_t> ids;
    for (const auto &[id, unused] : entries)
      ids.push_back(id);
    for (auto id : ids) {
      restore(id);
      if (!alive)
        return;
    }
    if (entries.empty() && recovery.isEmpty())
      holding.shutdown();
  }
  void poll()
  {
    const auto admitted = lifecycle->admission();
    if (!recovered || !admitted || destroying || environmentInspection.busy())
      return;
    std::vector<Owner> owners;
    for (const auto &[id, e] : entries)
      owners.push_back({id, e->session.epoch});
    const auto generation = exportGeneration;
    const bool hasEntries = !owners.empty();
    const bool accepted = environmentInspection.request(
        [hasEntries] {
          @autoreleasepool {
            const auto started = std::chrono::steady_clock::now();
            auto layoutFinished = started, accessibilityFinished = started;
            const auto timing = qScopeGuard([&] {
              const auto finished = std::chrono::steady_clock::now();
              const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(finished - started).count();
              const auto micros = [](auto duration) {
                return qint64(std::chrono::duration_cast<std::chrono::microseconds>(duration).count());
              };
              if (elapsed >= 25)
                lifecycleDiagnostic(
                    "Host", "native.environment-inspection", "observed",
                    "Read-only display/permission check completed off the input thread",
                    {{"elapsedMs", qint64(elapsed)},
                     {"layoutUs", micros(layoutFinished - started)},
                     {"accessibilityUs", micros(accessibilityFinished - layoutFinished)},
                     {"capturePermissionUs", micros(finished - accessibilityFinished)},
                     {"requestedThreadQos", int(qos_class_self())}}
                );
            });
            EnvironmentObservation observed;
            if (hasEntries)
              observed.outputs = physicalOutputSnapshot();
            layoutFinished = accessibilityFinished = std::chrono::steady_clock::now();
            observed.accessibility = AXIsProcessTrusted();
            accessibilityFinished = std::chrono::steady_clock::now();
            observed.screenCapture = !hasEntries || CGPreflightScreenCaptureAccess();
            return observed;
          }
        },
        [this, admitted, generation, owners = std::move(owners)](std::optional<EnvironmentObservation> observed) {
          if (!lifecycle->current(admitted) || destroying || generation != exportGeneration)
            return;
          std::vector<Owner> current;
          for (const auto &[id, e] : entries)
            current.push_back({id, e->session.epoch});
          if (current != owners)
            return; // A later export cannot inherit an earlier inspection.
          if (!observed) {
            if (!entries.empty()) {
              const QPointer<NativeHost> alive(q);
              error("Native display/permission inspection failed or timed out; restoring exact source owners");
              if (alive)
                restoreAll(KeyboardRouteReason::AuthorityLost);
            }
            return;
          }
          pollObserved(*observed);
        }
    );
    if (!accepted && !entries.empty()) {
      const QPointer<NativeHost> alive(q);
      error("Native inspection capacity exhausted; restoring exact source owners");
      if (alive)
        restoreAll(KeyboardRouteReason::AuthorityLost);
    }
  }
  void pollObserved(const EnvironmentObservation &observed)
  {
    const SlowOperationDiagnostic timing("Host", "native.poll");
    if (titlebar && WindowDragTransaction::Clock::now() >= titlebarDeadline) {
      titlebar.reset();
      titlebarPress.reset();
      titlebarShareable = nil;
      dormant.reset();
      pinnedSlice.reset();
      titlebarOutputs.reset();
    }
    if (entries.empty())
      physicalAtExport.reset();
    else {
      const auto &outputs = observed.outputs;
      if (!physicalAtExport || !outputs || !samePhysicalOutputLayout(*physicalAtExport, *outputs)) {
        // A fresh bounded inspection from the 500 ms watchdog is a recovery
        // trigger, never proof that old compositor input was drained.
        error("Physical display disconnected, rotated or changed resolution; restoring exact source owners");
        restoreAll(KeyboardRouteReason::AuthorityLost);
        physicalAtExport.reset();
        return;
      }
    }
    if (observed.accessibility && !tap)
      installTap();
    const QPointer<NativeHost> childGuard(q);
    std::vector<Owner> parents;
    for (const auto &[id, e] : entries)
      parents.push_back({id, e->session.epoch});
    for (const auto owner : parents) {
      // Inventorying all of the app's other windows can block longer than
      // the held-motion heartbeat. Keep the per-source identity, geometry,
      // capture, permission and display watchdogs below active throughout.
      if (const auto *e = entry(owner.session, owner.epoch); e && awaitingDragReleaseFrame(*e))
        continue;
      if (!inputCoversNativeWatchdog(owner) && !preparationOwnsNativeObservation(owner))
        handleAssociatedChild(owner);
      if (!childGuard)
        return;
    }
    if (focusOwner.session && !inputCoversNativeWatchdog(focusOwner)) {
      auto *focused = entry(focusOwner.session, focusOwner.epoch);
      const auto active = NSWorkspace.sharedWorkspace.frontmostApplication;
      if (!focused || !active || active.processIdentifier != focused->identity.pid)
        releases();
      else {
        CF<AXUIElementRef> app(AXUIElementCreateApplication(focused->identity.pid));
        AXUIElementSetMessagingTimeout(app.get(), 0.25f);
        if (!focusMatches(*focused))
          releases();
      }
    }
    const auto now = QDateTime::currentMSecsSinceEpoch();
    std::vector<std::uint64_t> restoreIds;
    std::vector<Owner> retiredChildren;
    for (auto &[id, e] : entries) {
      if (e->associatedReturn.blocked())
        continue; // One separately queued, exact-parent return owns this entry.
      if (e->windowDrag && e->session.phase == Phase::Preparing && !e->windowDrag->current(e->windowDrag->binding())) {
        restoreIds.push_back(id);
        continue;
      }
      if (e->moved && !holding.available()) {
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::AuthorityLost);
        error("Holding display configuration changed; restoring source windows");
        restoreIds.push_back(id);
        continue;
      }
      if (!observed.accessibility || !observed.screenCapture ||
          (e->session.phase == Phase::Preparing && !e->windowDrag && now - e->started > prepareTimeoutMs)) {
        releases(
            Owner{id, e->session.epoch},
            e->session.phase == Phase::Preparing ? KeyboardRouteReason::Timeout : KeyboardRouteReason::AuthorityLost
        );
        error("Window export timed out or macOS permission was revoked; restoring source");
        restoreIds.push_back(id);
        continue;
      }
      const auto last = e->capture->lastSample.load();
      if (last && now - last > frameTimeoutMs) {
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::Timeout);
        error("Window capture stopped delivering frames; restoring source");
        restoreIds.push_back(id);
        continue;
      }
      // Every original input independently checks native ownership, focus,
      // geometry, minimized state and associated surfaces before posting.
      // The idle timer schedules those checks 500 ms after the last input;
      // do not block fresh mapped receipts with the same work here. Display,
      // permission, capture and preparation watchdogs above still run.
      if (inputCoversNativeWatchdog({id, e->session.epoch}))
        continue;
      if (preparationOwnsNativeObservation({id, e->session.epoch})) {
        // Continue the cheap process-lifetime check and all display,
        // permission, capture and preparation watchdogs above. The bounded
        // transaction owns window identity and geometry until it returns;
        // its observations never grant original-input authority.
        if (launchTime(e->identity.pid) != e->identity.launch) {
          restoreIds.push_back(id);
          continue;
        }
        if (e->holdingPending) {
          lifecycleDiagnostic(
              "Host", "source.holding.watchdog", "pending", "Display setup owns the pending source observation",
              {{"windowId", qint64(e->identity.id)}}
          );
        } else if (e->windowObservation) {
          e->windowObservation->changed();
        } else {
          e->placement->changed("Host watchdog requested a fresh source observation");
        }
        continue;
      }
      bool missing = false;
      auto current = identity(e->identity.id, &missing);
      if (e->family && (missing || (current && (!current->onScreen || current->pid != e->identity.pid ||
                                                current->launch != e->identity.launch)))) {
        retiredChildren.push_back({id, e->session.epoch});
        continue;
      }
      if (!familyCurrent(*e) || !current || current->pid != e->identity.pid || current->launch != e->identity.launch) {
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::AuthorityLost);
        restoreIds.push_back(id);
        continue;
      }
      CF<CFTypeRef> minimized(attribute(e->window, kAXMinimizedAttribute));
      if (minimized && CFEqual(minimized.get(), kCFBooleanTrue)) {
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::Hidden);
        restoreIds.push_back(id);
        continue;
      }
      AXError frameError = kAXErrorSuccess;
      auto actual = bounds(e->window, {}, &frameError);
      if (!actual) {
        lifecycleDiagnostic(
            "Host", "source.watchdog.frame", "failed", "Native source frame is unavailable outside placement",
            {{"windowId", qint64(e->identity.id)}, {"axError", int(frameError)}}
        );
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::AuthorityLost);
        restoreIds.push_back(id);
        continue;
      }
      if (e->moved && !CGRectContainsRect(rect(holding.bounds()), rect(*actual))) {
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::GeometryChanged);
        restoreIds.push_back(id);
        continue;
      }
      if (!sameGeometry(*actual, e->session.source)) {
        if (e->windowDrag && e->session.phase == Phase::Preparing) {
          // Desktop-independent capture does not change when the same window
          // moves. Resize invalidates the drag; translation updates only the
          // native pose used by commit/rollback, not the painted image identity.
          if (std::abs(actual->width - e->session.source.width) >= 0.25 ||
              std::abs(actual->height - e->session.source.height) >= 0.25) {
            restoreIds.push_back(id);
            continue;
          }
          e->session.source = *actual;
          continue;
        }
        releases(Owner{id, e->session.epoch}, KeyboardRouteReason::GeometryChanged);
        e->session.source = *actual;
        if (e->family) {
          const auto *parent = entry(e->family->parent.session, e->family->parent.epoch);
          if (parent)
            e->family->offset = {actual->x - parent->session.source.x, actual->y - parent->session.source.y};
        }
        ++e->session.geometry;
        if (e->windowDrag && e->session.phase == Phase::Preparing)
          e->windowDrag->geometryChanged(e->session.geometry);
        updateCapture(*e);
        opened(*e);
      }
      if (current->title != e->identity.title && !current->title.isEmpty()) {
        e->identity.title = current->title;
        opened(*e);
      }
    }
    for (const auto owner : retiredChildren) {
      retireChild(owner);
      if (!childGuard)
        return;
    }
    for (auto id : restoreIds) {
      restore(id);
      if (!childGuard)
        return;
    }
  }
};

NativeHost::NativeHost(QString journalPath, QObject *parent)
    : QObject(parent),
      m_impl(std::make_unique<Impl>(this, std::move(journalPath)))
{
}
NativeHost::~NativeHost() = default;
QJsonObject NativeHost::permissions()
{
  return {
      {"supported", true},
      {"screenCapture", bool(CGPreflightScreenCaptureAccess())},
      {"accessibility", bool(AXIsProcessTrusted())},
      {"targetedPointer", targetedPointerAvailable()},
      {"targetedPointerApi", "private CoreGraphics window-location SPI"},
      {"exactWindowIdentity", axWindowIdentityAvailable()},
      {"exactWindowIdentityApi", "private HIServices _AXUIElementGetWindow SPI"},
      {"holdingDisplay", HoldingDisplay::supported()},
      {"emergencyRestore", "Control+Option+Shift+Escape"}
  };
}
void NativeHost::requestPermissions()
{
  if (!CGPreflightScreenCaptureAccess())
    CGRequestScreenCaptureAccess();
  NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
  AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}
bool NativeHost::recover()
{
  m_impl->recoverJournal();
  return m_impl->recovered && m_impl->recovery.isEmpty();
}
void NativeHost::setWindowFamiliesEnabled(bool enabled)
{
  if (QThread::currentThread() == thread() && m_impl->entries.empty())
    m_impl->familiesEnabled = enabled;
}
void NativeHost::setHoldingDisplayEnabled(bool enabled)
{
  m_impl->holdingEnabled = enabled;
}
void NativeHost::prepareWindowDragDisplay()
{
  if (QThread::currentThread() != thread() || !m_impl->holdingEnabled || m_impl->keepDragDisplay ||
      !m_impl->lifecycle->admission() || !m_impl->recovered || m_impl->destroying || !m_impl->entries.empty() ||
      !m_impl->recovery.isEmpty() || m_impl->titlebarPress ||
      CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return;
  // A cold helper launch and two WindowServer layout changes can outlast the
  // entire release budget. Prepare only an empty display, never a window.
  // A later drop must still verify fresh display geometry and durable intent.
  m_impl->keepDragDisplay = true;
  m_impl->holding.createAsync(
      [alive = QPointer<NativeHost>(this)](bool ready, QString reason) {
        if (!alive)
          return;
        if (ready)
          alive->m_impl->windowButtons.prepare();
        else
          alive->m_impl->keepDragDisplay = false;
        windowDragDiagnostic(
            "drag.display", ready ? "ready" : "failed",
            ready ? QStringLiteral("Verified the empty holding display") : reason
        );
      },
      m_impl->captureSettings.holdingMode()
  );
}
bool NativeHost::setCaptureSettings(CaptureSettings settings)
{
  if (QThread::currentThread() != thread() || !validCaptureRate(settings.frameRate) || !m_impl->entries.empty() ||
      m_impl->keepDragDisplay || (settings.retina && !m_impl->holdingEnabled))
    return false;
  m_impl->captureSettings = settings;
  return true;
}
CaptureSettings NativeHost::captureSettings() const
{
  return m_impl->captureSettings;
}
void NativeHost::refresh()
{
  m_impl->refresh();
}
void NativeHost::exportWindow(std::uint32_t id)
{
  m_impl->exportWindow(id);
}
void NativeHost::observeWindowPointer(const LocalWindowPointer &pointer, bool splitPreview)
{
  if (QThread::currentThread() != thread())
    return;
  const QPointer<NativeHost> alive(this);
  m_impl->titlebar.reset();
  m_impl->titlebarPress.reset();
  m_impl->titlebarShareable = nil;
  m_impl->dormant.reset();
  m_impl->pinnedSlice.reset();
  m_impl->titlebarOutputs.reset();
  const bool canObserve = m_impl->titlebarObservationRevision != std::numeric_limits<std::uint64_t>::max();
  const auto revision = canObserve ? ++m_impl->titlebarObservationRevision : m_impl->titlebarObservationRevision;
  // Retain an exact real up for the coordinator's explicit Drop. It cannot
  // commit on its own, and another transition cancels the pending transaction.
  std::vector<WindowDragBinding> pending;
  for (const auto &[id, entry] : m_impl->entries) {
    if (!entry->windowDrag || entry->session.phase != Phase::Preparing)
      continue;
    const auto &binding = entry->windowDrag->binding();
    if (validLocalWindowPointer(pointer) && pointer.kind == LocalWindowPointer::Kind::Up &&
        pointer.captureEpoch == binding.captureEpoch && pointer.sequence > binding.pressSequence &&
        pointer.sourceTime > binding.pressTime && pointer.window == binding.window &&
        pointer.eventNumber == binding.eventNumber && !entry->dragRealRelease && entry->windowDrag->held())
      entry->dragRealRelease = pointer;
    else
      pending.push_back(binding);
  }
  for (const auto &binding : pending) {
    cancelWindowDrag(binding);
    if (!alive)
      return;
  }
  if (!canObserve || !validLocalWindowPointer(pointer) || pointer.kind != LocalWindowPointer::Kind::Down ||
      !pointer.window || pointer.clicks != 1 ||
      (pointer.flags & (originalKey::shiftFlag | originalKey::controlFlag | originalKey::optionFlag |
                        originalKey::commandFlag | originalKey::functionFlag)) ||
      !m_impl->lifecycle->admission() || m_impl->destroying)
    return;
  QString reason;
  auto observation = NativeTitlebarObservation::begin(pointer.window, {pointer.x, pointer.y}, &reason, [&] {
    if (alive && m_impl->titlebarObservationRevision == revision && m_impl->holdingEnabled &&
        qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") == 1 &&
        CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
      m_impl->resolveTitlebar(pointer.window);
  });
  windowDragDiagnostic(
      "drag.titlebar", observation ? "observed" : "refused",
      observation ? QStringLiteral("Retained the exact native title bar") : reason
  );
  const auto outputs = physicalOutputSnapshot();
  if (!alive || !observation || !outputs || m_impl->titlebarObservationRevision != revision ||
      !m_impl->lifecycle->admission() ||
      !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return;
  m_impl->titlebar = std::move(observation);
  m_impl->followPinnedGrip = splitPreview;
  m_impl->titlebarPress = pointer;
  m_impl->titlebarOutputs = outputs;
  m_impl->titlebarDeadline = WindowDragTransaction::Clock::now() + WindowDragTransaction::dragBudget;
  m_impl->resolveTitlebar();
}
std::optional<Owner> NativeHost::prepareWindowDrag(const WindowDragBinding &binding)
{
  if (QThread::currentThread() != thread() || !validWindowDragBinding(binding) ||
      binding.direction != WindowDragDirection::Export || binding.drag > maxJsonInteger ||
      binding.drag <= m_impl->lastWindowDrag || !m_impl->lifecycle->admission() || m_impl->destroying ||
      !m_impl->holdingEnabled)
    return std::nullopt;
  // Retire the request even when capture/identity admission fails. A delayed
  // retry must not export a later window that happens to reuse the native ID.
  m_impl->lastWindowDrag = binding.drag;
  const QPointer<NativeHost> alive(this);
  const auto press = m_impl->titlebarPress;
  if (!press || !m_impl->titlebar || !m_impl->titlebarOutputs ||
      WindowDragTransaction::Clock::now() >= m_impl->titlebarDeadline || press->captureEpoch != binding.captureEpoch ||
      press->sequence != binding.pressSequence || press->sourceTime != binding.pressTime ||
      press->window != binding.window || press->eventNumber != binding.eventNumber)
    return std::nullopt;
  // The top grip and prepare callbacks run synchronously in the same
  // admitted edge request. A different binding or observation cannot
  // consume the read. Other edges start their own check here.
  auto result = std::exchange(m_impl->earlyPermission, {});
  if (!result)
    result = m_impl->startPermission(binding);
  const auto retainedTitlebar = m_impl->titlebar;
  QString reason;
  const auto observed = retainedTitlebar->read(&reason);
  windowDragDiagnostic(
      "drag.movement", observed && observed->moved ? "observed" : "refused",
      observed ? QStringLiteral("Checked native window displacement") : reason
  );
  const auto outputs = physicalOutputSnapshot();
  if (!alive || !observed || !observed->moved || m_impl->titlebar != retainedTitlebar || !outputs ||
      !m_impl->titlebarOutputs || !samePhysicalOutputLayout(*m_impl->titlebarOutputs, *outputs) ||
      m_impl->titlebarPress != press ||
      !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return std::nullopt;
  m_impl->exportWindow(binding.window, 0, binding, std::move(result));
  if (!alive)
    return std::nullopt;
  for (const auto &[id, entry] : m_impl->entries)
    if (entry->windowDrag && entry->windowDrag->binding() == binding && entry->windowDrag->current(binding) &&
        entry->session.phase == Phase::Preparing)
      return Owner{id, entry->session.epoch};
  return std::nullopt;
}
std::optional<std::int32_t> NativeHost::topWindowGripY(const WindowDragBinding &binding) const
{
  if (QThread::currentThread() != thread() || !m_impl->lifecycle->admission() || !m_impl->titlebar ||
      !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return {};
  for (const auto &[id, entry] : m_impl->entries) {
    if (entry->windowDrag && entry->windowDrag->binding() == binding && entry->windowDrag->held() &&
        entry->session.phase == Phase::Preparing && !entry->dragRealRelease &&
        m_impl->titlebar->matchesNativeWindow(entry->window)) {
      const auto &frame = entry->identity.frame;
      if (frame.valid())
        return qRound(frame.y + entry->dragAnchor.y() * frame.height);
    }
  }
  return {};
}
std::optional<std::int32_t> NativeHost::earlyTopWindowGripY(const WindowDragBinding &binding) const
{
  // macOS can enter Mission Control if an upward drag lingers on y=0.
  // Observe the same title hit, live press and output *before* AppKit
  // metadata and the first frame. Only Core can preserve its own press.
  if (QThread::currentThread() != thread() || !validWindowDragBinding(binding) ||
      binding.direction != WindowDragDirection::Export || binding.drag <= m_impl->lastWindowDrag ||
      !m_impl->lifecycle->admission() || m_impl->destroying || !m_impl->holdingEnabled || !m_impl->titlebar ||
      !m_impl->titlebarOutputs || !m_impl->titlebarPress ||
      qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") != 1)
    return {};
  const auto press = *m_impl->titlebarPress;
  if (press.captureEpoch != binding.captureEpoch || press.sequence != binding.pressSequence ||
      press.sourceTime != binding.pressTime || press.window != binding.window ||
      press.eventNumber != binding.eventNumber || WindowDragTransaction::Clock::now() >= m_impl->titlebarDeadline)
    return {};
  // Start the slow permission read alongside the very first native
  // grip check. It has no effect on pointer ownership. A cancelled
  // request discards its read on return to the event loop.
  const auto pending = m_impl->startPermission(binding);
  m_impl->earlyPermission = pending;
  QMetaObject::invokeMethod(
      m_impl->q,
      [this, token = std::weak_ptr(pending)] {
        if (m_impl->earlyPermission == token.lock())
          m_impl->earlyPermission.reset();
      },
      Qt::QueuedConnection
  );
  const auto title = m_impl->titlebar;
  const QPointer<const NativeHost> alive(this);
  const auto observed = title->read();
  const auto outputs = physicalOutputSnapshot();
  CF<CGEventRef> event(CGEventCreate(nullptr));
  if (!alive || !observed || !observed->moved || observed->window != binding.window ||
      observed->current.y >= observed->initial.y || !event || !outputs || m_impl->titlebar != title ||
      m_impl->titlebarPress != press || !m_impl->titlebarOutputs ||
      !samePhysicalOutputLayout(*m_impl->titlebarOutputs, *outputs) || !m_impl->lifecycle->admission() ||
      !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return {};
  const auto pointer = CGEventGetLocation(event.get());
  for (const auto &output : *outputs) {
    if (pointer.y >= output.bounds.y + 2)
      continue;
    const auto grip = topTitlebarGrip(
        observed->initial, observed->current, {press.x, press.y}, {pointer.x, pointer.y}, output.bounds
    );
    if (grip) {
      const auto &r = observed->current;
      if (m_impl->pinnedSlice && m_impl->pinnedSlice->sealed() && m_impl->dormant &&
          m_impl->dormant->source.windowID == binding.window &&
          m_impl->pinnedSlice->atFrame(
              QRect(qRound(r.x), qRound(r.y), qRound(r.width), qRound(r.height)), output.displayId
          ))
        m_impl->pinnedSlice->alignGrip(qRound(grip->y - observed->current.y));
      windowDragDiagnostic("drag.grip", "observed", "Verified the original grip before capture setup");
      return qRound(grip->y);
    }
  }
  return {};
}
void NativeHost::maskReturnCursor(QObject *preview)
{
  if (preview && QThread::currentThread() == preview->thread() && [NSThread isMainThread] &&
      qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") == 1)
    new native::DragCursor(preview);
}
int NativeHost::allowReturnMenuStrip(std::uintptr_t contentView, Rect workFrame, int physicalTop)
{
  if (![NSThread isMainThread] || !contentView || !workFrame.valid() ||
      qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") != 1)
    return 0;
  // Only a passive, frameless companion view can traverse the menu strip.
  // Access the native view through AppKit's own window list, never a cast
  // of an external handle. Normal placement always uses the visible area.
  for (NSWindow *window in NSApp.windows) {
    if (reinterpret_cast<std::uintptr_t>((__bridge void *)window.contentView) != contentView)
      continue;
    if (!window.ignoresMouseEvents || window.keyWindow || (window.styleMask & NSWindowStyleMaskTitled))
      return 0;
    for (NSScreen *screen in NSScreen.screens) {
      const auto id = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
      const auto bounds = CGDisplayBounds(id);
      const auto inset = dragMenuInset(screen);
      if (inset && qRound(bounds.origin.y) == physicalTop && qRound(workFrame.y) == physicalTop + inset &&
          CGRectContainsRect(bounds, CGRectMake(workFrame.x, workFrame.y, workFrame.width, workFrame.height))) {
        window.level = NSMainMenuWindowLevel + 1;
        return window.level == NSMainMenuWindowLevel + 1 ? inset : 0;
      }
    }
  }
  return 0;
}
bool NativeHost::prepareDragSlice(const WindowDragBinding &binding)
{
  if (QThread::currentThread() != thread() || !m_impl->lifecycle->admission() || !m_impl->titlebar ||
      !m_impl->titlebarOutputs || binding.direction != WindowDragDirection::Export ||
      qEnvironmentVariableIntValue("DESKFLOW_WINDOWSHARE_LOCAL_DRAG_PATCH") != 1)
    return false;
  if (@available(macOS 14.0, *)) {
    for (const auto &[id, entry] : m_impl->entries) {
      if (!entry->windowDrag || entry->windowDrag->binding() != binding || !entry->windowDrag->held() ||
          entry->session.phase != Phase::Preparing || entry->dragRealRelease || !entry->macFrame || !entry->capture ||
          entry->dragSlice || !m_impl->titlebar->matchesNativeWindow(entry->window))
        continue;
      entry->dragSlice = m_impl->sliceFor(entry->shareable, entry->identity.frame, false);
      m_impl->pinnedSlice.reset();
      if (!entry->dragSlice)
        return false;
      if (!entry->stream)
        Impl::requestDragFrame(entry->shareable, entry->configuration, entry->capture);
      Impl::connectWindowPixels(entry->capture, *entry->dragSlice);
      auto *surface = entry->dragSlice.get();
      QTimer::singleShot(0, surface, [surface] { surface->preparePanel(); });
      return true;
    }
  }
  return false;
}
void NativeHost::showDragSlice(const WindowDragBinding &binding, double visible, bool dropping, double lateral)
{
  if (QThread::currentThread() != thread() || !m_impl->lifecycle->admission())
    return;
  for (const auto &[id, entry] : m_impl->entries)
    if (entry->dragSlice && entry->windowDrag && entry->windowDrag->binding() == binding &&
        entry->session.phase == Phase::Preparing && entry->windowDrag->current(binding)) {
      entry->dragSlice->present(visible, dropping, lateral);
      return;
    }
}
bool NativeHost::retainTopWindowGrip(const WindowDragBinding &binding)
{
  if (QThread::currentThread() != thread() || !m_impl->lifecycle->admission() || m_impl->destroying ||
      binding.direction != WindowDragDirection::Export)
    return false;
  const QPointer<NativeHost> alive(this);
  const auto press = m_impl->titlebarPress;
  const auto titlebar = m_impl->titlebar;
  if (!press || !titlebar || press->window != binding.window || press->captureEpoch != binding.captureEpoch ||
      press->sequence != binding.pressSequence || press->sourceTime != binding.pressTime ||
      press->eventNumber != binding.eventNumber)
    return false;
  const auto snapshot = titlebar->read();
  const auto outputs = physicalOutputSnapshot();
  if (!alive || !snapshot || !snapshot->moved || !outputs || !m_impl->titlebarOutputs ||
      !samePhysicalOutputLayout(*m_impl->titlebarOutputs, *outputs))
    return false;
  // AppKit clamps a dragged title bar below the menu bar, leaving the cursor
  // above the window. A real release there names the menu bar. Keep the exact
  // native grip under the pointer without changing any event or button state.
  CF<CGEventRef> event(CGEventCreate(nullptr));
  if (!event)
    return false;
  const auto cursor = CGEventGetLocation(event.get());
  std::optional<Point> grip;
  for (const auto &output : *outputs) {
    grip = topTitlebarGrip(
        snapshot->initial, snapshot->current, {press->x, press->y}, {cursor.x, cursor.y}, output.bounds
    );
    if (grip)
      break;
  }
  if (!grip || m_impl->titlebar != titlebar || m_impl->titlebarPress != press || !m_impl->lifecycle->admission() ||
      !CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return false;
  for (const auto &[id, entry] : m_impl->entries) {
    if (!entry->windowDrag || entry->windowDrag->binding() != binding || !entry->windowDrag->current(binding) ||
        !entry->windowDrag->held() || entry->session.phase != Phase::Preparing ||
        !titlebar->matchesNativeWindow(entry->window))
      continue;
    const bool ok = CGWarpMouseCursorPosition({grip->x, grip->y}) == kCGErrorSuccess;
    windowDragDiagnostic("drag.grip", ok ? "retained" : "failed", "Kept the native title bar under the local cursor");
    return ok;
  }
  return false;
}
bool NativeHost::releaseWindowDrag(const WindowDragBinding &binding, const WindowDragRelease &release)
{
  if (QThread::currentThread() != thread() || !m_impl->lifecycle->admission())
    return false;
  for (const auto &[id, entry] : m_impl->entries) {
    const auto drag = entry->windowDrag;
    if (!drag || drag->binding() != binding || entry->session.phase != Phase::Preparing)
      continue;
    const auto up = entry->dragRealRelease;
    const bool matched =
        up && release == WindowDragRelease{up->captureEpoch, up->sequence, up->sourceTime, up->window, up->eventNumber};
    if (!matched || CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) {
      windowDragDiagnostic(
          "drag.release-check", "rejected", "No matching released button at drop", {{"matched", matched}}
      );
      return false;
    }
    if (!entry->stream || !entry->capture || entry->capture->waitingForStream) {
      windowDragDiagnostic("drag.release-check", "rejected", "The live window stream has not started");
      return false;
    }
    if (!drag->release(binding, release)) {
      windowDragDiagnostic("drag.release-check", "rejected", "Drop no longer belongs to the pending drag");
      return false;
    }
    const Owner owner{id, entry->session.epoch};
    // Leave this IPC callback before revalidating the native pose. The proof
    // is the joined real up plus the current released HID state and exact
    // identity/layout, never the passage of a timer or app-consumption claim.
    QTimer::singleShot(0, this, [this, owner, binding, drag] {
      m_impl->observeReleasedWindow(owner, binding, drag, 0);
    });
    return true;
  }
  return false;
}
std::optional<Rect>
NativeHost::windowReturnFrame(Owner owner, std::uint64_t geometry, Point pointer, Point anchor) const
{
  std::optional<Rect> result;
  m_impl->readReturnFrame(owner, geometry, pointer, anchor, false, [&](auto frame) { result = frame; });
  return result;
}
bool NativeHost::inspectWindowReturn(
    Owner owner, std::uint64_t geometry, Point pointer, Point anchor, ReturnFrameCallback done
) const
{
  return m_impl->readReturnFrame(owner, geometry, pointer, anchor, true, std::move(done));
}
bool NativeHost::Impl::readReturnFrame(
    Owner owner, std::uint64_t geometry, Point pointer, Point anchor, bool asynchronous, ReturnFrameCallback done
)
{
  if (QThread::currentThread() != q->thread() || !done || !std::isfinite(pointer.x) || !std::isfinite(pointer.y) ||
      !std::isfinite(anchor.x) || !std::isfinite(anchor.y) || anchor.x < 0 || anchor.x > 1 || anchor.y < 0 ||
      anchor.y > 1)
    return false;
  const auto admitted = lifecycle->admission();
  const auto *item = entry(owner.session, owner.epoch);
  if (!admitted || destroying || callbackDepth || !item || !item->moved || item->session.phase != Phase::Remote ||
      item->session.geometry != geometry || !item->visible || !item->capture || item->capture->stopped ||
      item->family || familyBlocked(*item) || !holding.available())
    return false;

  // Nothing in this query needs AppKit, a mutable Entry, or the Qt thread.
  // Retain only the exact AX object. Queued results never own the host.
  const auto expected = item->identity;
  const auto source = item->session.source;
  const auto capture = item->capture;
  auto window = std::make_shared<CF<AXUIElementRef>>(static_cast<AXUIElementRef>(CFRetain(item->window)));
  const auto inspect = [expected, source, window]() -> ReturnOutputs {
    @autoreleasepool {
      const auto observed = identity(expected.id);
      const auto actual = bounds(window->get());
      auto outputs = physicalOutputSnapshot();
      if (!observed || observed->pid != expected.pid || observed->launch != expected.launch || !actual ||
          !sameGeometry(*actual, source) || !closeEnough(*actual, observed->frame) || !outputs ||
          !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess())
        return {};
      return std::move(*outputs);
    }
  };
  const QPointer<NativeHost> alive(q);
  const auto project = [this, alive, owner, admitted, capture, geometry, source, pointer,
                        anchor](const std::optional<ReturnOutputs> &outputs) -> std::optional<Rect> {
    if (!alive || !outputs || outputs->empty() || destroying || !lifecycle->current(admitted) || !physicalAtExport ||
        !samePhysicalOutputLayout(*physicalAtExport, *outputs))
      return {};
    const auto *current = entry(owner.session, owner.epoch);
    if (!current || current->capture != capture || current->session.geometry != geometry ||
        current->session.phase != Phase::Remote || !sameGeometry(current->session.source, source) ||
        !current->visible || !current->moved || current->family || familyBlocked(*current) || capture->stopped ||
        !holding.available())
      return {};
    const auto output = std::find_if(outputs->begin(), outputs->end(), [&](const PhysicalOutputSignature &screen) {
      return screen.bounds.contains(pointer);
    });
    if (output == outputs->end())
      return {};
    for (NSScreen *screen in NSScreen.screens) {
      if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] != output->displayId)
        continue;
      const auto workArea = returnWorkArea(output->bounds, rect(screen.frame), rect(screen.visibleFrame));
      if (!workArea)
        return {};
      return fitInside(
          {std::round(pointer.x - anchor.x * source.width), std::round(pointer.y - anchor.y * source.height),
           source.width, source.height},
          *workArea
      );
    }
    return {};
  };
  if (!asynchronous) {
    done(project(inspect()));
    return true;
  }
  return returnInspection.request(inspect, [project, done = std::move(done)](std::optional<ReturnOutputs> outputs) {
    done(project(outputs));
  });
}
bool NativeHost::windowReturnPreviewCurrent(std::uintptr_t contentView, Rect frame)
{
  if (![NSThread isMainThread] || !contentView || !frame.valid())
    return false;
  // Qt Cocoa's WId is its NSView. Compare only with views actually owned by
  // this process; never send an Objective-C message to an unchecked address.
  for (NSWindow *window in NSApp.windows) {
    if (reinterpret_cast<std::uintptr_t>((__bridge void *)window.contentView) != contentView)
      continue;
    if (!window.isVisible || window.isMiniaturized || !window.ignoresMouseEvents || window.windowNumber <= 0)
      return false;
    const auto native = identity(static_cast<CGWindowID>(window.windowNumber));
    return native && native->pid == getpid() && native->onScreen && sameGeometry(native->frame, frame);
  }
  return false;
}
bool NativeHost::returnWindowDrag(Owner owner, std::uint64_t geometry, Rect frame)
{
  if (!frame.valid() || CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft))
    return false;
  const auto expected =
      windowReturnFrame(owner, geometry, {frame.x + frame.width / 2, frame.y + frame.height / 2}, {.5, .5});
  if (!expected || !sameGeometry(*expected, frame))
    return false;
  auto *entry = m_impl->entry(owner.session, owner.epoch);
  if (!entry)
    return false;
  const auto transaction = entry->sourceTransaction;
  const auto previous = entry->session.original;
  const QPointer<NativeHost> alive(this);
  entry->session.original = frame; // Persist the new recovery target BEFORE native mutation.
  if (!m_impl->writeJournal() || !alive) {
    if (alive)
      if (auto *current = m_impl->entry(owner.session, owner.epoch);
          current && current->sourceTransaction == transaction)
        current->session.original = previous;
    return false;
  }
  return m_impl->restore(owner.session, true, frame) == NativeSourceReturnResult::Closed;
}
void NativeHost::cancelWindowDrag(const WindowDragBinding &binding)
{
  if (QThread::currentThread() != thread())
    return;
  for (const auto &[id, entry] : m_impl->entries) {
    if (!entry->windowDrag || entry->windowDrag->binding() != binding)
      continue;
    entry->windowDrag->cancel(); // Revoke before a deferred/reentrant return.
    restore(id);
    return;
  }
}
void NativeHost::ready(std::uint64_t session, std::uint64_t epoch, std::uint64_t paintedGeometry)
{
  m_impl->ready(session, epoch, paintedGeometry);
}
void NativeHost::input(std::uint64_t session, std::uint64_t epoch, const QJsonObject &event)
{
  m_impl->input(session, epoch, event);
}
void NativeHost::resizeWindow(std::uint64_t session, std::uint64_t epoch, int width, int height, std::uint64_t request)
{
  m_impl->resizeWindow(session, epoch, width, height, request);
}
void NativeHost::requestKeyframe(std::uint64_t session, std::uint64_t epoch)
{
  m_impl->requestKeyframe(session, epoch);
}
void NativeHost::restore(std::uint64_t session)
{
  if (m_impl->callbackDepth) {
    QTimer::singleShot(0, this, [this, session] { restore(session); });
    return;
  }
  m_impl->restore(session);
}
void NativeHost::restoreAll()
{
  if (m_impl->callbackDepth) {
    QTimer::singleShot(0, this, [this] { restoreAll(); });
    return;
  }
  m_impl->restoreAll();
}
void NativeHost::releaseAll()
{
  m_impl->releases(std::nullopt, KeyboardRouteReason::AuthorityLost);
}
std::optional<KeyboardRouteBinding> NativeHost::keyboardRouteCandidate(
    std::uint64_t session, std::uint64_t epoch, std::uint64_t generation, ForwardingScope scope
) const
{
  return m_impl->keyboardRouteCandidate(session, epoch, generation, scope);
}
std::optional<ClipboardFocusObservation> NativeHost::clipboardFocus() const
{
  return m_impl->clipboardFocus();
}
void NativeHost::setClipboardTextMonitoring(bool enabled)
{
  if (QThread::currentThread() != thread())
    return;
  m_impl->clipboardTimer.stop();
  m_impl->clipboardMonitor->setEnabled(false);
  if (!enabled || m_impl->destroying)
    return;
  m_impl->clipboardMonitor->setEnabled(true);
  m_impl->clipboardTimer.start(100);
}
bool NativeHost::quiesceKeyboard(const KeyboardRouteBinding &binding)
{
  return m_impl->quiesceKeyboard(binding);
}
bool NativeHost::keyboardRouteQuiesced(const KeyboardRouteBinding &binding) const
{
  return m_impl->keyboardRouteQuiesced(binding);
}
bool NativeHost::keyboardRouteFenced(const KeyboardRouteBinding &binding) const
{
  return m_impl->keyboardRouteFenced(binding);
}
bool NativeHost::resumeKeyboard(const KeyboardRouteBinding &binding)
{
  if (QThread::currentThread() != thread())
    return false;
  m_impl->revokeOriginalInput(binding);
  if (m_impl->originalCleanupFailed)
    return false;
  return m_impl->keyboardAdmission.resume(binding);
}
bool NativeHost::establishOriginalInput(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch)
{
  return m_impl->establishOriginalInput(binding, captureEpoch);
}
bool NativeHost::originalInputCurrent(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch) const
{
  return m_impl->originalInputCurrent(binding, captureEpoch);
}
bool NativeHost::originalInputPending(const KeyboardRouteBinding &binding, std::uint64_t captureEpoch) const
{
  return m_impl->originalInputPending(binding, captureEpoch);
}
bool NativeHost::deliverOriginalInput(
    const KeyboardRouteBinding &binding, const OriginalInputRecord &record, const LocalInputMappedPoint &point
)
{
  return m_impl->deliverOriginalInput(binding, record, point);
}
void NativeHost::revokeOriginalInput(const KeyboardRouteBinding &binding)
{
  if (QThread::currentThread() == thread())
    m_impl->revokeOriginalInput(binding);
}
} // namespace deskflow::windowshare
