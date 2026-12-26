/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "NativeTitlebarGeometry.h"
#include "NativeTitlebarObservation.h"
#include "NativeWindowIdentity_mac.h"
#include "WindowDragDiagnostics.h"

#include <ApplicationServices/ApplicationServices.h>
#include <algorithm>
#include <chrono>
#include <climits>
#include <cmath>
#include <libproc.h>

namespace deskflow::windowshare::native {
namespace {
template <typename T> struct Owned
{
  T value = nullptr;
  explicit Owned(T value = nullptr) : value(value)
  {
  }
  ~Owned()
  {
    if (value)
      CFRelease(value);
  }
  Owned(const Owned &) = delete;
  Owned &operator=(const Owned &) = delete;
};
// Request related attributes in one AX transaction. Apart from avoiding a
// round trip per field, this limits the chance of combining a position and
// size from different steps of a native drag. An incomplete read fails closed.
class Attributes
{
public:
  template <std::size_t Count> Attributes(AXUIElementRef element, const CFTypeRef (&keys)[Count])
  {
    CFTypeRef fields[Count];
    std::copy_n(keys, Count, fields);
    const Owned<CFArrayRef> names(CFArrayCreate(nullptr, fields, Count, &kCFTypeArrayCallBacks));
    if (!names.value)
      return;
    m_error = AXUIElementCopyMultipleAttributeValues(
        element, names.value, kAXCopyMultipleAttributeOptionStopOnError, &m_values.value
    );
    if (m_error == kAXErrorSuccess && m_values.value && CFArrayGetCount(m_values.value) == static_cast<CFIndex>(Count))
      m_count = CFArrayGetCount(m_values.value);
  }
  bool busy() const
  {
    return m_error == kAXErrorCannotComplete;
  }
  CFTypeRef get(CFIndex index) const
  {
    return index >= 0 && index < m_count ? CFArrayGetValueAtIndex(m_values.value, index) : nullptr;
  }
  bool equals(CFIndex index, CFTypeRef value) const
  {
    const auto field = get(index);
    return field && CFEqual(field, value);
  }
  std::optional<Rect> frame() const
  {
    const auto position = get(0), extent = get(1);
    CGPoint point;
    CGSize size;
    if (!position || !extent || CFGetTypeID(position) != AXValueGetTypeID() ||
        CFGetTypeID(extent) != AXValueGetTypeID() ||
        !AXValueGetValue(static_cast<AXValueRef>(position), kAXValueTypeCGPoint, &point) ||
        !AXValueGetValue(static_cast<AXValueRef>(extent), kAXValueTypeCGSize, &size))
      return std::nullopt;
    Rect result{point.x, point.y, size.width, size.height};
    return result.valid() ? std::optional(result) : std::nullopt;
  }

private:
  Owned<CFArrayRef> m_values;
  CFIndex m_count = 0;
  AXError m_error = kAXErrorFailure;
};
std::uint64_t birth(pid_t process)
{
  proc_bsdinfo info{};
  if (process <= 0 || proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
      !info.pbi_start_tvsec || info.pbi_start_tvusec >= 1000000)
    return 0;
  return info.pbi_start_tvsec * 1000000 + info.pbi_start_tvusec;
}
struct Window
{
  pid_t process;
  Rect bounds;
};
std::optional<Window> nativeWindow(std::uint32_t window)
{
  const Owned<CFArrayRef> rows(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window));
  if (!rows.value || CFArrayGetCount(rows.value) != 1)
    return std::nullopt;
  const auto row = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(rows.value, 0));
  if (!row || CFGetTypeID(row) != CFDictionaryGetTypeID())
    return std::nullopt;
  const auto number = [&](CFStringRef key) -> std::optional<std::int64_t> {
    const auto value = static_cast<CFNumberRef>(CFDictionaryGetValue(row, key));
    std::int64_t result = 0;
    return value && CFGetTypeID(value) == CFNumberGetTypeID() && CFNumberGetValue(value, kCFNumberSInt64Type, &result)
               ? std::optional(result)
               : std::nullopt;
  };
  const auto id = number(kCGWindowNumber), process = number(kCGWindowOwnerPID), layer = number(kCGWindowLayer);
  const auto bounds = static_cast<CFDictionaryRef>(CFDictionaryGetValue(row, kCGWindowBounds));
  CGRect rect;
  if (!id || *id != window || !process || *process <= 0 || *process > INT_MAX || !layer || *layer != 0 || !bounds ||
      CFGetTypeID(bounds) != CFDictionaryGetTypeID() || !CGRectMakeWithDictionaryRepresentation(bounds, &rect) ||
      CFDictionaryGetValue(row, kCGWindowIsOnscreen) != kCFBooleanTrue)
    return std::nullopt;
  const Rect result{rect.origin.x, rect.origin.y, rect.size.width, rect.size.height};
  return result.valid() ? std::optional(Window{static_cast<pid_t>(*process), result}) : std::nullopt;
}
bool sameFrame(Rect a, Rect b)
{
  return std::abs(a.x - b.x) <= 1 && std::abs(a.y - b.y) <= 1 && std::abs(a.width - b.width) <= 1 &&
         std::abs(a.height - b.height) <= 1;
}
} // namespace

