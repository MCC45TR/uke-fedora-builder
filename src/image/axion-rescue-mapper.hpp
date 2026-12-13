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
    friend MappedAxionRescue map_fedora_rescue(const PhysicalBootDevices&, const ValidatedFedoraRescue&);
    friend MappedAxionRescue map_fedora_rescue_usb(const ValidatedFedoraUsbRescue&);
};

// The boot policy must exclude concurrent writers to Super for the period of
// use. This call changes only transient device-mapper state and performs no
// filesystem operation. On failure it removes only its own map UUIDs.
MappedAxionRescue map_axion_rescue(const PhysicalBootDevices&, const ValidatedAxionRescue&);
MappedAxionRescue map_fedora_rescue(const PhysicalBootDevices&, const ValidatedFedoraRescue&);
MappedAxionRescue map_fedora_rescue_usb(const ValidatedFedoraUsbRescue&);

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
    friend MountedAxionRescue mount_axion_rescue(const PhysicalBootDevices&, const ValidatedAxionRescue&);
    friend MountedAxionRescue mount_fedora_rescue(const PhysicalBootDevices&, const ValidatedFedoraRescue&);
    friend MountedAxionRescue mount_fedora_rescue_usb(const ValidatedFedoraUsbRescue&);
};

// PID 1 supplies the admitted physical devices and an authenticated rescue
// manifest. The owner unwinds its mount and maps if the handoff fails.
[[nodiscard]] MountedAxionRescue mount_axion_rescue(const PhysicalBootDevices&, const ValidatedAxionRescue&);
[[nodiscard]] MountedAxionRescue mount_fedora_rescue(const PhysicalBootDevices&, const ValidatedFedoraRescue&);
[[nodiscard]] MountedAxionRescue mount_fedora_rescue_usb(const ValidatedFedoraUsbRescue&);
}
