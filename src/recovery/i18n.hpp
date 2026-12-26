// SPDX-License-Identifier: MIT
#pragma once
#include <algorithm>
#include <cstdint>
#include <span>
#include <string>
#include <string_view>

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
struct Mask {
    std::string_view text;
    unsigned width, height, offset, size;
};
#include "i18n_data.hpp"

constexpr const Locale *find(std::string_view code) {
    for (const auto &l : locales) if (l.code == code) return &l;
    return nullptr;
}
inline const Mask *mask(std::string_view text) {
    auto last = std::end(masks);
    auto it = std::lower_bound(std::begin(masks), last, text,
                               [](auto &m, auto s) { return m.text < s; });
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
} // namespace i18n
