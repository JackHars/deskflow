/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "VideoDecoder.h"
#include "Viewer.h"
#include "ViewerFixture.h"

#include <QApplication>
#include <QEventLoop>
#include <QFocusEvent>
#include <QInputMethodEvent>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QMoveEvent>
#include <QPainter>
#include <QTextStream>
#include <QWheelEvent>
#include <QWindow>
#include <cmath>
#include <stdexcept>
#include <thread>
#include <vector>

using namespace deskflow::windowshare;

namespace {
void check(bool condition, const char *message)
{
  if (!condition)
    throw std::runtime_error(message);
}
bool near(double a, double b)
{
  return std::abs(a - b) < 0.001;
}

QByteArray frame()
{
  // Generated 64x48 solid red baseline H.264 fixture. SPS/PPS and one IDR only;
  // no external file, encoder binary, timing dependency, or copyrighted image.
  return QByteArray::fromBase64(
      "AAAAAWdCwAraEewEQAAAAwBAAAAPI8SJqAAAAAFozg/IAAAAAWWIhDoRigACGPHAAED2OAAIeUnJyddddddddeA="
  );
}
QJsonObject metadata(std::uint64_t geometry = 1, int width = 640, int height = 480)
{
  return {
      {"title", "Viewer regression fixture"},
      {"geometry", static_cast<qint64>(geometry)},
      {"width", width},
      {"height", height},
      {"pixelWidth", 64},
      {"pixelHeight", 48},
      {"codec", "h264"},
      {"phase", "preparing"}
  };
}

bool waitUntil(const std::function<bool()> &condition, int timeout = 5000)
{
  if (condition())
    return true;
  QEventLoop loop;
  QTimer poll, stop;
  poll.setInterval(5);
  stop.setSingleShot(true);
  QObject::connect(&poll, &QTimer::timeout, &loop, [&] {
    if (condition())
      loop.quit();
  });
  QObject::connect(&stop, &QTimer::timeout, &loop, &QEventLoop::quit);
  poll.start();
  stop.start(timeout);
  loop.exec();
  return condition();
}

struct Sent
{
  MessageType type;
  QJsonObject object;
  std::uint64_t session, epoch;
};
struct Recording
{
  struct RouteSent
  {
    KeyboardRouteControl control;
    std::size_t inputCount;
  };
  std::vector<Sent> events;
  std::vector<RouteSent> routes;
  QStringList errors;
  void attach(Viewer &viewer)
  {
    viewer.onSend = [this](MessageType type, const QJsonObject &object, std::uint64_t session, std::uint64_t epoch) {
      events.push_back({type, object, session, epoch});
      return true;
    };
    viewer.onKeyboardRouteSend = [this](const KeyboardRouteControl &control) {
      routes.push_back({control, events.size()});
      return true;
    };
    viewer.onError = [this](QString error) { errors.push_back(error); };
  }
  int count(MessageType type, const QString &kind = {}) const
  {
    int count = 0;
    for (const auto &event : events)
      if (event.type == type && (kind.isEmpty() || event.object.value("kind").toString() == kind))
        ++count;
    return count;
  }
  const Sent &last(MessageType type, const QString &kind = {}) const
  {
    for (auto event = events.rbegin(); event != events.rend(); ++event)
      if (event->type == type && (kind.isEmpty() || event->object.value("kind").toString() == kind))
        return *event;
    throw std::runtime_error("Expected message was not sent");
  }
  std::uint64_t focusRequest() const
  {
    return last(MessageType::Input, "focus").object.value("request").toInteger();
  }
  const KeyboardRouteControl &lastRoute() const
  {
    check(!routes.empty(), "Expected keyboard route response was not sent");
    return routes.back().control;
  }
};

void focus(Viewer &viewer, bool active)
{
  QFocusEvent event(active ? QEvent::FocusIn : QEvent::FocusOut, Qt::OtherFocusReason);
  QCoreApplication::sendEvent(&viewer, &event);
}
void key(Viewer &viewer, QEvent::Type type, int code, QString text = {}, bool repeat = false)
{
  QKeyEvent event(type, code, Qt::NoModifier, text, repeat);
  QCoreApplication::sendEvent(&viewer, &event);
}
void mouse(
    Viewer &viewer, QEvent::Type type, QPointF position, Qt::MouseButton button = Qt::LeftButton,
    Qt::MouseButtons buttons = Qt::LeftButton
)
{
  QMouseEvent event(type, position, position, position, button, buttons, Qt::NoModifier);
  QCoreApplication::sendEvent(&viewer, &event);
}

void makeReady(Viewer &viewer, Recording &recording, const QByteArray &pixels = frame())
{
  viewer.show();
  QCoreApplication::processEvents();
  check(!viewer.firstFramePainted(), "Viewer declared ready without decoded pixels");
  check(recording.count(MessageType::Ready) == 0, "Ready sent before decoding");
  viewer.receiveFrame(pixels, viewer.geometryRevision());
  check(waitUntil([&] { return viewer.firstFramePainted(); }), "First video frame was not decoded and painted");
  check(recording.count(MessageType::Ready) == 1, "First painted frame did not send one Ready");
}
void makeFocused(Viewer &viewer, Recording &recording, std::uint64_t lease = 7)
{
  viewer.committed();
  focus(viewer, true);
  check(recording.count(MessageType::Input, "focus") > 0, "Committed active window did not request focus");
  viewer.focusAcknowledged(lease, recording.focusRequest());
}

KeyboardRouteControl
originalRoute(const Viewer &viewer, const Recording &recording, std::uint64_t generation = 1, std::uint64_t lease = 7)
{
  const auto &request = recording.last(MessageType::Input, "focus");
  return {{{request.session, request.epoch}, generation, recording.focusRequest(), lease, viewer.geometryRevision()}};
}

KeyboardRouteControl resumeRoute(KeyboardRouteControl control)
{
  control.mode = KeyboardRouteMode::Viewer;
  return control;
}

void testAttachedWindowLifecycle()
{
  auto parent = std::make_unique<Viewer>(301, 1, metadata());
  Recording parentEvents;
  parentEvents.attach(*parent);
  makeReady(*parent, parentEvents);
  makeFocused(*parent, parentEvents);
  key(*parent, QEvent::KeyPress, Qt::Key_A, "a");
  parent->setFamilyBlocked(true);
  const auto released = parentEvents.count(MessageType::Input, "key");
  check(released == 2, "Modal transition did not release the parent's held key");
  const auto staleRequest = parentEvents.focusRequest();
  parent->focusAcknowledged(7, staleRequest);
  key(*parent, QEvent::KeyPress, Qt::Key_B, "b");
  check(parentEvents.count(MessageType::Input, "key") == released, "Modal parent accepted stale focus input");
  auto childMetadata = metadata(1, 320, 240);
  childMetadata.insert("family", windowFamilyJson({{301, 1}, 1, WindowFamilyRole::Sheet, {30, 40}}));
  Viewer child(302, 1, childMetadata);
  Recording childEvents;
  childEvents.attach(child);
  child.attachFamilyParent(parent.get());
  check(
      child.windowHandle()->transientParent() == parent->windowHandle(), "Child has no exact native transient parent"
  );
  makeReady(child, childEvents);
  makeFocused(child, childEvents);
  key(child, QEvent::KeyPress, Qt::Key_B, "b");
  key(child, QEvent::KeyRelease, Qt::Key_B, "b");
  check(childEvents.count(MessageType::Input, "key") == 2, "Painted focused child could not accept input");
  child.resize(300, 220);
  QCoreApplication::processEvents();
  check(childEvents.count(MessageType::Resize) == 0, "Attached AX window was resized independently");
  parent.reset();
  check(!child.isVisible() && !child.clipboardFocus(), "Parent destruction left child focus/clipboard active");
  key(child, QEvent::KeyPress, Qt::Key_C, "c");
  check(childEvents.count(MessageType::Input, "key") == 2, "Orphaned child accepted input");
}
void testPopupDismissalFence()
{
  Viewer parent(401, 1, metadata());
  Recording events;
  events.attach(parent);
  makeReady(parent, events);
  makeFocused(parent, events);
  unsigned dismissals = 0;
  parent.onDismissFamily = [&] { ++dismissals; };
  parent.setFamilyBlocked(true);
  mouse(parent, QEvent::MouseButtonPress, {100, 100});
  mouse(parent, QEvent::MouseButtonRelease, {100, 100}, Qt::LeftButton, Qt::NoButton);
  check(
      dismissals == 1 && events.count(MessageType::Input, "button") == 0, "Outside click leaked through popup dismissal"
  );
  InputPreparationBinding preparation{1, 1, {1, 1, 1}};
  check(parent.beginInputPreparation(preparation), "Cannot fence modal parent's pending input");
  mouse(parent, QEvent::MouseButtonPress, {100, 100});
  check(dismissals == 1, "Input preparation fence allowed a popup dismissal");
}

void testInputMethodIsExplicitlyUnsupported()
{
  Viewer viewer(205, 17, metadata());
  Recording recording;
  recording.attach(viewer);
  check(!viewer.testAttribute(Qt::WA_InputMethodEnabled), "Viewer advertised unproved input-method support");
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  const auto before = recording.events.size();
  QInputMethodEvent preedit(QStringLiteral("pending"), {});
  QCoreApplication::sendEvent(&viewer, &preedit);
  check(!preedit.isAccepted(), "Viewer accepted a deferred input-method preedit");
  QInputMethodEvent commit;
  commit.setCommitString(QStringLiteral("dangerous composition"));
  QCoreApplication::sendEvent(&viewer, &commit);
  check(!commit.isAccepted(), "Viewer accepted a deferred input-method commit");
  check(recording.events.size() == before, "Input method bypassed the native/Qt forwarding fence");
  viewer.close();
}

void testDecoder()
{
  VideoDecoder decoder(false);
  check(!decoder.decode("not H264").error.isEmpty(), "Malformed video did not fail closed");
  check(!decoder.decode(QByteArray::fromHex("00000001ff")).error.isEmpty(), "Invalid NAL header accepted");
  auto decoded = decoder.decode(frame());
  check(decoded.error.isEmpty(), "Known H.264 fixture failed decoding");
  check(decoded.image.size() == QSize(64, 48), "Decoded fixture dimensions were wrong");
  const QColor pixel = decoded.image.pixelColor(32, 24);
  check(
      pixel.red() > 230 && pixel.green() < 20 && pixel.blue() < 20 && pixel.alpha() == 255,
      "Decoded opaque RGB conversion was wrong"
  );
  decoder.reset();
  decoded = decoder.decode(frame());
  check(decoded.error.isEmpty() && !decoded.image.isNull(), "Decoder failed after reset");

  // Retain more results than the small conversion cache. Alternating source
  // pixels detects reuse while an earlier Qt paint/result still owns an image.
  const auto blue = QByteArray::fromBase64(
      "AAAAAWdCwAraEewEQAAAAwBAAAAPI8SJqAAAAAFozg/IAAABZYiEOhGKAAIxccAAQ8o4AAgFycnJ111111114A=="
  );
  std::vector<QImage> retained;
  for (unsigned i = 0; i != 20; ++i) {
    auto result = decoder.decode(i % 2 ? blue : frame());
    check(result.error.isEmpty() && !result.image.isNull(), "Conversion cache lost an in-flight frame");
    retained.push_back(std::move(result.image));
  }
  decoder.reset();
  for (unsigned i = 0; i != retained.size(); ++i) {
    const auto value = retained[i].pixelColor(32, 24);
    check(
        value.green() < 20 && (i % 2 ? value.blue() > 230 && value.red() < 20 : value.red() > 230 && value.blue() < 20),
        "Decoder overwrote a retained image or invalidated it during reset"
    );
  }
  retained.clear();
  for (unsigned i = 0; i != 20; ++i) {
    const auto result = decoder.decode(i % 2 ? blue : frame());
    check(result.error.isEmpty() && !result.image.isNull(), "Released conversion storage could not be reused");
    const auto value = result.image.pixelColor(32, 24);
    check(i % 2 ? value.blue() > 230 : value.red() > 230, "Reused conversion image has stale pixels");
  }
  decoder.reset();
  auto first = decoder.decode(frame());
  QImage alias = first.image;
  first.image = {};
  auto next = decoder.decode(blue);
  check(
      !first.reusedConversion && !next.reusedConversion && alias.pixelColor(32, 24).red() > 230,
      "A shared conversion was returned to the cache early"
  );
  // The last reference commonly disappears on the GUI thread, while the
  // decoder and pool belong to a worker.
  std::thread retire([copy = std::move(alias)]() mutable { copy = {}; });
  retire.join();
  auto recycled = decoder.decode(blue);
  check(
      recycled.reusedConversion && recycled.image.pixelColor(32, 24).blue() > 230,
      "Last release on another thread did not recycle the conversion buffer"
  );
  const auto larger = decoder.decode(fixture::retinaFrame());
  check(
      !larger.reusedConversion && larger.image.size() == QSize(800, 600),
      "Different image dimensions reused stale conversion storage"
  );
  decoder.reset();
  next.image = {};
  recycled.image = {};
  check(
      !decoder.decode(blue).reusedConversion && larger.image.size() == QSize(800, 600),
      "An old pool repopulated the new decoder or lost an outstanding image"
  );
}

void testHardwareTransferReuse()
{
  // Generated solid-color Annex B IDRs. Larger than the tiny software fixture
  // so native decoders that reject its dimensions can exercise real transfers.
  const auto red = QByteArray::fromBase64(
      "AAAAAWdCwA3aBQfsBEAAAAMAQAAADyPFCqgAAAABaM4PyAAAAWWIhDoRigACGPHAAED2OAAIeUnJycnJycnJycnJycnJycnJycnX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgAAABZQMoiEOhGKAAIY8c"
      "AAQPY4AAh5ScnJycnJycnJycnJycnJycnJyddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      "dddddddddddddddeAAABZQGSIhDoRigACGPHAAED2OAAIeUnJycnJycnJycnJycnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgA=="
  );
  const auto blue = QByteArray::fromBase64(
      "AAAAAWdCwA3aBQfsBEAAAAMAQAAADyPFCqgAAAABaM4PyAAAAWWIhDoRigACMXHAAEPKOAAIBcnJycnJycnJycnJycnJycnJycnX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgAAABZQMoiEOhGKAAIxcc"
      "AAQ8o4AAgFycnJycnJycnJycnJycnJycnJyddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      "dddddddddddddddeAAABZQGSIhDoRigACMXHAAEPKOAAIBcnJycnJycnJycnJycnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgA=="
  );
  const auto wide = QByteArray::fromBase64(
      "AAAAAWdCwB7aAoD2wEQAAAMABAAAAwDyPFi6gAAAAAFozg/IAAABZYiEOhGKAAIY8cAAQPY4AAh5ScnJycnJycnJycnJycnJycnJ"
      "ycnJycnJycnJycnJycnJycnJycnJ111111111111111111111111111111111111111111111111111111111111111111111111"
      "1111111111111111111111111111111111111111111111114AAAAWUBQiIQ6EYoAAhjxwABA9jgACHlJycnJycnJycnJycnJycn"
      "JycnJycnJycnJycnJycnJycnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXgAAAAWUA"
      "tIiEOhGKAAIY8cAAQPY4AAh5ScnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJ111111111111111111111111"
      "1111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111114AAA"
      "AWUAQSIhDoRigACGPHAAED2OAAIeUnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJydddddddddddddddddddd"
      "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      "eAAAAWUAVSIhDoRigACGPHAAED2OAAIeUnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJydddddddddddddddd"
      "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      "ddddeAAAAWUAaSIhDoRigACGPHAAED2OAAIeUnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJycnJydddddddddddd"
      "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
      "ddddddddddddddddddddddddddddddddddddddddddddddddeAAAAWUAIIiIQ6EYoAAhjxwABA9jgACHlJycnJycnJycnJycnJyc"
      "nJycnJycnJycnJycnJycnJycnJycnJycnXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
      "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXg=="
  );
  VideoDecoder decoder;
  auto first = decoder.decode(red);
  check(first.error.isEmpty() && first.image.size() == QSize(320, 240), "Transfer fixture did not decode");
  const bool hardware = first.hardwareFrame;
  check(!first.reusedTransferBuffer, "First decode reused nonexistent transfer storage");
  std::vector<QImage> retained;
  retained.push_back(std::move(first.image));
  for (unsigned i = 1; i != 12; ++i) {
    auto result = decoder.decode(i % 2 ? blue : red);
    check(result.error.isEmpty() && result.image.size() == QSize(320, 240), "Transfer reuse lost frame dimensions");
    if (hardware)
      check(
          result.hardwareFrame && result.reusedTransferBuffer, "Stable hardware context did not reuse transfer storage"
      );
    else
      check(!result.reusedTransferBuffer, "Software decode claimed a hardware buffer reuse");
    retained.push_back(std::move(result.image));
  }
  auto resized = decoder.decode(wide);
  check(
      resized.error.isEmpty() && resized.image.size() == QSize(640, 480) && !resized.reusedTransferBuffer,
      "Dimension change reused incompatible hardware transfer storage"
  );
  const auto next = decoder.decode(wide);
  check(next.error.isEmpty() && next.image.size() == QSize(640, 480), "Resized transfer could not decode again");
  if (resized.hardwareFrame)
    check(next.hardwareFrame && next.reusedTransferBuffer, "Resized hardware transfer was not reusable");
  decoder.reset();
  const auto afterReset = decoder.decode(red);
  check(
      afterReset.error.isEmpty() && afterReset.image.size() == QSize(320, 240) && !afterReset.reusedTransferBuffer,
      "Reset retained an old hardware transfer context"
  );
  for (unsigned i = 0; i != retained.size(); ++i) {
    const auto pixel = retained[i].pixelColor(160, 120);
    check(
        pixel.alpha() == 255 && pixel.green() < 20 &&
            (i % 2 ? pixel.blue() > 230 && pixel.red() < 20 : pixel.red() > 230 && pixel.blue() < 20),
        "Reused hardware transfer changed a retained image or preserved stale pixels"
    );
  }
  QTextStream(stdout)
      << (hardware ? "PASS: native hardware transfer reuse, retained colors, resize and reset\n"
                   : "SKIP: hardware transfer reuse unavailable; software colors/resize/reset passed\n");
}

void testMediaMetrics()
{
  MediaMetrics histogram;
  check(!histogram.percentileUpperNs(95), "Empty histogram invented latency");
  histogram.paint(1000000);
  histogram.paint(1000001);
  check(
      histogram.percentileUpperNs(50) == 1000000 && histogram.percentileUpperNs(95) == 2000000,
      "Latency buckets do not preserve conservative nearest-rank bounds"
  );
  histogram.paint(70000000000ULL);
  check(
      !histogram.percentileUpperNs(99) && histogram.receiveToPaint.back() == 1,
      "Histogram overflow invented a finite percentile"
  );
  const auto tick = MediaMetrics::Clock::time_point{};
  using namespace std::chrono_literals;
  histogram.completion(tick, tick + 2ms, tick + 5ms, tick + 9ms);
  histogram.completion(tick, tick - 1ms, tick, tick);
  check(
      histogram.timedRetirements == 1 && histogram.invalidTimings == 1 && histogram.maxDecodeQueueNs == 2000000 &&
          histogram.maxDecodeWorkNs == 3000000 && histogram.maxCompletionQueueNs == 4000000,
      "Media phase timings lost their boundaries or accepted a regressed clock"
  );

  Recording recording;
  Viewer viewer(30, 2, metadata());
  recording.attach(viewer);
  check(
      !viewer.mediaMetrics() && viewer.enableMediaMetrics() && !viewer.enableMediaMetrics(),
      "Diagnostics were implicit or reset a live baseline"
  );
  makeReady(viewer, recording);
  const auto first = *viewer.mediaMetrics();
  check(
      first.received == 1 && first.admitted == 1 && first.retired == 1 && first.decoded == 1 && first.painted == 1 &&
          first.pendingFrames == 0 && first.pendingBytes == 0 && first.peakFrames == 1 && first.timedRetirements == 1 &&
          first.invalidTimings == 0 && first.peakBytes == std::uint64_t(frame().size()),
      "Actual decode/paint diagnostics lost queue accounting"
  );
  for (int i = 0; i < 3; ++i)
    viewer.repaint();
  check(viewer.mediaMetrics()->painted == 1, "Widget repaints were counted as new decoded frames");
  viewer.receiveFrame(frame(), 99);
  check(
      viewer.mediaMetrics()->ignored == 1 && viewer.mediaMetrics()->admitted == 1,
      "Stale geometry changed admitted media counters"
  );
  viewer.receiveFrame(frame(), viewer.geometryRevision());
  check(waitUntil([&] { return viewer.mediaMetrics()->painted == 2; }), "New decoded image did not record its paint");
  check(
      viewer.mediaMetrics()->received == 3 && viewer.mediaMetrics()->admitted == 2,
      "Diagnostics counted stale frames as decoded work"
  );
  viewer.disconnected();
}

void testFocusedClipboardLifetime()
{
  for (int invalidation = 0; invalidation < 6; ++invalidation) {
    Recording recording;
    auto viewer = std::make_unique<Viewer>(301, 19, metadata());
    recording.attach(*viewer);
    check(!viewer->clipboardFocus(), "an unpainted viewer cannot read or apply clipboard text");
    makeReady(*viewer, recording);
    viewer->activateWindow();
    viewer->setFocus(Qt::OtherFocusReason);
    QCoreApplication::processEvents();
    makeFocused(*viewer, recording);
    const auto observation = viewer->clipboardFocus();
    check(
        observation && observation->live() && observation->binding.owner == Owner{301, 19} &&
            observation->binding.focusRequest == recording.focusRequest() && observation->binding.focusRevision == 7 &&
            observation->binding.geometry == 1,
        "clipboard retains the actual focused, committed and painted viewer tuple"
    );
    if (invalidation == 0)
      focus(*viewer, false);
    if (invalidation == 1)
      viewer->hide();
    if (invalidation == 2)
      viewer->setWindowState(Qt::WindowMinimized);
    if (invalidation == 3)
      viewer->applyMetadata(metadata(2));
    if (invalidation == 4)
      viewer->disconnected();
    if (invalidation == 5)
      viewer.reset();
    check(
        !observation->live() && (!viewer || !viewer->clipboardFocus()),
        "blur, hide, minimize, stale paint, disconnect and destruction revoke retained clipboard focus"
    );
  }
  Recording recording;
  Viewer viewer(302, 20, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  viewer.activateWindow();
  viewer.setFocus(Qt::OtherFocusReason);
  QCoreApplication::processEvents();
  makeFocused(viewer, recording);
  const auto before = viewer.clipboardFocus();
  check(before && before->live(), "focus replacement clipboard fixture is ready");
  focus(viewer, false);
  makeFocused(viewer, recording, 8);
  const auto after = viewer.clipboardFocus();
  check(
      !before->live() && after && after->live() && before->binding != after->binding,
      "new focus cannot revive or relabel a retained clipboard observation"
  );
}

void testProvisionalWindowDrag()
{
  auto description = metadata();
  description.insert("windowDrag", 17);
  Recording recording;
  Viewer viewer(1, 2, description);
  recording.attach(viewer);
  check(
      viewer.provisionalWindowDrag() && viewer.testAttribute(Qt::WA_ShowWithoutActivating) &&
          viewer.windowFlags().testFlag(Qt::WindowDoesNotAcceptFocus) && viewer.focusPolicy() == Qt::NoFocus,
      "Provisional preview must not activate or accept focus on show"
  );
  makeReady(viewer, recording);
  focus(viewer, true);
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  check(
      recording.count(MessageType::Input) == 0 && viewer.provisionalWindowDrag(),
      "Painting and synthetic focus do not grant provisional preview input"
  );
  struct VisibilityObserver final : QObject
  {
    bool hidden = false;
    bool eventFilter(QObject *, QEvent *event) override
    {
      hidden |= event->type() == QEvent::Hide;
      return false;
    }
  } visibility;
  viewer.installEventFilter(&visibility);
  const QPointer<QWindow> native = viewer.windowHandle();
  viewer.committed();
  check(
      !viewer.provisionalWindowDrag() && !viewer.testAttribute(Qt::WA_ShowWithoutActivating) &&
          !viewer.windowFlags().testFlag(Qt::WindowDoesNotAcceptFocus) && viewer.isVisible() &&
          viewer.focusPolicy() == Qt::StrongFocus && native && native == viewer.windowHandle() &&
          !native->flags().testFlag(Qt::WindowDoesNotAcceptFocus) && !visibility.hidden,
      "Explicit committed acknowledgement ends preview focus policy"
  );
  for (const auto &replacement : {QJsonValue(18), QJsonValue(0), QJsonValue("17"), QJsonValue(-1), QJsonValue(0.5)}) {
    Recording rejected;
    Viewer guarded(3, 4, description);
    rejected.attach(guarded);
    auto changed = description;
    changed.insert("windowDrag", replacement);
    guarded.applyMetadata(changed);
    check(rejected.errors.size() == 1, "Preview cannot change, erase or misencode its drag identity");
  }
}
QJsonObject macMetadata(int enabled = 7)
{
  auto description = metadata(1, 400, 300);
  fixture::addMacControls(description, enabled);
  return description;
}

// The 400 x 300 fixture can be letterboxed on a small high-DPI desktop.
QPointF macClientPoint(const Viewer &viewer, QPointF source)
{
  const auto video = viewer.videoRect();
  return video.topLeft() + QPointF(source.x() * video.width() / 400, source.y() * video.height() / 300);
}

void testBlankDragSurface()
{
  Recording recording;
  auto surface = Viewer::prepareDragSurface(-1);
  recording.attach(*surface);
  QCoreApplication::processEvents();
  auto description = macMetadata();
  description.insert("windowDrag", 82);
  surface->applyMetadata(description);
  surface->receiveFrame(frame(), 0);
  const auto handle = surface->internalWinId();
  check(
      handle && surface->isVisible() && surface->windowFlags().testFlag(Qt::WindowTransparentForInput) &&
          surface->windowFlags().testFlag(Qt::WindowDoesNotAcceptFocus) &&
          surface->testAttribute(Qt::WA_ShowWithoutActivating) && surface->focusPolicy() == Qt::NoFocus &&
          surface->grab().toImage().pixelColor(0, 0).alpha() == 0 && !surface->geometryRevision() &&
          !surface->firstFramePainted() && !surface->framePaintSerial() && recording.events.empty(),
      "The unbound surface had content, an owner or input"
  );
  check(!surface->bindDragSurface(71, 2, description), "A regular export acquired the blank surface");
  description.insert("splitDrag", true);
  check(
      !surface->bindDragSurface(0, 2, description) && !surface->bindDragSurface(71, 0, description),
      "An empty owner bound the surface"
  );
  auto remote = description;
  remote.insert("phase", "remote");
  check(!surface->bindDragSurface(71, 2, remote), "A committed viewer bypassed placement");
  check(
      surface->bindDragSurface(71, 2, description) && !surface->bindDragSurface(72, 3, description) &&
          surface->internalWinId() == handle && surface->provisionalWindowDrag() && !surface->framePaintSerial(),
      "Opening a split drag must bind exactly once to the existing passive surface"
  );
  makeReady(*surface, recording);
  check(
      surface->internalWinId() == handle && surface->grab().toImage().pixelColor(128, 98).alpha() == 0 &&
          recording.events.back().session == 71 && recording.events.back().epoch == 2,
      "Before placement the first decoded frame must remain covered and name only the new owner"
  );
  check(
      surface->windowHandle() && !surface->windowHandle()->flags().testFlag(Qt::WindowTransparentForInput) &&
          !surface->windowFlags().testFlag(Qt::WindowTransparentForInput) &&
          surface->windowFlags().testFlag(Qt::WindowDoesNotAcceptFocus) && surface->focusPolicy() == Qt::NoFocus &&
          surface->testAttribute(Qt::WA_ShowWithoutActivating),
      "The bound preview must match a normal drag surface before the pointer enters it"
  );
  focus(*surface, true);
  key(*surface, QEvent::KeyPress, Qt::Key_A, "a");
  key(*surface, QEvent::KeyRelease, Qt::Key_A, "a");
  for (const auto &point : {QPointF(16, 16), QPointF(200, 12), QPointF(200, 150)}) {
    mouse(*surface, QEvent::MouseButtonPress, macClientPoint(*surface, point));
    mouse(*surface, QEvent::MouseButtonRelease, macClientPoint(*surface, point), Qt::LeftButton, Qt::NoButton);
  }
  check(
      recording.count(MessageType::Input) == 0 && surface->provisionalWindowDrag() && surface->isVisible(),
      "A bound preview must reject the Mac controls, title bar, content and keyboard until commit"
  );
  surface->committed();
  check(
      !surface->windowFlags().testFlag(Qt::WindowTransparentForInput) &&
          !surface->windowFlags().testFlag(Qt::WindowDoesNotAcceptFocus) && surface->internalWinId() == handle,
      "Commit must restore normal interaction on the exact surface"
  );
  auto abandoned = Viewer::prepareDragSurface(-1);
  abandoned->close();
  check(!abandoned->bindDragSurface(71, 2, description), "A dismissed preparation was reused");
}

void testWindowDragSlices()
{
  auto description = macMetadata();
  description.insert("windowDrag", 82);
  Recording recording;
  Viewer viewer(1, 2, description);
  recording.attach(viewer);
  check(viewer.canSliceDrag(), "Mac controls are required for a split surface");
  viewer.setDragSlice(1, {}, false);
  makeReady(viewer, recording);
  const auto alpha = [&viewer](double y) {
    const auto shot = viewer.grab().toImage();
    return shot.pixelColor(shot.width() / 2, qRound(y * shot.height())).alpha();
  };
  check(alpha(.5) == 0, "The unplaced viewer flashed a whole window");
  viewer.setDragSlice(.5, QPointF(.5, .05), false);
  check(alpha(.2) == 0 && alpha(.75) == 255, "The outbound slice did not expose only the top half");
  viewer.setDragSlice(-.5, {}, false);
  check(alpha(.2) == 255 && alpha(.75) == 0, "The return slice did not expose only the bottom half");
  viewer.setDragSlice(0);
  check(
      waitUntil([&] { return viewer.dragSliceSettled(); }) && alpha(.2) == 255 && alpha(.75) == 255,
      "Drop did not wait for the fully painted surface"
  );
  const auto native = viewer.internalWinId();
  int frames = 0;
  viewer.onDragFrame = [&] { ++frames; };
  const auto clear = viewer.grab().toImage();
  (void)viewer.grab();
  check(!frames && waitUntil([&] { return frames == 1; }), "Two paints did not queue a single frame wakeup");
  viewer.onDragFrame = {};
  viewer.setDragSlice(.5, QPointF(.5, .05), false);
  viewer.releaseDragSlice(QRect(-10, 20, 200, 100), {90, 90});
  const auto released = viewer.grab().toImage();
  check(waitUntil([&] { return viewer.dragSliceSettled(); }), "Released frame did not settle");
  const auto held = viewer.grab().toImage();
  const QRect cursor(held.width() / 2, qRound(.7 * held.height()), held.width() / 12, held.height() / 10);
  check(
      held.copy(cursor) != clear.copy(cursor) && held.copy(cursor) == released.copy(cursor),
      "The visible pointer vanished or moved while settling a clamped drop"
  );
  viewer.releaseDragSlice(QRect(0, 0, 200, 100), {201, 90});
  check(viewer.grab().toImage() == clear, "Release painted outside the actual client");
  viewer.releaseDragSlice(QRect(0, 0, 200, 100), {100, 70});
  check(recording.count(MessageType::Input, "button") == 0, "The display layer sent a button");
  viewer.onDragFrame = [&] { ++frames; };
  (void)viewer.grab();
  viewer.setAttribute(Qt::WA_UnderMouse, false);
  viewer.committed();
  check(viewer.grab().toImage().copy(cursor) == held.copy(cursor), "Commit hid the pointer before native arrival");
  QEvent leave(QEvent::Leave);
  QCoreApplication::sendEvent(&viewer, &leave);
  QCoreApplication::processEvents();
  check(frames == 1, "Queued preview wakeup escaped a commit");
  viewer.onDragFrame = {};
  check(
      viewer.internalWinId() == native && viewer.grab().toImage() == clear,
      "Commit left a duplicate pointer or recreated the placed window"
  );
  viewer.releaseDragSlice(QRect(0, 0, 200, 100), {100, 70});
  check(viewer.grab().toImage() == clear, "Late release changed the committed window");
  Recording abandoned;
  Viewer cancelled(3, 4, description);
  abandoned.attach(cancelled);
  makeReady(cancelled, abandoned);
  cancelled.setDragSlice(.5, {}, false);
  cancelled.committed();
  const auto restored = cancelled.grab().toImage();
  check(
      restored.pixelColor(restored.width() / 2, restored.height() / 4).alpha() == 255,
      "The committed viewer retained a provisional crop"
  );
  Recording missed;
  Viewer noEnter(5, 6, description);
  missed.attach(noEnter);
  makeReady(noEnter, missed);
  const auto empty = noEnter.grab().toImage();
  noEnter.releaseDragSlice(QRect(0, 0, 200, 100), {100, 70});
  noEnter.setAttribute(Qt::WA_UnderMouse, false);
  noEnter.committed();
  check(
      noEnter.grab().toImage() != empty && waitUntil([&] { return noEnter.grab().toImage() == empty; }),
      "A missing native pointer event left a stationary release indicator"
  );
  viewer.coverReturnGrab(true, false, .35);
  check(alpha(.2) == 0 && alpha(.75) == 255, "The partial native strip failed to follow the remote grip");
  viewer.coverReturnGrab(true, false, NAN);
  check(alpha(.2) == 0 && alpha(.75) == 255, "Invalid offset changed the painted surface");
  viewer.coverReturnGrab(false);
  check(alpha(.2) == 255, "Reversing before crossing left a partial strip");
  viewer.coverReturnGrab(true, false, .35);
  check(waitUntil([&] { return alpha(.2) == 255; }), "An abandoned approach left a clipped native strip");
  viewer.coverReturnGrab(true);
  check(alpha(.2) == 255 && !viewer.dragSliceSettled(), "Return removed the entire tail before the Mac moved");
  check(
      waitUntil([&] { return alpha(.2) == 0 && alpha(.75) == 0; }), "The parked native viewer showed a second title bar"
  );
  viewer.coverReturnGrab(true, true);
  check(alpha(.98) == 0, "A compositor reposition on native end revealed the parked window");
  viewer.coverReturnGrab(false);
  check(alpha(.2) == 255, "A cancelled return left the viewer transparent");
  viewer.coverReturnGrab(true);
  check(
      waitUntil([&] { return alpha(.75) == 0; }) && waitUntil([&] { return alpha(.75) == 255; }),
      "Lost return heartbeat left an invisible viewer"
  );
}
void testMacWindowFrame()
{
  Recording recording;
  auto missing = macMetadata();
  missing.remove("macButtonAtlas");
  Viewer fallback(3, 4, missing);
  check(!fallback.windowFlags().testFlag(Qt::FramelessWindowHint), "No decoration despite missing native buttons");
  auto badge = macMetadata();
  badge["macButtonAtlas"] = QString::fromLatin1(QByteArray(96 * 64 * 4, char(255)).toBase64());
  Viewer placeholder(4, 5, badge);
  check(!placeholder.localWindowFrameAt({16, 16}), "A rectangular badge became a clickable control");
  Viewer viewer(1, 2, macMetadata());
  recording.attach(viewer);
  check(
      viewer.windowFlags().testFlag(Qt::FramelessWindowHint) && viewer.testAttribute(Qt::WA_TranslucentBackground),
      "A Mac title bar acquired a second window manager decoration"
  );
  check(
      viewer.localWindowFrameAt({16, 16}) && viewer.localWindowFrameAt({218, 15}) &&
          viewer.localWindowFrameAt({398, 158}) && !viewer.localWindowFrameAt({200, 50}),
      "Title bar, edge or application hit testing is incorrect"
  );
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  const auto press = [&](QPointF p) { mouse(viewer, QEvent::MouseButtonPress, macClientPoint(viewer, p)); };
  const auto release = [&](QPointF p) {
    mouse(viewer, QEvent::MouseButtonRelease, macClientPoint(viewer, p), Qt::LeftButton, Qt::NoButton);
  };
  const QPointF red(16, 16), yellow(39, 16), green(62, 16), content(180, 120);
  press(red);
  auto invalid = macMetadata();
  invalid["macButtonAtlas"] = "AQID";
  viewer.applyMetadata(invalid);
  press(red);
  release(red);
  viewer.applyMetadata(macMetadata());
  const auto shot = viewer.grab().toImage();
  const auto pixel = [&](QPointF p) {
    return shot.pixelColor((macClientPoint(viewer, p) * shot.devicePixelRatio()).toPoint());
  };
  check(
      pixel({0, 0}).alpha() == 0 && pixel(red) == QColor(Qt::red) && pixel(yellow) == QColor(Qt::yellow) &&
          pixel(green) == QColor(Qt::green),
      "Native button image or transparent Mac corners lost"
  );
  press(red);
  release(content);
  press(red);
  viewer.applyMetadata(macMetadata(6));
  release(red);
  press(red);
  release(red);
  viewer.applyMetadata(macMetadata());
  press(red);
  focus(viewer, false);
  focus(viewer, true);
  viewer.focusAcknowledged(8, recording.focusRequest());
  release(red);
  check(
      !recording.count(MessageType::Input, "window-close") && !recording.count(MessageType::Input, "button"),
      "A disabled, invisible, stale, or cancelled control sent input"
  );
  press(content);
  release(red);
  check(
      recording.count(MessageType::Input, "button") == 2 && !recording.count(MessageType::Input, "window-close"),
      "A content drag ending over close lost its release or closed the document"
  );
  press(red);
  release(red);
  check(
      recording.count(MessageType::Input, "window-close") == 1 && recording.count(MessageType::Input, "button") == 2 &&
          recording.last(MessageType::Input, "window-close").object.value("focusRevision").toInt() == 8,
      "A released red button did not address exactly one focused Mac window"
  );
  const InputPreparationBinding preparation{100, 6, {71, 83, 1}};
  press(red);
  check(
      viewer.beginInputPreparation(preparation) && viewer.finishInputPreparation(preparation, {}),
      "Could not exercise pointer gate over Mac controls"
  );
  release(red);
  check(recording.count(MessageType::Input, "window-close") == 1, "Red click crossed an input preparation gate");

  press(red);
  release(red);
  viewer.applyMetadata(macMetadata(6));
  viewer.applyMetadata(macMetadata());
  viewer.focusAcknowledged(9, recording.focusRequest());
  check(recording.count(MessageType::Input, "window-close") == 1, "Red click crossed a change of window controls");

  auto malformed = macMetadata();
  auto frame = malformed["macFrame"].toObject();
  frame.insert(
      "buttons", QJsonArray{QJsonArray{10, 500, 16, 16}, QJsonArray{10, 500, 16, 16}, QJsonArray{11, 500, 16, 16}}
  );
  malformed.insert("macFrame", frame);
  Viewer standard(3, 4, malformed);
  check(
      !standard.windowFlags().testFlag(Qt::FramelessWindowHint) && !standard.localWindowFrameAt(red),
      "Invalid Mac control bounds acquired a window management target"
  );
  auto toolbar = macMetadata();
  const MacWindowFrame tall{
      {QRect(18, 18, 16, 16), QRect(41, 18, 16, 16), QRect(64, 18, 16, 16)}, 7, 16, QRect(180, 18, 50, 16)
  };
  toolbar.insert("macFrame", tall.json());
  Recording unifiedRecording;
  Viewer unified(5, 6, toolbar);
  check(
      !unified.localWindowFrameAt({110, 26}) && unified.localWindowFrameAt({190, 26}),
      "Unified toolbar buttons were treated as draggable empty space"
  );
  unifiedRecording.attach(unified);
  makeReady(unified, unifiedRecording);
  const auto tallShot = unified.grab().toImage();
  const auto tallPixel = [&](QPointF p) {
    return tallShot.pixelColor((macClientPoint(unified, p) * tallShot.devicePixelRatio()).toPoint());
  };
  for (const QPointF point : {QPointF(5, 6), QPointF(394, 6), QPointF(5, 293), QPointF(394, 293)})
    check(
        tallPixel(point).alpha() == 0,
        "A tall unified toolbar retained the opaque video background around a curved corner"
    );
  check(
      pixel({6, 6}).alpha() > 200 && tallPixel({26, 26}) == QColor(Qt::red),
      "Taller corner clipping affected the short title bar or obscured the close control"
  );
}

void testRetinaWindowFrame()
{
  const auto pixels = fixture::retinaFrame();
  auto description = macMetadata();
  description["pixelWidth"] = 800;
  description["pixelHeight"] = 600;
  Recording recording;
  Viewer viewer(71, 3, description);
  recording.attach(viewer);
  viewer.resize(540, 444); // 1.35x client mapping, with letterboxing.
  makeReady(viewer, recording, pixels);
  makeFocused(viewer, recording);
  const auto shot = viewer.grab().toImage();
  const auto sample = [&](QPointF p) {
    return shot.pixelColor((macClientPoint(viewer, p) * shot.devicePixelRatio()).toPoint());
  };
  check(
      viewer.windowFlags().testFlag(Qt::FramelessWindowHint) && sample({16, 16}) == QColor(Qt::red) &&
          sample({39, 16}) == QColor(Qt::yellow) && sample({62, 16}) == QColor(Qt::green) &&
          sample({100, 100}).lightness() < 75,
      "Retina video moved or obscured the native window controls"
  );
  check(
      sample({1, 1}).alpha() == 0 && sample({398, 1}).alpha() == 0 && sample({1, 298}).alpha() == 0 &&
          sample({398, 298}).alpha() == 0 && shot.pixelColor(shot.width() / 2, 1).alpha() == 0 &&
          sample({200, 1}).alpha() == 255 && sample({200, 298}).alpha() == 255,
      "Retina corners, letterbox or straight edge coverage changed"
  );
  const auto position = macClientPoint(viewer, {16, 16});
  const auto mapped = viewer.mapToSource(position);
  check(mapped && near(mapped->x(), 16) && near(mapped->y(), 16), "Retina hit testing used backing pixels");
  mouse(viewer, QEvent::MouseButtonPress, position);
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  check(
      recording.count(MessageType::Input, "window-close") == 1 && !recording.count(MessageType::Input, "button"),
      "Retina close must address only the intended Mac control"
  );
}

void testMacWindowState()
{
  for (bool minimize : {false, true}) {
    Recording recording;
    Viewer viewer(1, 2, macMetadata());
    recording.attach(viewer);
    makeReady(viewer, recording);
    makeFocused(viewer, recording);
    const auto position = macClientPoint(viewer, {minimize ? 39.0 : 62.0, 16});
    mouse(viewer, QEvent::MouseButtonPress, position);
    mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
    check(
        minimize ? viewer.isMinimized() : viewer.isMaximized(), "Mac window control did not change local window state"
    );
    check(
        !recording.count(MessageType::Input, "button") && !recording.count(MessageType::Input, "window-close"),
        "A local state change clicked the Mac window"
    );
  }
}

void testMappingAndReadiness()
{
  Recording recording;
  Viewer viewer(31, 4, metadata());
  recording.attach(viewer);
  viewer.resize(400, 400);
  const auto rectangle = viewer.videoRect();
  check(
      near(rectangle.x(), 0) && near(rectangle.y(), 50) && near(rectangle.width(), 400) &&
          near(rectangle.height(), 300),
      "Letterbox rectangle was wrong"
  );
  check(!viewer.mapToSource({200, 20}), "Black bar accepted input");
  const auto middle = viewer.mapToSource({200, 200});
  check(middle && near(middle->x(), 320) && near(middle->y(), 240), "Source logical coordinate mapping was wrong");
  const auto edge = viewer.mapToSource({800, 800}, true);
  check(
      edge && edge->x() < 640 && edge->y() < 480 && near(edge->x(), 640), "Captured drag was not clamped inside source"
  );
  makeReady(viewer, recording);
  check(recording.count(MessageType::Input, "focus") == 0, "Viewer requested focus before host commit");
  viewer.repaint();
  QCoreApplication::processEvents();
  check(recording.count(MessageType::Ready) == 1, "Repeated paint duplicated Ready");
  check(
      recording.last(MessageType::Ready).session == 31 && recording.last(MessageType::Ready).epoch == 4,
      "Viewer messages lost session identity"
  );
  viewer.disconnected();
}

void testViewportLifecycle()
{
  Recording recording;
  auto viewer = std::make_unique<Viewer>(131, 14, metadata());
  recording.attach(*viewer);
  makeReady(*viewer, recording);
  makeFocused(*viewer, recording);
  QCoreApplication::processEvents();
  if (!QGuiApplication::platformName().startsWith("wayland")) {
    check(!viewer->waylandViewportState(), "A non-Wayland window manufactured native viewport evidence");
    check(!viewer->mapWaylandSurface({}, {20, 30}), "An unbound native surface point was mapped");
  }
  int invalidations = 0;
  viewer->onViewportInvalidated = [&] { ++invalidations; };
  viewer->repaint();
  QCoreApplication::processEvents();
  check(invalidations == 0, "An unchanged video repaint revoked its viewport");
  for (int i = 0; i < 3; ++i) {
    QMoveEvent event(viewer->pos(), viewer->pos());
    QCoreApplication::sendEvent(viewer.get(), &event);
  }
  check(invalidations == 0, "Viewport invalidation reentered the triggering native event");
  if (!waitUntil([&] { return invalidations == 1; })) {
    QTextStream(stderr) << "Viewport coalescing callbacks: expected=1 actual=" << invalidations << '\n';
    throw std::runtime_error("Native viewport changes were not coalesced");
  }
  focus(*viewer, false);
  check(waitUntil([&] { return invalidations == 2; }), "Focus loss did not revoke viewport observation");
  viewer->onViewportInvalidated = [&] { viewer.reset(); };
  viewer->disconnected();
  check(waitUntil([&] { return !viewer; }), "Viewport invalidation observer could not safely destroy viewer");
}

void testFocusQueueAndOwnership()
{
  Recording recording;
  Viewer viewer(32, 5, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  viewer.committed();
  focus(viewer, true);
  const auto request = recording.focusRequest();
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  check(recording.count(MessageType::Input, "button") == 0, "Click leaked before focus acknowledgement");
  viewer.focusAcknowledged(7, request + 1);
  check(recording.count(MessageType::Input, "button") == 0, "Stale focus reply released pending input");
  viewer.focusAcknowledged(7, request);
  check(recording.count(MessageType::Input, "button") == 2, "Activating click was swallowed instead of queued");
  const auto click = recording.last(MessageType::Input, "button").object;
  check(
      click.value("code").toInt() == 0 && !click.value("down").toBool() &&
          click.value("focusRevision").toInteger() == 7 && click.value("geometry").toInteger() == 1,
      "Click normalization or ownership revision was wrong"
  );
  mouse(viewer, QEvent::MouseButtonDblClick, viewer.videoRect().center());
  check(
      recording.last(MessageType::Input, "button").object.value("clickCount").toInt() == 2,
      "Double-click lost its native click count"
  );
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  check(
      recording.last(MessageType::Input, "button").object.value("clickCount").toInt() == 2,
      "Double-click release lost its native click count"
  );
  key(viewer, QEvent::KeyPress, Qt::Key_Left);
  key(viewer, QEvent::KeyPress, Qt::Key_Left);
  key(viewer, QEvent::KeyPress, Qt::Key_Left, {}, true);
  key(viewer, QEvent::KeyRelease, Qt::Key_Left, {}, true);
  check(recording.count(MessageType::Input, "key") == 2, "Duplicate down or autorepeat release was forwarded");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center(), Qt::RightButton, Qt::RightButton);
  const auto beforeLoss = recording.events.size();
  focus(viewer, false);
  check(recording.events.size() >= beforeLoss + 3, "Focus loss did not release owned key and button");
  check(
      recording.events[beforeLoss].object.value("kind") == "key" &&
          !recording.events[beforeLoss].object.value("down").toBool() &&
          recording.events[beforeLoss + 1].object.value("kind") == "button" &&
          !recording.events[beforeLoss + 1].object.value("down").toBool() &&
          recording.events[beforeLoss + 2].object.value("kind") == "release",
      "Ownership release ordering was wrong"
  );
  const auto afterLoss = recording.events.size();
  viewer.focusAcknowledged(7, request);
  key(viewer, QEvent::KeyRelease, Qt::Key_Left);
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::RightButton, Qt::NoButton);
  check(recording.events.size() == afterLoss, "Late physical ups or focus ack duplicated released input");
  focus(viewer, true);
  key(viewer, QEvent::KeyPress, Qt::Key_Tab, "\t");
  const auto secondRequest = recording.focusRequest();
  check(secondRequest > request, "Focus request serial did not advance");
  const auto beforeStale = recording.count(MessageType::Input, "key");
  viewer.focusAcknowledged(7, request);
  check(recording.count(MessageType::Input, "key") == beforeStale, "Old lease acknowledged a new request");
  viewer.focusAcknowledged(8, secondRequest);
  check(
      recording.last(MessageType::Input, "key").object.value("code").toInt() == Qt::Key_Tab,
      "Qt focus traversal swallowed Tab"
  );
  viewer.close();
  check(recording.count(MessageType::Return) == 1, "Closing viewer did not return original window");
  check(!recording.last(MessageType::Input, "key").object.value("down").toBool(), "Close stranded a pressed key");
}

void testModifierRelease()
{
  Recording recording;
  Viewer viewer(37, 10, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  QKeyEvent shiftedKey(QEvent::KeyPress, Qt::Key_A, Qt::ShiftModifier, "A");
  QCoreApplication::sendEvent(&viewer, &shiftedKey);
  check(
      recording.last(MessageType::Input, "key").object.value("modifiers").toInt() == Qt::ShiftModifier,
      "Modifier press was not delivered"
  );
  focus(viewer, false);
  const auto release = recording.last(MessageType::Input, "key").object;
  check(
      !release.value("down").toBool() && release.value("modifiers").toInt(-1) == 0,
      "Focus-loss release retained the modifier-down flags"
  );
  viewer.disconnected();
}

void testFocusRevocation()
{
  Recording recording;
  Viewer viewer(38, 11, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  const auto firstRequest = recording.focusRequest();
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  const auto beforeRevoke = recording.events.size();
  viewer.focusAcknowledged(0, firstRequest + 1);
  check(recording.events.size() == beforeRevoke, "Unrelated focus revocation affected the active lease");
  viewer.focusAcknowledged(0, firstRequest);
  check(
      recording.events.size() == beforeRevoke + 3 && recording.events[beforeRevoke].object.value("kind") == "key" &&
          !recording.events[beforeRevoke].object.value("down").toBool() &&
          recording.events[beforeRevoke + 1].object.value("kind") == "button" &&
          !recording.events[beforeRevoke + 1].object.value("down").toBool() &&
          recording.events[beforeRevoke + 2].object.value("kind") == "release",
      "Revocation did not release owned input before cancelling the lease"
  );
  const auto afterRevoke = recording.events.size();
  viewer.focusAcknowledged(0, firstRequest);
  viewer.focusAcknowledged(7, firstRequest);
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a", true);
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseMove, viewer.videoRect().center(), Qt::NoButton, Qt::NoButton);
  viewer.repaint();
  focus(viewer, true);
  viewer.committed();
  QCoreApplication::processEvents();
  check(
      recording.events.size() == afterRevoke,
      "Passive paint, pointer movement, stale ack or held input reclaimed a revoked lease"
  );

  // An intentional click creates a fresh request and remains queued until its
  // acknowledgement; a late revocation of the previous request cannot erase it.
  const int buttons = recording.count(MessageType::Input, "button");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  const auto secondRequest = recording.focusRequest();
  check(
      secondRequest > firstRequest && recording.count(MessageType::Input, "button") == buttons,
      "Reclaiming click skipped the fresh focus handshake"
  );
  viewer.focusAcknowledged(0, firstRequest);
  viewer.focusAcknowledged(8, secondRequest);
  check(
      recording.count(MessageType::Input, "button") == buttons + 2 &&
          recording.last(MessageType::Input, "button").object.value("focusRevision").toInteger() == 8,
      "Reclaiming click was lost or sent with the revoked lease"
  );

  viewer.focusAcknowledged(0, secondRequest);
  const int keys = recording.count(MessageType::Input, "key");
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  const auto thirdRequest = recording.focusRequest();
  check(
      thirdRequest > secondRequest && recording.count(MessageType::Input, "key") == keys,
      "Deliberate key did not queue behind a fresh focus request"
  );
  viewer.focusAcknowledged(9, thirdRequest);
  key(viewer, QEvent::KeyRelease, Qt::Key_B, "b");
  check(recording.count(MessageType::Input, "key") == keys + 2, "Keyboard focus reclaim lost its paired input");
  viewer.focusAcknowledged(0, secondRequest);
  mouse(viewer, QEvent::MouseMove, viewer.videoRect().center(), Qt::NoButton, Qt::NoButton);
  check(
      recording.last(MessageType::Input, "move").object.value("focusRevision").toInteger() == 9,
      "Stale revocation cancelled a newer acknowledged lease"
  );

  viewer.focusAcknowledged(0, thirdRequest);
  QWheelEvent wheel(
      viewer.videoRect().center(), viewer.videoRect().center(), {}, {0, 120}, Qt::NoButton, Qt::NoModifier,
      Qt::NoScrollPhase, false
  );
  QCoreApplication::sendEvent(&viewer, &wheel);
  const auto fourthRequest = recording.focusRequest();
  check(
      fourthRequest > thirdRequest && recording.count(MessageType::Input, "scroll") == 0,
      "Deliberate scroll did not queue behind a fresh focus request"
  );
  viewer.focusAcknowledged(10, fourthRequest);
  check(
      recording.count(MessageType::Input, "scroll") == 1 &&
          recording.last(MessageType::Input, "scroll").object.value("focusRevision").toInteger() == 10,
      "Scroll focus reclaim lost its input"
  );
  viewer.disconnected();
}

void testResizeAndScroll()
{
  Recording recording;
  Viewer viewer(33, 6, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  viewer.resize(420, 315);
  check(waitUntil([&] { return recording.count(MessageType::Resize) == 1; }), "Resize was not requested");
  check(!recording.last(MessageType::Input, "key").object.value("down").toBool(), "Resize stranded a pressed key");
  const auto buttonCount = recording.count(MessageType::Input, "button");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  check(recording.count(MessageType::Input, "button") == buttonCount, "Input crossed an unacknowledged resize");
  auto updated = metadata(2, 800, 600);
  updated.insert("resizeRequest", recording.last(MessageType::Resize).object.value("request"));
  viewer.applyMetadata(updated);
  viewer.applyMetadata(metadata());
  check(viewer.geometryRevision() == 2, "Stale metadata rolled back geometry");
  const int focusCount = recording.count(MessageType::Input, "focus");
  viewer.receiveFrame(frame(), 1);
  QCoreApplication::processEvents();
  viewer.repaint();
  QCoreApplication::processEvents();
  check(
      recording.count(MessageType::Input, "focus") == focusCount,
      "Old encoded frame arriving after metadata enabled resized input"
  );
  viewer.receiveFrame(frame(), 2);
  check(
      waitUntil([&] { return recording.count(MessageType::Input, "focus") > focusCount; }),
      "Resized frame did not establish a new focus request"
  );
  viewer.focusAcknowledged(9, recording.focusRequest());
  QWheelEvent wheel(
      viewer.videoRect().center(), viewer.videoRect().center(), {}, {0, 120}, Qt::NoButton, Qt::NoModifier,
      Qt::NoScrollPhase, false
  );
  QCoreApplication::sendEvent(&viewer, &wheel);
  const auto scroll = recording.last(MessageType::Input, "scroll").object;
  check(
      near(scroll.value("dy").toDouble(), 40) && near(scroll.value("x").toDouble(), 400) &&
          near(scroll.value("y").toDouble(), 300) && scroll.value("geometry").toInteger() == 2,
      "Wheel normalization used stale geometry or units"
  );
  viewer.showMinimized();
  QCoreApplication::processEvents();
  check(
      !recording.last(MessageType::Input, "visibility").object.value("visible").toBool(),
      "Minimize did not notify capture priority"
  );
  viewer.disconnected();
  const auto messages = recording.events.size();
  viewer.close();
  check(recording.events.size() == messages, "Disconnected viewer wrote to a dead channel");
}

void testBoundedDecodeQueue()
{
  Recording recording;
  Viewer viewer(34, 7, metadata());
  recording.attach(viewer);
  for (int i = 0; i < 17; ++i)
    viewer.receiveFrame(frame(), 1);
  check(
      recording.count(MessageType::Return) == 1 && !recording.errors.isEmpty(),
      "Decoder backlog was not bounded with safe return"
  );
  check(!viewer.firstFramePainted(), "Backlogged stream became ready without painting");
  viewer.disconnected();
}

void testQueuedFrameRevision()
{
  Recording recording;
  Viewer viewer(35, 8, metadata());
  recording.attach(viewer);
  viewer.show();
  QCoreApplication::processEvents();
  viewer.receiveFrame(frame(), 1);
  // Change metadata while the first decode is still queued. The next malformed
  // access unit is a worker barrier: its error arrives after that old decode.
  viewer.applyMetadata(metadata(2, 800, 600));
  viewer.receiveFrame("not an Annex B access unit", 2);
  check(waitUntil([&] { return !recording.errors.isEmpty(); }), "Decode worker did not report malformed frame");
  QCoreApplication::processEvents();
  check(
      !viewer.firstFramePainted() && recording.count(MessageType::Ready) == 0,
      "Decode queued before resize was painted as current geometry"
  );
  viewer.receiveFrame(frame(), 2);
  check(waitUntil([&] { return viewer.firstFramePainted(); }), "Current geometry did not recover after stale decode");
  check(
      recording.last(MessageType::Ready).object.value("geometry").toInteger() == 2,
      "First frame readiness acknowledged the wrong geometry"
  );
  viewer.disconnected();
}

void testKeyboardRouteFenceAndResume()
{
  Recording recording;
  Viewer viewer(41, 14, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  QKeyEvent shift(QEvent::KeyPress, Qt::Key_Shift, Qt::ShiftModifier);
  QCoreApplication::sendEvent(&viewer, &shift);
  const auto request = originalRoute(viewer, recording);
  const auto before = recording.events.size();
  const auto focusCount = recording.count(MessageType::Input, "focus");
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Keyboard fence was not acknowledged");
  check(
      recording.events.size() == before + 1 && recording.routes.back().inputCount == before + 1 &&
          recording.events.back().object.value("kind") == "key" &&
          recording.events.back().object.value("code").toInt() == Qt::Key_Shift &&
          !recording.events.back().object.value("down").toBool() &&
          recording.events.back().object.value("modifiers").toInt(-1) == 0 &&
          recording.events.back().object.value("focusRevision").toInteger() == 7,
      "Held Shift was not released with its owner before the route acknowledgment"
  );

  mouse(viewer, QEvent::MouseMove, viewer.videoRect().center(), Qt::NoButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  check(
      recording.count(MessageType::Input, "button") == 2 && recording.count(MessageType::Input, "release") == 0 &&
          recording.count(MessageType::Input, "focus") == focusCount &&
          recording.last(MessageType::Input, "button").object.value("focusRevision").toInteger() == 7,
      "Quiescence released pointer ownership or replaced the focus lease"
  );
  const int keys = recording.count(MessageType::Input, "key");
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  key(viewer, QEvent::KeyPress, Qt::Key_Tab, "\t");
  key(viewer, QEvent::KeyRelease, Qt::Key_Tab, "\t");
  key(viewer, QEvent::KeyPress, Qt::Key_Shift, {}, true);
  key(viewer, QEvent::KeyRelease, Qt::Key_Shift, {}, true);
  QKeyEvent shortcut(QEvent::ShortcutOverride, Qt::Key_B, Qt::ControlModifier);
  shortcut.ignore();
  QCoreApplication::sendEvent(&viewer, &shortcut);
  check(shortcut.isAccepted(), "Fenced shortcut escaped into local Qt shortcut handling");
  check(recording.count(MessageType::Input, "key") == keys, "Fenced input or repeats leaked to the host");

  // A key arriving synchronously during the resume send remains fenced until
  // the acknowledgement has actually been accepted by the transport.
  const auto routeSend = viewer.onKeyboardRouteSend;
  viewer.onKeyboardRouteSend = [&](const KeyboardRouteControl &control) {
    const bool result = routeSend(control);
    if (control.action == KeyboardRouteAction::Acknowledge && control.mode == KeyboardRouteMode::Viewer &&
        control.result == KeyboardRouteResult::Ready)
      key(viewer, QEvent::KeyPress, Qt::Key_Z, "z");
    return result;
  };
  viewer.keyboardRoute(resumeRoute(request));
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Exact keyboard resume was rejected");
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b", true);
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  key(viewer, QEvent::KeyPress, Qt::Key_Z, "z", true);
  key(viewer, QEvent::KeyRelease, Qt::Key_B, "b");
  key(viewer, QEvent::KeyRelease, Qt::Key_Z, "z");
  key(viewer, QEvent::KeyRelease, Qt::Key_Shift);
  check(recording.count(MessageType::Input, "key") == keys, "Resume replayed a held key or its orphan up");
  const auto acknowledgedAt = recording.routes.back().inputCount;
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  key(viewer, QEvent::KeyRelease, Qt::Key_B, "b");
  check(
      recording.count(MessageType::Input, "key") == keys + 2 && recording.events.size() == acknowledgedAt + 2,
      "Fresh paired input did not follow the successful resume acknowledgment"
  );
  viewer.disconnected();
}

void testBoundedMediaRecovery()
{
  Recording recording;
  Viewer viewer(811, 37, metadata());
  recording.attach(viewer);
  viewer.setMediaRecoveryEnabled(true);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  const auto delivered = recording.count(MessageType::Input, "key");
  check(delivered > 0, "Recovery test did not establish a held keyboard owner");
  // Queue the overload without processing GUI completion events. The original
  // implementation returned the entire window on its 17th incoming access
  // unit. Negotiated media recovery must keep the window, revoke input and
  // discard the old GOP before requesting a self-contained replacement.
  for (int i = 0; i < 17; ++i)
    viewer.receiveFrame(frame(), viewer.geometryRevision());
  check(viewer.videoRecovering(), "Decoder overflow did not enter the bounded recovery state");
  check(recording.count(MessageType::Return) == 0, "Decoder overload returned the window prematurely");
  check(
      recording.count(MessageType::Input, "key") > delivered,
      "Decoder overload did not release the exact held keyboard owner"
  );
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  check(
      recording.count(MessageType::Input, "key") == delivered + 1,
      "A new press escaped through a suspended video/input route"
  );
  check(
      waitUntil([&] { return recording.count(MessageType::Input, "video-recovery") == 1; }),
      "Draining the decoder queue did not send exactly one recovery request"
  );
  const auto &requested = recording.last(MessageType::Input, "video-recovery");
  check(
      requested.session == 811 && requested.epoch == 37 && requested.object.value("geometry").toInteger() == 1 &&
          requested.object.value("request").toInteger() == 1,
      "Recovery request lost its session, geometry or monotonic identity"
  );
  viewer.receiveFrame(QByteArray::fromHex("000000014188"), viewer.geometryRevision());
  check(
      viewer.videoRecovering() && recording.count(MessageType::Input, "video-recovery") == 1,
      "Dependent frame bypassed recovery or triggered a repeat request"
  );
  viewer.receiveFrame(frame(), viewer.geometryRevision());
  check(
      waitUntil([&] { return !viewer.videoRecovering(); }),
      "A self-contained keyframe did not reset, decode and paint after the drain"
  );
  check(
      recording.count(MessageType::Return) == 0 && recording.count(MessageType::Input, "video-recovery") == 1,
      "Completed recovery returned the window or repeated its one-shot request"
  );
  // Input must remain blocked until fresh user intent reestablishes focus.
  const auto beforeFocus = recording.count(MessageType::Input, "focus");
  QCoreApplication::processEvents();
  check(
      recording.count(MessageType::Input, "focus") == beforeFocus, "Recovered paint silently reused stale input focus"
  );
  viewer.close();
}

void testMediaPauseOnHiddenViewer()
{
  Recording recording;
  Viewer viewer(833, 11, metadata());
  recording.attach(viewer);
  viewer.setMediaRecoveryEnabled(true);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  const int sentKeys = recording.count(MessageType::Input, "key");
  viewer.hide();
  check(viewer.videoPaused(), "Hidden negotiated Viewer did not suspend decoding");
  check(
      recording.count(MessageType::Input, "key") == sentKeys + 1, "Hiding a Viewer did not release exactly its held key"
  );
  check(
      recording.count(MessageType::Input, "video-recovery") == 0,
      "Hidden Viewer began a timed IDR recovery before visibility returned"
  );
  for (int i = 0; i < 64; ++i)
    viewer.receiveFrame(frame(), viewer.geometryRevision());
  QCoreApplication::processEvents();
  check(
      recording.count(MessageType::Return) == 0 && viewer.videoPaused(),
      "Hidden frame burst consumed decoding capacity or returned source"
  );
  viewer.applyMetadata(metadata(2, 800, 600));
  check(
      viewer.videoPaused() && viewer.geometryRevision() == 2,
      "A hidden geometry update reopened unpainted input authority"
  );
  viewer.show();
  check(
      waitUntil([&] { return recording.count(MessageType::Input, "video-recovery") == 1; }),
      "Resuming hidden Viewer did not request exactly one post-drain IDR"
  );
  check(!viewer.videoPaused() && viewer.videoRecovering(), "Restored visibility bypassed decoder/input recovery fence");
  check(
      recording.last(MessageType::Input, "video-recovery").object.value("geometry").toInteger() == 2,
      "Visibility recovery reused a stale source geometry revision"
  );
  viewer.receiveFrame(frame(), 1);
  check(viewer.videoRecovering(), "Stale pre-minimize source video reopened input authority");
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  check(recording.count(MessageType::Input, "key") == sentKeys + 1, "Input leaked before the resumed IDR was painted");
  viewer.receiveFrame(frame(), viewer.geometryRevision());
  check(
      waitUntil([&] { return !viewer.videoRecovering(); }),
      "Resumed hidden Viewer did not decode and paint independent keyframe"
  );
  check(
      recording.count(MessageType::Return) == 0 && recording.count(MessageType::Input, "video-recovery") == 1,
      "Resumed window returned source or requested repeated IDRs"
  );
  viewer.close();
}

void testKeyboardRouteBusyAndGenerations()
{
  Recording recording;
  Viewer viewer(42, 15, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  auto request = originalRoute(viewer, recording);
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  const auto before = recording.events.size();
  viewer.keyboardRoute(request);
  check(
      recording.lastRoute().result == KeyboardRouteResult::Busy && recording.events.size() == before,
      "Held mouse button was released to force a keyboard handoff"
  );
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  check(recording.count(MessageType::Input, "button") == 2, "Busy response lost the held button owner");
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Busy generation was reused after mouse up");
  request.binding.generation = 2;
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Fresh generation did not quiesce");
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Exact valid quiescence was not idempotent");
  auto stale = resumeRoute(request);
  stale.binding.generation = 1;
  viewer.keyboardRoute(stale);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Old generation resumed a newer fence");
  stale = resumeRoute(request);
  ++stale.binding.focusRevision;
  viewer.keyboardRoute(stale);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Wrong focus binding resumed keyboard input");
  const int keys = recording.count(MessageType::Input, "key");
  key(viewer, QEvent::KeyPress, Qt::Key_C, "c");
  key(viewer, QEvent::KeyRelease, Qt::Key_C, "c");
  check(recording.count(MessageType::Input, "key") == keys, "Rejected resume reopened the keyboard gate");
  auto later = request;
  later.binding.generation = 3;
  viewer.keyboardRoute(later);
  check(recording.lastRoute().result == KeyboardRouteResult::Busy, "New attempt replaced an existing fence");
  viewer.keyboardRoute(resumeRoute(request));
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Later rejected attempt stranded the old fence");
  viewer.keyboardRoute(later);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Rejected later attempt was not remembered");
  later.binding.generation = 4;
  viewer.keyboardRoute(later);
  viewer.keyboardRoute(resumeRoute(request));
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Retired resume reopened a fresh route");
  key(viewer, QEvent::KeyPress, Qt::Key_D, "d");
  key(viewer, QEvent::KeyRelease, Qt::Key_D, "d");
  check(recording.count(MessageType::Input, "key") == keys, "Retired resume allowed new key forwarding");
  viewer.disconnected();
}

void testKeyboardRoutePendingFocus(ForwardingScope scope = ForwardingScope::Keyboard, bool resumeImmediately = false)
{
  Recording recording;
  Viewer viewer(43, 16, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  viewer.committed();
  focus(viewer, true);
  auto request = originalRoute(viewer, recording);
  request.binding.scope = scope;
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Pending focus accepted a keyboard lease");
  ++request.binding.generation;
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  key(viewer, QEvent::KeyRelease, Qt::Key_B, "b");
  mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
  mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
  QWheelEvent wheel(
      viewer.videoRect().center(), viewer.videoRect().center(), {}, {0, 120}, Qt::NoButton, Qt::NoModifier,
      Qt::NoScrollPhase, false
  );
  QCoreApplication::sendEvent(&viewer, &wheel);
  const auto send = viewer.onSend;
  bool quiesced = false;
  viewer.onSend = [&](MessageType type, const QJsonObject &object, std::uint64_t session, std::uint64_t epoch) {
    const bool sent = send(type, object, session, epoch);
    if (!quiesced && type == MessageType::Input && object.value("kind") == "key" && object.value("down").toBool()) {
      quiesced = true;
      viewer.keyboardRoute(request);
      if (resumeImmediately)
        viewer.keyboardRoute(resumeRoute(request));
    }
    return sent;
  };
  viewer.focusAcknowledged(7, recording.focusRequest());
  check(quiesced && recording.lastRoute().result == KeyboardRouteResult::Ready, "Pending flush did not quiesce");
  check(
      recording.count(MessageType::Input, "key") == 2 &&
          !recording.last(MessageType::Input, "key").object.value("down").toBool() &&
          recording.last(MessageType::Input, "key").object.value("code").toInt() == Qt::Key_A &&
          recording.routes.back().inputCount == 4,
      "Reentrant quiescence failed to release the in-flight key before acknowledgment"
  );
  const bool all = scope == ForwardingScope::All;
  check(
      recording.count(MessageType::Input, "button") == (all ? 0 : 2) &&
          recording.count(MessageType::Input, "scroll") == (all ? 0 : 1) &&
          recording.count(MessageType::Input, "release") == 0,
      "Forwarding scope did not govern the already-detached pending-focus queue"
  );
  viewer.keyboardRoute(resumeRoute(request));
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a", true);
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  check(recording.count(MessageType::Input, "key") == 2, "Queued held key replayed after resume");
  viewer.disconnected();
}

void testFullInputFenceAndResume()
{
  Recording recording;
  Viewer viewer(47, 20, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  auto request = originalRoute(viewer, recording);
  request.binding.scope = ForwardingScope::All;
  const auto position = viewer.videoRect().center();
  mouse(viewer, QEvent::MouseButtonPress, position);
  const auto held = recording.events.size();
  viewer.keyboardRoute(request);
  check(
      recording.lastRoute().result == KeyboardRouteResult::Busy && recording.events.size() == held,
      "Full handoff interrupted an existing button owner"
  );
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Full busy generation was reusable");
  ++request.binding.generation;
  key(viewer, QEvent::KeyPress, Qt::Key_Shift);
  viewer.keyboardRoute(request);
  check(
      recording.lastRoute().result == KeyboardRouteResult::Ready && recording.lastRoute().binding == request.binding,
      "Full handoff did not acknowledge the exact scope"
  );
  check(
      recording.last(MessageType::Input, "key").object["down"] == false,
      "Full handoff did not release a delivered key before acknowledging"
  );
  const auto before = recording.events.size();
  const auto scroll = [&] {
    QWheelEvent event(position, position, {3, -4}, {120, -120}, Qt::NoButton, Qt::NoModifier, Qt::ScrollUpdate, false);
    QCoreApplication::sendEvent(&viewer, &event);
  };
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseButtonPress, position);
  mouse(viewer, QEvent::MouseButtonDblClick, position);
  scroll();
  check(recording.events.size() == before, "Full fence leaked key, button, motion or either scroll axis");

  auto partial = resumeRoute(request);
  partial.binding.scope = ForwardingScope::Keyboard;
  viewer.keyboardRoute(partial);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Keyboard scope resumed a full-input fence");
  scroll();
  check(recording.events.size() == before, "Mismatched scope reopened pointer forwarding");
  const auto routeSend = viewer.onKeyboardRouteSend;
  viewer.onKeyboardRouteSend = [&](const KeyboardRouteControl &control) {
    const bool sent = routeSend(control);
    if (control.mode == KeyboardRouteMode::Viewer && control.result == KeyboardRouteResult::Ready) {
      mouse(viewer, QEvent::MouseButtonPress, position, Qt::RightButton, Qt::LeftButton | Qt::RightButton);
      scroll();
    }
    return sent;
  };
  viewer.keyboardRoute(resumeRoute(request));
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Exact full-input resume failed");
  // Both presses began while the fence was closed, including one from inside
  // the resume callback. Their drags, repeat downs and physical ups stay orphaned.
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::LeftButton | Qt::RightButton);
  mouse(viewer, QEvent::MouseButtonPress, position);
  scroll();
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::RightButton);
  scroll();
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::RightButton, Qt::NoButton);
  key(viewer, QEvent::KeyRelease, Qt::Key_Shift);
  check(recording.events.size() == before, "Resume replayed fenced pointer input or lost a held-button tombstone");
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseButtonPress, position);
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  scroll();
  check(
      recording.events.size() == before + 4 && recording.events.back().object["kind"] == "scroll",
      "Neutral pointer input did not resume after the exact acknowledgement"
  );
  viewer.disconnected();
}

void testFullInputFenceInvalidation()
{
  Recording recording;
  Viewer viewer(48, 21, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  auto request = originalRoute(viewer, recording);
  request.binding.scope = ForwardingScope::All;
  viewer.keyboardRoute(request);
  const auto position = viewer.videoRect().center();
  mouse(viewer, QEvent::MouseButtonPress, position);
  viewer.focusAcknowledged(0, recording.focusRequest());
  check(
      recording.lastRoute().action == KeyboardRouteAction::Withdraw && recording.lastRoute().binding == request.binding,
      "Full invalidation lost its exact scope"
  );
  const auto before = recording.events.size();
  focus(viewer, true);
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::LeftButton);
  mouse(viewer, QEvent::MouseButtonPress, position, Qt::RightButton, Qt::LeftButton | Qt::RightButton);
  check(recording.events.size() == before, "Focus changes reopened an invalidated full-input fence");
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Invalidated full-input fence was revived");
  viewer.keyboardRoute(resumeRoute(request));
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::RightButton);
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::RightButton, Qt::NoButton);
  check(recording.events.size() == before, "Invalidation lost pointer tombstones before physical ups");
  mouse(viewer, QEvent::MouseButtonPress, position);
  check(
      recording.events.size() == before + 1 && recording.events.back().object["kind"] == "focus",
      "Fresh click did not request focus after full-input resume"
  );
  viewer.focusAcknowledged(8, recording.focusRequest());
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  check(recording.count(MessageType::Input, "button") == 2, "Fresh post-resume click did not retain its owner");
  viewer.disconnected();
}

void testPreparationGateSurvivesAllResume()
{
  Recording recording;
  Viewer viewer(61, 22, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  const InputPreparationBinding preparation{100, 6, {71, 83, 1}};
  check(viewer.beginInputPreparation(preparation), "Preparation gate did not close");
  const auto before = recording.events.size();
  const auto position = viewer.videoRect().center();
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseButtonPress, position);
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  check(recording.events.size() == before, "Preparation forwarded the withheld click or keyboard input");
  check(viewer.requestInputPreparationFocus(preparation), "Preparation did not admit explicit focus-only intent");
  check(
      recording.events.size() == before + 1 && recording.events.back().object["kind"] == "focus",
      "Preparation focus intent synthesized input"
  );
  viewer.focusAcknowledged(9, recording.focusRequest());
  auto all = originalRoute(viewer, recording, 1, 9);
  all.binding.scope = ForwardingScope::All;
  viewer.keyboardRoute(all);
  check(
      recording.lastRoute().result == KeyboardRouteResult::Ready && viewer.allForwardingFenced(all.binding) &&
          viewer.inputPreparationFenced(preparation),
      "Genuine All could not coexist with preparation"
  );
  viewer.keyboardRoute(resumeRoute(all));
  check(
      recording.lastRoute().result == KeyboardRouteResult::Ready && !viewer.allForwardingFenced(all.binding) &&
          viewer.inputPreparationFenced(preparation),
      "Host resume incorrectly consumed the preparation gate"
  );
  const auto resumed = recording.events.size();
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseButtonPress, position);
  mouse(viewer, QEvent::MouseButtonRelease, position, Qt::LeftButton, Qt::NoButton);
  key(viewer, QEvent::KeyPress, Qt::Key_B, "b");
  key(viewer, QEvent::KeyRelease, Qt::Key_B, "b");
  check(recording.events.size() == resumed, "Host All resume exposed input before preparation cleanup");
  auto stale = preparation;
  ++stale.request;
  check(!viewer.finishInputPreparation(stale, {}), "Substituted preparation origin opened the gate");
  check(viewer.finishInputPreparation(preparation, {}), "Exact preparation cleanup did not retire the gate");
  mouse(viewer, QEvent::MouseMove, position, Qt::NoButton, Qt::NoButton);
  check(recording.events.size() == resumed + 1, "Completed preparation cleanup did not allow fresh neutral input");
  viewer.disconnected();
}