struct NativeTitlebarObservation::Impl
{
  Owned<AXUIElementRef> window;
  Snapshot initial{};
  QString retiredReason;
  bool live = true;
};
NativeTitlebarObservation::NativeTitlebarObservation() : m_impl(std::make_unique<Impl>())
{
}
NativeTitlebarObservation::~NativeTitlebarObservation() = default;
AXUIElementRef NativeTitlebarObservation::copyRetainedWindow() const noexcept
{
  if (!m_impl->live || !m_impl->window.value)
    return nullptr;
  return static_cast<AXUIElementRef>(CFRetain(m_impl->window.value));
}
bool NativeTitlebarObservation::matchesNativeWindow(AXUIElementRef window) const noexcept
{
  return m_impl->live && window && m_impl->window.value && CFEqual(m_impl->window.value, window);
}

std::unique_ptr<NativeTitlebarObservation> NativeTitlebarObservation::begin(
    std::uint32_t window, Point press, QString *diagnostic, const std::function<void()> &lookupMetadata
)
{
  const auto fail = [&](const char *reason) -> std::unique_ptr<NativeTitlebarObservation> {
    if (diagnostic)
      *diagnostic = QString::fromLatin1(reason);
    return {};
  };
  if (!window || !std::isfinite(press.x) || !std::isfinite(press.y) || !AXIsProcessTrusted())
    return fail("Exact window, finite event point and existing Accessibility permission required");
  const auto native = nativeWindow(window);
  if (!native || !native->bounds.contains(press))
    return fail("Event point is outside the exact visible native window");
  const auto processBirth = birth(native->process);
  if (!processBirth)
    return fail("Cannot retain native process birth");
  // A newly opened application's first AX reply can take a long time.
  // Overlap that with a catalogue lookup only. No frame, encoder or stream
  // can be requested until this function returns an exact title-bar match.
  if (lookupMetadata && press.y < native->bounds.y + 82)
    lookupMetadata();
  auto result = std::unique_ptr<NativeTitlebarObservation>(new NativeTitlebarObservation);
  result->m_impl->window.value = copyExactAXWindow(native->process, window);
  const auto ax = result->m_impl->window.value;
  if (!ax)
    return fail("Exact AX window unavailable");
  const Attributes initialValues(
      ax, {kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute,
           kAXTitleUIElementAttribute}
  );
  if (!initialValues.equals(2, kAXWindowRole) || !initialValues.equals(3, kAXStandardWindowSubrole) ||
      !initialValues.equals(4, kCFBooleanFalse))
    return fail("Exact standard non-minimized AX window unavailable");
  AXUIElementSetMessagingTimeout(ax, 0.05f);
  const auto initial = initialValues.frame();
  if (!initial || !sameFrame(*initial, native->bounds))
    return fail("AX and WindowServer frames disagree at the press");
  const Owned<AXUIElementRef> app(AXUIElementCreateApplication(native->process));
  if (!app.value)
    return fail("Cannot create the exact application's AX observer");
  AXUIElementSetMessagingTimeout(app.value, 0.05f);
  AXUIElementRef hitValue = nullptr;
  const auto hitResult = AXUIElementCopyElementAtPosition(app.value, press.x, press.y, &hitValue);
  const Owned<AXUIElementRef> hit(hitValue);
  CGWindowID hitWindow = 0;
  if (hitResult != kAXErrorSuccess || !hit.value || axWindowId(hit.value, hitWindow) != kAXErrorSuccess ||
      hitWindow != window)
    return fail("AX hit does not identify the event's exact native window");
  const auto titleValue = initialValues.get(5);
  if (!titleValue || CFGetTypeID(titleValue) != AXUIElementGetTypeID())
    return fail("Native titlebar has no exact title UI element");
  const auto title = static_cast<AXUIElementRef>(titleValue);
  const auto titleFrame = Attributes(title, {kAXPositionAttribute, kAXSizeAttribute}).frame();
  if (!titleFrame || titleFrame->y < initial->y || titleFrame->y + titleFrame->height > initial->y + 80 ||
      press.y < initial->y || press.y >= titleFrame->y + titleFrame->height + 2)
    return fail("Event point is outside the native titlebar band");
  // A close/zoom/minimize button, toolbar control, tab or content view is not
  // a titlebar, even when its coordinates fall in the same horizontal band.
  if (!CFEqual(hit.value, ax) && !CFEqual(hit.value, title))
    return fail("Native titlebar hit is an interactive child or content element");
  if (birth(native->process) != processBirth)
    return fail("Native process changed during the titlebar query");
  result->m_impl->initial = {window, native->process, processBirth, *initial, *initial, false};
  if (diagnostic)
    diagnostic->clear();
  return result;
}

