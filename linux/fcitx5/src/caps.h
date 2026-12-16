// Red Line A for Fcitx5: password and sensitive fields. Header-only (no libFcitx5Core needed).
// Apache-2.0.
#pragma once

#include <fcitx-utils/capabilityflags.h>

namespace taipo {
inline bool isSecure(fcitx::CapabilityFlags f) { return f.testAny(fcitx::CapabilityFlag::PasswordOrSensitive); }
} // namespace taipo