void testNewViewerInheritsPreparationGate()
{
  Recording recording;
  Viewer viewer(62, 22, metadata());
  recording.attach(viewer);
  const InputPreparationBinding preparation{101, 6, {71, 84, 1}};
  // Bridge installs its connection gate before showing/admitting a new
  // Viewer, including after the consumed Host All fence has gone away.
  check(viewer.beginInputPreparation(preparation), "New Viewer could not inherit preparation gate");
  makeReady(viewer, recording);
  viewer.committed();
  focus(viewer, true);
  const auto before = recording.events.size();
  const auto point = viewer.videoRect().center();
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  mouse(viewer, QEvent::MouseMove, point, Qt::NoButton, Qt::NoButton);
  mouse(viewer, QEvent::MouseButtonPress, point);
  mouse(viewer, QEvent::MouseButtonRelease, point, Qt::LeftButton, Qt::NoButton);
  check(
      viewer.inputPreparationFenced(preparation) && recording.events.size() == before &&
          recording.count(MessageType::Input, "focus") == 0,
      "New Viewer bypassed connection preparation through automatic focus or source input"
  );
  auto stale = preparation;
  ++stale.request;
  check(
      !viewer.finishInputPreparation(stale, {}) && viewer.inputPreparationFenced(preparation),
      "Old cleanup opened the new Viewer's preparation gate"
  );
  check(viewer.finishInputPreparation(preparation, {}), "Exact cleanup did not retire inherited preparation");
  viewer.disconnected();
}

