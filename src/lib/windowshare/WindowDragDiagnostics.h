/*
 * SPDX-FileCopyrightText: (C) 2026 Deskflow Contributors
 * SPDX-License-Identifier: GPL-2.0-only WITH LicenseRef-OpenSSL-Exception
 */
#pragma once
#include "LifecycleDiagnostics.h"

namespace deskflow::windowshare {
// Opt-in, low-frequency transitions outside the event tap. Do not include
// titles, application names, coordinates, input payloads or peer identifiers.
inline bool windowDragDiagnosticsEnabled()
{
  static const bool enabled = qgetenv("DESKFLOW_WINDOWSHARE_DRAG_DIAGNOSTICS") == "1";
  return enabled;
}

inline void
windowDragDiagnostic(const char *step, const char *state, const QString &message, const QJsonObject &details = {})
{
  if (windowDragDiagnosticsEnabled())
    lifecycleDiagnostic("Window drag", step, state, message, details);
}
} // namespace deskflow::windowshare
