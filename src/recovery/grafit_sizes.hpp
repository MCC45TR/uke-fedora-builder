// SPDX-License-Identifier: MIT
#pragma once
#include <algorithm>
#include <array>
#include <charconv>
#include <cstdio>
#include <cstdlib>
#include <dirent.h>
#include <limits.h>
#include <string>
#include <cstdint>
#include <string_view>

namespace grafit {
// Sizes are whole MiB. A manual preview has no authority over a real disk.
using Amount = std::uint64_t;
constexpr Amount GiB = 1024, MiB = 1048576;
constexpr Amount bootMinBytes = 512000000;
constexpr Amount bootMinMiB = (bootMinBytes + MiB - 1) / MiB;
enum class Unit { MiB, GiB, GB };
enum class Problem { None, NoPool, TooSmall, Options, Fedora, Android, StockCollision };

// Accept a decimal with at most six fractional digits. Never round the
// available extent up, or a requested allocation down.
constexpr Amount parseSize(std::string_view input, Unit unit, bool pool = false,
                           Amount minBytes = 0) {
    Amount whole = 0, fraction = 0, scale = 1;
    bool point = false;
    for (char c : input) {
        if (!point && (c == ',' || c == '.')) {
            point = true;
            continue;
        }
        if (c < '0' || c > '9')
            return 0;
        if (point) {
            if (scale >= 1000000)
                return 0;
            scale *= 10;
            fraction = fraction * 10 + (c - '0');
        } else {
            whole = whole * 10 + (c - '0');
            if (whole > UINT32_MAX)
                return 0;
        }
    }
    const Amount bytes = unit == Unit::MiB ? MiB : unit == Unit::GiB ? GiB * MiB : 1000000000;
    const Amount value = whole * bytes + fraction * bytes / scale;
    if (value < minBytes)
        return 0;
    const Amount result = value / MiB + (!pool && (value % MiB || fraction * bytes % scale));
    return result <= UINT32_MAX ? result : 0;
}

struct Sizes {
    Amount pool = 0, root = 128 * GiB;
    bool full = true;
    Amount rescue = 0, esp = 0, boot = 0, swap = 0;

    constexpr void rootOnly() {
        full = false;
        rescue = esp = boot = 0;
    }
    constexpr Amount extras(bool single) const {
        return rescue + esp + boot + swap + (single ? 0 : 4);
    }
    constexpr Amount available(bool single) const {
        return pool > extras(single) ? pool - extras(single) : 0;
    }
    constexpr Amount fedora(bool single) const { return single ? available(true) : root; }
    constexpr Amount android() const {
        return available(false) > root ? available(false) - root : 0;
    }
    constexpr bool setShare(Amount basisPoints) {
        if (!basisPoints || basisPoints > 10000 || !available(false))
            return false;
        root = (available(false) * basisPoints + 9999) / 10000;
        return true;
    }
    constexpr Problem review(bool single) const {
        if (!pool)
            return Problem::NoPool;
        if ((!full && (rescue || esp || boot)) || (esp && (esp < bootMinMiB || esp > 4 * GiB)) ||
            (boot && boot < bootMinMiB) || (swap && swap < GiB))
            return Problem::Options;
        if (available(single) < (single ? 40 : 104) * GiB)
            return Problem::TooSmall;
        if (single)
            return Problem::None;
        if (root < 40 * GiB)
            return Problem::Fedora;
        if (android() < 64 * GiB)
            return Problem::Android;
        // Mirror the direct Fastboot ZIP guard in libuke/multiboot.cpp.
        const Amount bytes = android() * MiB;
        if (bytes == 0x73d7700000ULL || bytes == 0x37d7700000ULL || bytes == 0x1a767fb000ULL)
            return Problem::StockCollision;
        return Problem::None;
    }
};
constexpr bool checkSizes() {
    Sizes s;
    if (s.review(false) != Problem::NoPool || s.review(true) != Problem::NoPool)
        return false;
    s.pool = 104 * GiB + 4;
    s.root = 40 * GiB;
    if (s.review(false) != Problem::None || s.android() != 64 * GiB || s.fedora(true) != s.pool)
        return false;
    --s.pool;
    if (s.review(false) != Problem::TooSmall)
        return false;
    s.pool = 463 * GiB;
    s.root = 128 * GiB;
    s.rescue = 2 * GiB;
    s.esp = GiB;
    s.boot = 2 * GiB;
    s.swap = 8 * GiB;
    if (s.fedora(true) != 450 * GiB || s.android() != 322 * GiB - 4 ||
        s.extras(false) != 13 * GiB + 4)
        return false;
    s.esp = 4097;
    if (s.review(false) != Problem::Options)
        return false;
    s.rootOnly();
    if (s.extras(true) != 8 * GiB || s.full)
        return false;
    s.root = s.available(false) - 0x37d7700000ULL / MiB;
    return s.review(false) == Problem::StockCollision && s.setShare(5000) &&
           s.android() == s.root && parseSize("1.3", Unit::GiB) == 1332 &&
           parseSize("1.3", Unit::GiB, true) == 1331 && parseSize("1", Unit::GB) == 954 &&
           !parseSize("-4", Unit::MiB) && !parseSize("900000000000000", Unit::GB) &&
           !parseSize("0.511999", Unit::GB, false, bootMinBytes) &&
           parseSize("0.512", Unit::GB, false, bootMinBytes) == bootMinMiB;
}
static_assert(checkSizes());
} // namespace grafit
#include "grafit_disk.hpp"