void testFullInputFenceReceiptLifetime()
{
  Recording recording;
  Viewer viewer(249, 32, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  auto request = originalRoute(viewer, recording);
  request.binding.scope = ForwardingScope::All;
  unsigned revocations = 0;
  viewer.onForwardingFenceChanged = [&] {
    ++revocations;
    check(
        !viewer.allForwardingFenced(request.binding),
        "A changing forwarding fence was advertised as completed during its revocation callback"
    );
  };
  const auto send = viewer.onKeyboardRouteSend;
  viewer.onKeyboardRouteSend = [&](const KeyboardRouteControl &control) {
    if (control.result == KeyboardRouteResult::Ready) {
      check(
          revocations != 0 && !viewer.allForwardingFenced(control.binding),
          "A nested queue check accepted a fence while its acknowledgement was still on stack"
      );
      if (control.mode == KeyboardRouteMode::Viewer)
        check(revocations == 2, "Resume acknowledgement preceded retained-receipt revocation");
    }
    return send(control);
  };
  check(!viewer.allForwardingFenced(request.binding), "An absent All gate passed queue admission");
  viewer.keyboardRoute(request);
  check(
      revocations == 1 && viewer.allForwardingFenced(request.binding),
      "Exact acknowledged All gate did not become eligible after dispatch unwound"
  );
  auto substituted = request.binding;
  ++substituted.generation;
  check(!viewer.allForwardingFenced(substituted), "Different All generation borrowed the current fence");
  substituted = request.binding;
  substituted.scope = ForwardingScope::Keyboard;
  check(!viewer.allForwardingFenced(substituted), "Keyboard scope was treated as a complete input fence");
  viewer.keyboardRoute(request);
  check(revocations == 1, "Duplicate exact request needlessly revoked the retained fence");
  viewer.keyboardRoute(resumeRoute(request));
  check(
      revocations == 2 && !viewer.allForwardingFenced(request.binding),
      "Resumed All route retained a live queue receipt without any geometry change"
  );
  viewer.keyboardRoute(request);
  check(!viewer.allForwardingFenced(request.binding), "Retired generation revived exact queue admission");
  viewer.onKeyboardRouteSend = send;
  ++request.binding.generation;
  viewer.keyboardRoute(request);
  check(revocations == 3 && viewer.allForwardingFenced(request.binding), "Fresh gate could not acquire a new receipt");
  viewer.focusAcknowledged(0, recording.focusRequest());
  check(
      revocations == 4 && !viewer.allForwardingFenced(request.binding),
      "Focus invalidation left the exact forwarding receipt live"
  );
  viewer.onForwardingFenceChanged = {};
  viewer.disconnected();

  for (unsigned phase = 0; phase < 3; ++phase) {
    Recording ownedRecording;
    auto owned = std::make_unique<Viewer>(250 + phase, 33, metadata());
    ownedRecording.attach(*owned);
    makeReady(*owned, ownedRecording);
    makeFocused(*owned, ownedRecording);
    auto route = originalRoute(*owned, ownedRecording);
    route.binding.scope = ForwardingScope::All;
    if (phase != 0)
      owned->keyboardRoute(route);
    owned->onForwardingFenceChanged = [&] { owned.reset(); };
    if (phase == 0)
      owned->keyboardRoute(route);
    else if (phase == 1)
      owned->keyboardRoute(resumeRoute(route));
    else
      owned->disconnected();
    check(!owned, "Destructive forwarding-fence callback did not complete safely");
  }
}

void testKeyboardRouteBindingValidation()
{
  Recording recording;
  Viewer viewer(46, 19, metadata());
  recording.attach(viewer);
  makeReady(viewer, recording);
  makeFocused(viewer, recording);
  auto request = originalRoute(viewer, recording);
  auto foreign = request;
  ++foreign.binding.owner.epoch;
  viewer.keyboardRoute(foreign);
  auto malformed = request;
  malformed.binding.generation = 0;
  viewer.keyboardRoute(malformed);
  malformed = request;
  malformed.action = KeyboardRouteAction::Acknowledge;
  malformed.result = KeyboardRouteResult::Ready;
  viewer.keyboardRoute(malformed);
  check(recording.routes.empty(), "Malformed or foreign route reached the send callback");

  for (int mismatch = 0; mismatch < 3; ++mismatch) {
    auto stale = request;
    if (mismatch == 0)
      ++stale.binding.focusRequest;
    else if (mismatch == 1)
      ++stale.binding.focusRevision;
    else
      ++stale.binding.geometry;
    viewer.keyboardRoute(stale);
    check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Mismatched focus/geometry accepted a route");
    ++request.binding.generation;
  }
  key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
  key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
  check(recording.count(MessageType::Input, "key") == 2, "Rejected route fenced normal keyboard forwarding");
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Ready, "Current binding was not accepted");

  // A resize acknowledgment does not by itself make the old painted frame safe
  // for a fresh route. The old fence can still be explicitly resumed.
  viewer.applyMetadata(metadata(2, 800, 600));
  check(
      recording.lastRoute().action == KeyboardRouteAction::Withdraw &&
          recording.lastRoute().reason == KeyboardRouteReason::GeometryChanged,
      "Source geometry change did not withdraw the route"
  );
  viewer.keyboardRoute(resumeRoute(request));
  ++request.binding.generation;
  request.binding.geometry = 2;
  viewer.keyboardRoute(request);
  check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Unpainted geometry accepted a new route");
  viewer.disconnected();
}

