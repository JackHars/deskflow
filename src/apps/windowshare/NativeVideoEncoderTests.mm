/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "NativeVideoEncoder_mac.h"
#include "Transport.h"
#include "VideoDecoder.h"
#import <Foundation/Foundation.h>
#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QScopeGuard>
#include <QTextStream>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstring>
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

struct Output
{
  QByteArray bytes;
  QString error;
  bool keyframe = false;
  using Clock = std::chrono::steady_clock;
  Clock::time_point submitted, completed;
};
void receive(void *pending, void *reference, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample)
{
  auto &frame = *static_cast<Output *>(reference);
  if (status != noErr || (flags & kVTEncodeInfo_FrameDropped) || !sample || !CMSampleBufferDataIsReady(sample)) {
    frame.error = "Missing VideoToolbox output";
  } else {
    frame.error = native::annexB(sample, frame.bytes, frame.keyframe);
  }
  if (pending) {
    frame.completed = Output::Clock::now();
    static_cast<std::atomic<unsigned> *>(pending)->fetch_sub(1);
  }
}

struct Encoder
{
  VTCompressionSessionRef session = nullptr;
  ~Encoder()
  {
    if (session) {
      VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
      VTCompressionSessionInvalidate(session);
      CFRelease(session);
    }
  }
};

CVPixelBufferRef pattern(CaptureSize size, unsigned i)
{
  CVPixelBufferRef pixels = nullptr;
  check(
      CVPixelBufferCreate(
          nullptr, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
          (__bridge CFDictionaryRef)
              @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}},
          &pixels
      ) == kCVReturnSuccess,
      "Synthetic pixel buffer failed"
  );
  const auto locked = CVPixelBufferLockBaseAddress(pixels, 0);
  if (locked != kCVReturnSuccess) {
    CVPixelBufferRelease(pixels);
    throw std::runtime_error("Cannot fill synthetic pixels");
  }
  // Moving bars with two broad reference patches. No desktop or capture permission is involved.
  auto *luma = static_cast<unsigned char *>(CVPixelBufferGetBaseAddressOfPlane(pixels, 0));
  const auto stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0);
  for (int x = 0; x < size.width; ++x)
    luma[x] = x < 40 ? 20 : (x >= size.width - 40 ? 230 : ((x + 2 * i) / 5 % 2 ? 216 : 36));
  for (int y = 1; y < size.height; ++y)
    std::memcpy(luma + stride * y, luma, size.width);
  std::memset(
      CVPixelBufferGetBaseAddressOfPlane(pixels, 1), 128,
      CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * CVPixelBufferGetHeightOfPlane(pixels, 1)
  );
  CVPixelBufferUnlockBaseAddress(pixels, 0);
  return pixels;
}

void roundTrip(CaptureSettings settings, CaptureSize size, const QString &samples)
{
  std::array<Output, 6> frames;
  Encoder encoder;
  native::EncoderMode mode;
  const auto rate = settings.frameRate;
  check(
      native::prepareEncoder(encoder.session, receive, nullptr, settings, size, rate, mode) == noErr,
      "Cannot start synthetic encoder"
  );
  check(
      mode.bitRate == settings.averageBitRate(size.width, size.height) && (settings.retina || !mode.lowLatency),
      "Incorrect preset"
  );
  for (unsigned i = 0; i < frames.size(); ++i) {
    const auto pixels = pattern(size, i);
    const auto options = i == 0 || i == 3 ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    const auto status = VTCompressionSessionEncodeFrame(
        encoder.session, pixels, CMTimeMake(i, rate), CMTimeMake(1, rate), (__bridge CFDictionaryRef)options,
        &frames[i], nullptr
    );
    CVPixelBufferRelease(pixels);
    check(status == noErr, "VideoToolbox rejected synthetic pixels");
    if (!mode.hardware)
      check(
          VTCompressionSessionCompleteFrames(encoder.session, CMTimeMake(i, rate)) == noErr &&
              !frames[i].bytes.isEmpty(),
          "Software encoder retained a still frame"
      );
  }
  check(VTCompressionSessionCompleteFrames(encoder.session, kCMTimeInvalid) == noErr, "Encoder did not drain");
  check(
      native::setEncoderRate(encoder.session, 10) == noErr && native::setEncoderRate(encoder.session, rate) == noErr,
      "Encoder could not resume foreground rate"
  );
  VideoDecoder decoder(false);
  for (unsigned i = 0; i < frames.size(); ++i) {
    const auto &frame = frames[i];
    check(frame.error.isEmpty() && !frame.bytes.isEmpty(), "Missing synthetic frame");
    if (i == 0 || i == 3) {
      check(frame.keyframe, "Encoder ignored forced recovery keyframe");
      decoder.reset();
    }
    const auto payload = encodeFramePayload(1, frame.bytes);
    const auto result = decoder.decode(payload.mid(8));
    check(
        result.error.isEmpty() && result.image.size() == QSize(size.width, size.height),
        "Decoder did not return the requested pixel dimensions"
    );
    check(
        qGray(result.image.pixel(20, 20)) < 40 && qGray(result.image.pixel(size.width - 20, 20)) > 210,
        "Reference pixels did not survive the round trip"
    );
  }
  if (!samples.isEmpty()) {
    QFile file(QDir(samples).filePath(QString("%1x%2.h264").arg(size.width).arg(size.height)));
    check(
        file.open(QIODevice::WriteOnly | QIODevice::NewOnly) && file.write(frames[0].bytes) == frames[0].bytes.size(),
        "Cannot save independent media-load sample"
    );
  }
  QTextStream(stdout) << size.width << 'x' << size.height << " rate=" << rate << " target=" << mode.bitRate
                      << " hardware=" << mode.hardware << " lowLatency=" << mode.lowLatency
                      << " frames=" << frames.size() << Qt::endl;
}