std::optional<NativeTitlebarObservation::Snapshot> NativeTitlebarObservation::read(QString *diagnostic)
{
  auto &impl = *m_impl;
  if (!impl.live) {
    if (diagnostic)
      *diagnostic = impl.retiredReason;
    return {};
  }
  const auto &saved = impl.initial;
  auto result = saved;
  QString reason;
  const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(150);
  unsigned attempts = 0;
  const auto reject = [&](const char *message) {
    reason = QString::fromLatin1(message);
    return NativeReadback::Rejected;
  };
  const bool ok = verifyNativeReadback(
      [&] {
        if (!impl.live || !AXIsProcessTrusted())
          reason = QStringLiteral("Accessibility permission or titlebar observation lost");
        else if (birth(saved.process) != saved.processBirth)
          reason = QStringLiteral("Native process identity changed");
        else if (std::chrono::steady_clock::now() >= until)
          reason = QStringLiteral("Native titlebar observation expired");
        else
          return true;
        return false;
      },
      [&] {
        ++attempts;
        // WindowServer may advance during a busy AX request. Never combine
        // an old snapshot with fresh attributes or reacquire a different AX
        // object. Even the second attempt must verify the complete identity.
        const auto current = nativeWindow(saved.window);
        if (!current)
          return reject("Exact visible WindowServer window unavailable");
        if (current->process != saved.process)
          return reject("Native process identity changed");
        if (!sameNativeTitlebarExtent(saved.initial, saved.initial, current->bounds))
          return reject("Native window size changed");
        const Attributes live(impl.window.value, {kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute});
        if (live.busy())
          return NativeReadback::Busy;
        const auto actual = live.frame();
        if (!actual)
          return reject("Retained AX window frame unavailable");
        if (!sameNativeTitlebarExtent(saved.initial, *actual, current->bounds))
          return reject("Native window size changed");
        if (!live.equals(2, kCFBooleanFalse))
          return reject("Retained AX window minimized or unavailable");
        CGWindowID id = 0;
        const auto status = axWindowId(impl.window.value, id);
        if (status == kAXErrorCannotComplete)
          return NativeReadback::Busy;
        if (status != kAXErrorSuccess || id != saved.window)
          return reject("Retained AX native window identity changed");
        result.current = current->bounds;
        return NativeReadback::Match;
      }
  );
  if (!ok) {
    if (impl.live) {
      impl.live = false;
      impl.retiredReason = reason.isEmpty() ? QStringLiteral("Retained AX window stayed busy") : reason;
      windowDragDiagnostic("drag.titlebar-read", "retired", impl.retiredReason, {{"attempts", int(attempts)}});
    }
    if (diagnostic)
      *diagnostic = impl.retiredReason;
    return {};
  }
  if (attempts == 2)
    windowDragDiagnostic("drag.titlebar-read", "recovered", "A busy titlebar answered the fresh observation");
  result.moved = std::hypot(result.current.x - saved.initial.x, result.current.y - saved.initial.y) >= 3;
  if (diagnostic)
    diagnostic->clear();
  return result;
}
} // namespace deskflow::windowshare::native
