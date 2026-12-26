/*
 * Deskflow -- mouse and keyboard sharing utility
 * SPDX-FileCopyrightText: (C) 2025 Deskflow Developers
 * SPDX-FileCopyrightText: (C) 2012 - 2016 Synergy App Ltd
 * SPDX-FileCopyrightText: (C) 2004 Chris Schoeneman
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */

#pragma once
#include <CoreGraphics/CoreGraphics.h>

extern "C"
{
  using CGSConnectionID = int;
  CGError CGSSetConnectionProperty(CGSConnectionID cid, CGSConnectionID targetCID, CFStringRef key, CFTypeRef value);
  int _CGSDefaultConnection();
}

namespace deskflow {
// Both the Core screen switch and a passive drag surface change cursor
// visibility while another app is frontmost. Use Deskflow's existing
// connection-local setting for whichever process owns the hide count.
inline bool allowBackgroundCursor()
{
  const auto connection = _CGSDefaultConnection();
  return CGSSetConnectionProperty(connection, connection, CFSTR("SetsCursorInBackground"), kCFBooleanTrue) ==
         kCGErrorSuccess;
}
} // namespace deskflow
