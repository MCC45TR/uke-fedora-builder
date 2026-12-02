// SPDX-License-Identifier: MIT
#pragma once
#include "protected-cohort-manifest.hpp"

namespace uke::protected_boot {
// Use the original Fedora lpdump to check each independent copy of the three
// logical metadata slots. The immutable initramfs supplies /usr/bin/lpdump
// and /proc. The caller owns the pinned, read-only Super fd.
ObservedAxionRescueExtent inspect_axion_rescue_extent(int super_fd, uint64_t rescue_bytes);
ObservedFedoraRescueExtent inspect_fedora_rescue_extent(int super_fd, uint64_t rescue_bytes);
}