void testKeyboardRouteInvalidation()
{
  for (const auto reason :
       {KeyboardRouteReason::FocusChanged, KeyboardRouteReason::GeometryChanged, KeyboardRouteReason::Hidden,
        KeyboardRouteReason::Returned, KeyboardRouteReason::Disconnected}) {
    Recording recording;
    Viewer viewer(44, 17, metadata());
    recording.attach(viewer);
    makeReady(viewer, recording);
    makeFocused(viewer, recording);
    const auto request = originalRoute(viewer, recording);
    viewer.keyboardRoute(request);
    key(viewer, QEvent::KeyPress, Qt::Key_C, "c");
    if (reason == KeyboardRouteReason::FocusChanged)
      viewer.focusAcknowledged(0, recording.focusRequest());
    else if (reason == KeyboardRouteReason::GeometryChanged)
      viewer.resize(420, 315);
    else if (reason == KeyboardRouteReason::Hidden) {
      QEvent hidden(QEvent::Hide);
      QCoreApplication::sendEvent(&viewer, &hidden);
    } else if (reason == KeyboardRouteReason::Returned)
      viewer.close();
    else
      viewer.disconnected();

    if (reason == KeyboardRouteReason::Disconnected) {
      check(recording.routes.size() == 1, "Disconnect tried to withdraw over a dead transport");
      const auto before = recording.events.size();
      viewer.keyboardRoute(resumeRoute(request));
      key(viewer, QEvent::KeyPress, Qt::Key_D, "d");
      viewer.close();
      check(recording.events.size() == before && recording.routes.size() == 1, "Disconnected route sent input");
      continue;
    }
    check(
        recording.routes.size() == 2 && recording.lastRoute().action == KeyboardRouteAction::Withdraw &&
            recording.lastRoute().binding == request.binding && recording.lastRoute().reason == reason,
        "Route invalidation did not withdraw its exact binding and reason"
    );
    const int keys = recording.count(MessageType::Input, "key");
    viewer.keyboardRoute(request);
    check(recording.lastRoute().result == KeyboardRouteResult::Stale, "Invalidated route was acknowledged again");

    if (reason == KeyboardRouteReason::GeometryChanged) {
      check(waitUntil([&] { return recording.count(MessageType::Resize) == 1; }), "Route resize was not requested");
      auto next = metadata(2, 800, 600);
      next.insert("resizeRequest", recording.last(MessageType::Resize).object.value("request"));
      viewer.applyMetadata(next);
      const int focuses = recording.count(MessageType::Input, "focus");
      viewer.receiveFrame(frame(), 2);
      check(
          waitUntil([&] { return recording.count(MessageType::Input, "focus") > focuses; }),
          "Resized route did not repaint before reclaiming focus"
      );
      viewer.focusAcknowledged(8, recording.focusRequest());
    } else if (reason != KeyboardRouteReason::Returned) {
      if (reason == KeyboardRouteReason::Hidden) {
        QEvent shown(QEvent::Show);
        QCoreApplication::sendEvent(&viewer, &shown);
      }
      focus(viewer, true);
      mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
      mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
      viewer.focusAcknowledged(8, recording.focusRequest());
    }
    key(viewer, QEvent::KeyPress, Qt::Key_D, "d");
    key(viewer, QEvent::KeyRelease, Qt::Key_D, "d");
    check(recording.count(MessageType::Input, "key") == keys, "Focus, show or resize reopened the keyboard fence");
    viewer.keyboardRoute(resumeRoute(request));
    check(
        recording.lastRoute().result == KeyboardRouteResult::Ready,
        "Exact host resume could not clear an invalidated focus/geometry binding"
    );
    key(viewer, QEvent::KeyPress, Qt::Key_C, "c", true);
    key(viewer, QEvent::KeyRelease, Qt::Key_C, "c");
    check(recording.count(MessageType::Input, "key") == keys, "Invalidation erased held-key suppression");
    if (reason != KeyboardRouteReason::Returned) {
      key(viewer, QEvent::KeyPress, Qt::Key_D, "d");
      key(viewer, QEvent::KeyRelease, Qt::Key_D, "d");
      check(
          recording.count(MessageType::Input, "key") == keys + 2, "Exact resume did not restore fresh keyboard input"
      );
    }
    viewer.disconnected();
  }
}

