/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#include "NativeVideoEncoder_mac.h"
#include "Core.h"
#import <Foundation/Foundation.h>

namespace deskflow::windowshare::native {
OSStatus setEncoderRate(VTCompressionSessionRef session, unsigned rate)
{
  const auto expected = @(rate), interval = @(rate * 2);
  const auto status =
      VTSessionSetProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)expected);
  return status != noErr ? status
                         : VTSessionSetProperty(
                               session, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)interval
                           );
}

OSStatus prepareEncoder(
    VTCompressionSessionRef &session, VTCompressionOutputCallback callback, void *reference, CaptureSettings settings,
    CaptureSize size, unsigned rate, EncoderMode &mode
)
{
  const auto prepare = [&](bool lowLatency) -> OSStatus {
    auto specification = [NSMutableDictionary dictionary];
    specification[(__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = @YES;
    if (@available(macOS 11.3, *)) {
      if (lowLatency)
        specification[(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
    }
    VTCompressionSessionRef candidate = nullptr;
    auto status = VTCompressionSessionCreate(
        kCFAllocatorDefault, size.width, size.height, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)specification,
        nullptr, nullptr, callback, reference, &candidate
    );
    if (status != noErr || !candidate)
      return status != noErr ? status : kVTVideoEncoderNotAvailableNowErr;
    const auto bitRate = settings.averageBitRate(size.width, size.height);
    VTSessionSetProperty(candidate, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(candidate, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    if (@available(macOS 11.0, *)) {
      if (lowLatency)
        VTSessionSetProperty(candidate, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
    }
    // Apple's low-latency encoder requires High profile. Ordinary streams
    // retain Main profile, including the fallback on unsupported hardware.
    const auto profile = lowLatency ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_H264_Main_AutoLevel;
    const auto profileStatus = VTSessionSetProperty(candidate, kVTCompressionPropertyKey_ProfileLevel, profile);
    const auto bitRateStatus =
        VTSessionSetProperty(candidate, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFNumberRef) @(bitRate));
    if (lowLatency && profileStatus != noErr)
      status = profileStatus;
    else if (settings.retina && bitRateStatus != noErr)
      status = bitRateStatus;
    else
      status = setEncoderRate(candidate, rate);
    VTSessionSetProperty(candidate, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFNumberRef) @2);
    if (!lowLatency)
      VTSessionSetProperty(candidate, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFNumberRef) @0);
    if (status == noErr)
      status = VTCompressionSessionPrepareToEncodeFrames(candidate);
    if (status != noErr) {
      VTCompressionSessionInvalidate(candidate);
      CFRelease(candidate);
      return status;
    }
    CFTypeRef hardware = nullptr;
    VTSessionCopyProperty(
        candidate, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, nullptr, &hardware
    );
    mode = {hardware && CFEqual(hardware, kCFBooleanTrue), lowLatency, bitRate};
    if (hardware)
      CFRelease(hardware);
    session = candidate;
    return noErr;
  };
  if (@available(macOS 11.3, *)) {
    if (settings.retina && prepare(true) == noErr)
      return noErr;
  }
  return prepare(false);
}

QString annexB(CMSampleBufferRef sample, QByteArray &output, bool &keyframe)
{
  constexpr std::size_t maxAccessUnit = maxPayload - 8; // wire geometry prefix
  keyframe = true;
  auto attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if (attachments && CFArrayGetCount(attachments)) {
    auto first = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
    keyframe = !CFDictionaryContainsKey(first, kCMSampleAttachmentKey_NotSync) ||
               CFDictionaryGetValue(first, kCMSampleAttachmentKey_NotSync) == kCFBooleanFalse;
  }
  auto format = CMSampleBufferGetFormatDescription(sample);
  if (!format)
    return "Missing H.264 format description";
  int lengthSize = 0;
  size_t parameterCount = 0, parameterSize = 0;
  const std::uint8_t *parameter = nullptr;
  if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          format, 0, &parameter, &parameterSize, &parameterCount, &lengthSize
      ) != noErr ||
      lengthSize < 1 || lengthSize > 4 || parameterCount > 32) {
    return "VideoToolbox returned invalid H.264 parameters";
  }
  constexpr char startCode[] = {0, 0, 0, 1};
  if (keyframe) {
    for (size_t index = 0; index < parameterCount; ++index) {
      if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
              format, index, &parameter, &parameterSize, nullptr, nullptr
          ) != noErr ||
          !parameter || !parameterSize || parameterSize > maxAccessUnit ||
          std::size_t(output.size()) + 4 + parameterSize > maxAccessUnit)
        return "Invalid H.264 parameter size";
      output.append(startCode, 4);
      output.append(reinterpret_cast<const char *>(parameter), qsizetype(parameterSize));
    }
  }
  auto block = CMSampleBufferGetDataBuffer(sample);
  if (!block)
    return "Cannot read encoded H.264 data";
  const auto size = CMBlockBufferGetDataLength(block);
  if (size == 0 || size > maxAccessUnit) {
    return "Encoded window frame exceeds protocol limit";
  }
  QByteArray avcc(qsizetype(size), Qt::Uninitialized);
  if (CMBlockBufferCopyDataBytes(block, 0, size, avcc.data()) != noErr)
    return "Cannot read encoded H.264 data";
  size_t offset = 0;
  while (offset < size) {
    if (size - offset < unsigned(lengthSize)) {
      return "Truncated H.264 NAL header";
    }
    std::uint32_t length = 0;
    for (int byte = 0; byte < lengthSize; ++byte)
      length = (length << 8) | std::uint8_t(avcc[qsizetype(offset++)]);
    if (length == 0 || length > size - offset || std::size_t(output.size()) + 4 + length > maxAccessUnit) {
      return "Invalid H.264 NAL size";
    }
    output.append(startCode, 4);
    output.append(avcc.constData() + offset, length);
    offset += length;
  }
  return {};
}
} // namespace deskflow::windowshare::native
