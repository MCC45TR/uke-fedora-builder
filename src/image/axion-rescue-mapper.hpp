// SPDX-License-Identifier: MIT
#pragma once
#include "protected-physical-cohort.hpp"
#include <memory>

namespace uke::protected_boot {
class MappedAxionRescue {
public:
    ~MappedAxionRescue();
    MappedAxionRescue(MappedAxionRescue&&) noexcept;
    MappedAxionRescue& operator=(MappedAxionRescue&&) noexcept;
    // Borrowed read-only verified root. Retain this owner while using the map.
    int fd() const noexcept;
private:
    struct State;
    explicit MappedAxionRescue(std::unique_ptr<State>);
    std::unique_ptr<State> state_;
    friend MappedAxionRescue map_axion_rescue(const PhysicalBootDevices&, const ValidatedAxionRescue&);
};

// The boot policy must exclude concurrent writers to Super for the period of
// use. This call changes only transient device-mapper state and performs no
// filesystem operation. On failure it removes only its own map UUIDs.
MappedAxionRescue map_axion_rescue(const PhysicalBootDevices&, const ValidatedAxionRescue&);

struct AxionRescueEnrollment {
    ImmutableKernelContext kernel;
    std::string trusted_spki_sha256;
    std::span<const unsigned char> public_key, manifest, signature;
};

class MountedAxionRescue {
public:
    ~MountedAxionRescue();
    MountedAxionRescue(MountedAxionRescue&&) noexcept;
    MountedAxionRescue& operator=(MountedAxionRescue&&) noexcept;
    static constexpr const char* path = "/sysroot";
    // Exec the original util-linux switch_root while this owner still holds
    // the verified mount. A failed exec leaves cleanup to this owner.
    [[noreturn]] void enter();
private:
    struct State;
    explicit MountedAxionRescue(std::unique_ptr<State>);
    std::unique_ptr<State> state_;
    friend MountedAxionRescue mount_enrolled_axion_rescue(const AxionRescueEnrollment&);
};

// PID 1 calls this only after explicit recovery selection, with /dev, /proc,
// /sys, /run and dm-verity ready. The verified initramfs supplies the kernel
// context, key pin and switch_root executable. The owner releases the mount
// and both mappings if the caller cannot execute the handoff.
[[nodiscard]] MountedAxionRescue mount_enrolled_axion_rescue(const AxionRescueEnrollment&);
}
