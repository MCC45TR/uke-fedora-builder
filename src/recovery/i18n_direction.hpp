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
