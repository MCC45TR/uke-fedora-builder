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
}
