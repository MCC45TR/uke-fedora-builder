// SPDX-License-Identifier: MIT
#pragma once
#include <algorithm>
#include <cstdint>
#include <span>
#include <string>
#include <string_view>
#include "i18n_direction.hpp"

namespace i18n {
// Catalogs are part of the signed executable. Never open locale-dependent paths
// or change libc's locale while handling disk, file or authentication commands.
struct Locale {
    std::string_view code;
    std::span<const unsigned char> mo;

    std::string_view lookup(std::string_view key) const {
        auto word = [&](size_t i) -> uint32_t {
            if (i > mo.size() || mo.size() - i < 4) return 0;
            return mo[i] | (mo[i+1] << 8) | (mo[i+2] << 16) | (uint32_t(mo[i+3]) << 24);
        };
        const size_t count = word(8);
        if (key.empty() || word(0) != 0x950412de || word(4) || count > mo.size()/16) return key;
        auto entry = [&](size_t table, size_t n) -> std::string_view {
            size_t index = word(table) + 8*n, size = word(index), start = word(index+4);
            if (start >= mo.size() || size >= mo.size()-start || mo[start+size]) return {};
            return {reinterpret_cast<const char *>(mo.data()+start), size};
        };
        size_t begin = 0, end = count;
        while (begin < end) {
            size_t mid = (begin+end)/2;
            auto id = entry(12,mid);
            if (id == key) {
                auto value = entry(16,mid);
                return value.empty() ? key : value;
            }
            if (id < key) begin = mid+1;
            else end = mid;
        }
        return key;
    }
};
struct Glyph { unsigned offset; uint8_t width, height; };
struct Mask {
    const char *text;
    unsigned width, height, offset, size;
    bool rightToLeft = false;
};
#include "i18n_data.hpp"

constexpr const Locale *find(std::string_view code) {
    for (const auto &l : locales) if (l.code == code) return &l;
    return nullptr;
}
inline const Mask *mask(std::string_view text) {
    auto last = std::end(masks);
    auto it = std::lower_bound(std::begin(masks), last, text,
                               [](auto &m, auto s) { return std::string_view(m.text) < s; });
    return it != last && it->text == text ? it : nullptr;
}
// Match Fedora's language[_territory][.encoding][@modifier] before using
// the language alone. User preferences, in contrast, require an exact code.
inline const Locale *installed(std::string code) {
    auto pos = code.find('.');
    if (pos != code.npos) code.erase(pos, code.find('@',pos)-pos);
    if (auto *l = find(code)) return l;
    auto language = code.substr(0,code.find_first_of("_@"));
    if (auto at = code.find('@'); at != code.npos)
        if (auto *l = find(language+code.substr(at))) return l;
    if (language == "zh")
        return find(code == "zh_HK" || code == "zh_MO" ? "zh_TW" : "zh_CN");
    return find(language);
}

// Only split known phrases with a bounded ASCII measurement or slot. Never
// interpret a file path, a command or bidi control characters as a metric.
struct MetricLabel {
    const Mask *label = nullptr;
    std::string_view metric{};
    bool metricFirst = false;
};
inline MetricLabel metricLabel(std::string_view s) {
    if (s.empty() || s.size() > 384) return {};
    auto metric = [](std::string_view v) {
        if (v == "A" || v == "B") return true;
        if (v.empty() || v.size() > 40 || v.front() < '0' || v.front() > '9') return false;
        auto split = v.find(" / ");
        if (split != v.npos) {
            if (v.substr(0, split).find_first_not_of("0123456789") != v.npos) return false;
            v.remove_prefix(split + 3);
            if (v.empty() || v.front() < '0' || v.front() > '9') return false;
        }
        return v.find_first_not_of("0123456789.,: %+-dhmsKMGTiB") == v.npos;
    };
    auto phrase = [](std::string_view label, std::string_view value, bool first) {
        const auto *m = mask(label);
        if (!m) return MetricLabel{};
        return MetricLabel{m, value, first != m->rightToLeft};
    };
    if (s.front() >= '0' && s.front() <= '9') {
        for (auto pos = s.find(' '); pos < 41; pos = s.find(' ', pos + 1)) {
            auto before = s.substr(0, pos);
            if (!metric(before)) continue;
            auto end = phrase(s.substr(pos), before, true);
            if (!end.label) end = phrase(s.substr(pos + 1), before, true);
            if (end.label) return end;
        }
    }
    auto pos = s.rfind(' ');
    if (pos == s.npos || !metric(s.substr(pos + 1))) return {};
    auto start = phrase(s.substr(0, pos + 1), s.substr(pos + 1), false);
    if (!start.label) start = phrase(s.substr(0, pos), s.substr(pos + 1), false);
    return start;
}
} // namespace i18n
