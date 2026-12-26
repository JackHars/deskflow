/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once

#include <QHostAddress>
#include <QString>

namespace deskflow::windowshare {
// Physical interface and route checks belong to the session supervisor.
// Never let an explicit source become a wildcard or trigger DNS resolution.
inline bool unicastIPv4(const QHostAddress &ip)
{
  // Exclude 0/8, multicast, reserved addresses and the limited broadcast.
  return ip.protocol() == QAbstractSocket::IPv4Protocol && ip.toIPv4Address() >= 0x01000000U &&
         ip.toIPv4Address() < 0xe0000000U;
}

inline bool validDirectLink(const QString &source, const QString &destination)
{
  const auto unicast = [](const QString &text) {
    const QHostAddress ip(text);
    return unicastIPv4(ip) && ip.toString() == text && !ip.isLoopback();
  };
  return source != destination && unicast(source) && unicast(destination);
}
} // namespace deskflow::windowshare
