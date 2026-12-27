// SPDX-License-Identifier: MIT
#pragma once
#include <string_view>

namespace i18n {
// Locale identifiers use the scripts represented by the shipped catalogs.
// The ku catalog, for example, is in Latin script.
constexpr bool rtl(std::string_view code) {
    return code == "ar" || code == "fa" || code == "he" || code == "ug";
}
} // namespace i18n

namespace i18n {
// Keep joining scripts together. Han, kana and Hangul can wrap without spaces.
inline bool ideograph(unsigned c) {
    return (c>=0x3000 && c<0xa000) || (c>=0xac00 && c<=0xd7af) ||
           (c>=0xf900 && c<=0xfaff) || (c>=0xff01 && c<=0xff60);
}
inline bool shaped(unsigned c) {
    return (c>=0x530 && c<0x1e00) || c>=0x3000;
}
} // namespace i18n
