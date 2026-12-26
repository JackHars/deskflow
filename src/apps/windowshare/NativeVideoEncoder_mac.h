/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include "CaptureSettings.h"
#include <QByteArray>
#include <QString>
#include <VideoToolbox/VideoToolbox.h>

namespace deskflow::windowshare::native {
struct EncoderMode
{
  bool hardware = false, lowLatency = false;
  int bitRate = 0;
};

// The caller owns the returned session and drains it on the capture queue.
OSStatus prepareEncoder(
    VTCompressionSessionRef &session, VTCompressionOutputCallback callback, void *reference, CaptureSettings settings,
    CaptureSize size, unsigned rate, EncoderMode &mode
);
OSStatus setEncoderRate(VTCompressionSessionRef session, unsigned rate);
QString annexB(CMSampleBufferRef sample, QByteArray &output, bool &keyframe);
} // namespace deskflow::windowshare::native