void testKeyboardRouteSendFailure(ForwardingScope scope = ForwardingScope::Keyboard)
{
  for (int failure = 0; failure < 5; ++failure) {
    Recording recording;
    Viewer viewer(45, 18, metadata());
    recording.attach(viewer);
    makeReady(viewer, recording);
    makeFocused(viewer, recording);
    auto request = originalRoute(viewer, recording);
    request.binding.scope = scope;
    if (failure == 0) {
      key(viewer, QEvent::KeyPress, Qt::Key_Shift);
      const auto send = viewer.onSend;
      viewer.onSend = [=](MessageType type, const QJsonObject &object, std::uint64_t session, std::uint64_t epoch) {
        send(type, object, session, epoch);
        return false;
      };
      viewer.keyboardRoute(request);
      check(recording.routes.empty(), "Failed key-up send still acknowledged a ready original route");
    } else if (failure == 3) {
      viewer.onKeyboardRouteSend = {};
      viewer.keyboardRoute(request);
    } else {
      if (failure == 2)
        viewer.keyboardRoute(request);
      const auto send = viewer.onKeyboardRouteSend;
      viewer.onKeyboardRouteSend = [=](const KeyboardRouteControl &control) {
        send(control);
        if (failure == 4)
          throw std::runtime_error("Fixture route send failed");
        return false;
      };
      viewer.keyboardRoute(failure == 1 ? request : resumeRoute(request));
    }
    const auto before = recording.events.size();
    const auto routes = recording.routes.size();
    key(viewer, QEvent::KeyPress, Qt::Key_A, "a");
    key(viewer, QEvent::KeyRelease, Qt::Key_A, "a");
    mouse(viewer, QEvent::MouseButtonPress, viewer.videoRect().center());
    mouse(viewer, QEvent::MouseButtonRelease, viewer.videoRect().center(), Qt::LeftButton, Qt::NoButton);
    viewer.keyboardRoute(resumeRoute(request));
    viewer.close();
    check(
        recording.events.size() == before && recording.routes.size() == routes,
        "Failed keyboard fence send did not disconnect and stop further writes"
    );
  }
}
} // namespace