// Optional paced load. It uses the host's three-frame in-flight bound and
// includes conversion to the wire format, but no screen, network or viewer.
void measure(CaptureSettings settings, CaptureSize size)
{
  using Clock = Output::Clock;
  const auto rate = settings.frameRate;
  std::vector<Output> frames(rate * 5);
  std::atomic<unsigned> pending{0};
  std::array<CVPixelBufferRef, 6> images{};
  const auto release = qScopeGuard([&] {
    for (auto image : images)
      if (image)
        CVPixelBufferRelease(image);
  });
  for (unsigned i = 0; i < images.size(); ++i)
    images[i] = pattern(size, i);
  Encoder encoder;
  native::EncoderMode mode;
  check(
      native::prepareEncoder(encoder.session, receive, &pending, settings, size, rate, mode) == noErr,
      "Cannot prepare measured encoder"
  );
  const auto start = Clock::now();
  bool refresh = true;
  for (unsigned i = 0; i < frames.size(); ++i) {
    const auto deadline = start + std::chrono::nanoseconds(i * 1'000'000'000LL / rate);
    std::this_thread::sleep_until(deadline);
    if (pending.load() >= 3 || Clock::now() - deadline >= std::chrono::nanoseconds(1'000'000'000LL / rate)) {
      refresh = true;
      continue;
    }
    const auto force = refresh || i % (rate * 2) == 0;
    const auto options = force ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    pending.fetch_add(1);
    frames[i].submitted = Clock::now();
    check(
        VTCompressionSessionEncodeFrame(
            encoder.session, images[i % images.size()], CMTimeMake(i, rate), CMTimeMake(1, rate),
            (__bridge CFDictionaryRef)options, &frames[i], nullptr
        ) == noErr,
        "Encoder rejected a paced frame"
    );
    if (!mode.hardware)
      check(
          VTCompressionSessionCompleteFrames(encoder.session, CMTimeMake(i, rate)) == noErr,
          "Software encoder failed to drain"
      );
    refresh = false;
  }
  check(
      VTCompressionSessionCompleteFrames(encoder.session, kCMTimeInvalid) == noErr && pending.load() == 0,
      "Paced encoder did not drain"
  );
  std::vector<double> times;
  for (const auto &frame : frames) {
    if (frame.submitted == Clock::time_point{})
      continue;
    check(frame.error.isEmpty() && !frame.bytes.isEmpty(), "Paced frame encoding failed");
    times.push_back(std::chrono::duration<double, std::milli>(frame.completed - frame.submitted).count());
  }
  check(!times.empty(), "No frames completed");
  std::sort(times.begin(), times.end());
  QTextStream(stdout) << size.width << 'x' << size.height << " targetFps=" << rate << " hardware=" << mode.hardware
                      << " lowLatency=" << mode.lowLatency << " completed=" << times.size() << '/' << frames.size()
                      << " medianMs=" << times[times.size() / 2] << " p95Ms=" << times[(times.size() * 95 - 1) / 100]
                      << Qt::endl;
  check(times.size() > 3, "Encoder stalled at the in-flight limit");
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool {
    QCoreApplication app(argc, argv);
    try {
      const auto args = app.arguments();
      if (args.size() == 2 && args[1] == "--measure") {
        measure({}, {560, 334});
        for (const auto size :
             {CaptureSize{1120, 668},
              {1920, 1080},
              {2560, 1600},
              CaptureSettings{60, true}.pixels(2517, 1048, 2, true),
              {3840, 2160}})
          measure({60, true}, size);
        return 0;
      }
      const bool extended = args.size() == 3 && args[1] == "--samples";
      check(args.size() == 1 || extended, "Usage: windowshare-encoder-tests [--samples NEW_DIRECTORY | --measure]");
      const auto samples = extended ? args[2] : QString{};
      check(!extended || (!samples.isEmpty() && QDir().mkdir(samples)), "Choose a new sample directory");
      roundTrip({}, {560, 334}, samples);
      const CaptureSettings retina{60, true};
      roundTrip(retina, retina.pixels(560, 334, 1, true), samples);
      if (extended)
        for (const auto size :
             {CaptureSize{1920, 1080},
              {2560, 1600},
              retina.pixels(2517, 1048, 2, true),
              retina.pixels(2880, 1620, 2, true),
              retina.pixels(1620, 2880, 2, true),
              retina.pixels(2880, 1800, 2, true)})
          roundTrip(retina, size, samples);
      return 0;
    } catch (const std::exception &error) {
      QTextStream(stderr) << error.what() << Qt::endl;
      return 1;
    }
  }
}