int main(int argc, char **argv)
{
  QApplication application(argc, argv);
  application.setQuitOnLastWindowClosed(false);
  try {
    testDecoder();
    testHardwareTransferReuse();
    testMediaMetrics();
    testAttachedWindowLifecycle();
    testPopupDismissalFence();
    testInputMethodIsExplicitlyUnsupported();
    testFocusedClipboardLifetime();
    testMappingAndReadiness();
    testProvisionalWindowDrag();
    testBlankDragSurface();
    testWindowDragSlices();
    testMacWindowFrame();
    testRetinaWindowFrame();
    testMacWindowState();
    testViewportLifecycle();
    testFocusQueueAndOwnership();
    testModifierRelease();
    testFocusRevocation();
    testResizeAndScroll();
    testBoundedDecodeQueue();
    testBoundedMediaRecovery();
    testMediaPauseOnHiddenViewer();
    testQueuedFrameRevision();
    testKeyboardRouteFenceAndResume();
    testKeyboardRouteBusyAndGenerations();
    testKeyboardRoutePendingFocus();
    testKeyboardRoutePendingFocus(ForwardingScope::All);
    testKeyboardRoutePendingFocus(ForwardingScope::Keyboard, true);
    testKeyboardRoutePendingFocus(ForwardingScope::All, true);
    testFullInputFenceAndResume();
    testFullInputFenceInvalidation();
    testPreparationGateSurvivesAllResume();
    testNewViewerInheritsPreparationGate();
    testFullInputFenceReceiptLifetime();
    testKeyboardRouteBindingValidation();
    testKeyboardRouteInvalidation();
    testKeyboardRouteSendFailure();
    testKeyboardRouteSendFailure(ForwardingScope::All);
    QTextStream(
        stdout
    ) << "PASS: H.264 decode/reset, malformed video, rejected input-method compositions, "
         "letterboxing/scaling, first painted readiness, "
         "queued activating click, stale focus, special keys/repeat, ordered release, resize fencing, "
         "double-click, focus revocation/reclaim, scroll, minimize, safe return, disconnect, bounded video queue, "
         "queued geometry race, negotiated bounded decoder recovery, hidden-viewer pause/IDR and input revocation, "
         "keyboard fence ordering, pointer/focus preservation, held-key tombstones, "
         "route generations, pending focus fence, full-input scope, pointer tombstones, "
         "exact queue-receipt gate/revocation, destructive fence callbacks, route invalidation/resume and send "
         "failure\n";
    return 0;
  } catch (const std::exception &error) {
    QTextStream(stderr) << "FAIL: " << error.what() << '\n';
    return 1;
  }
}
