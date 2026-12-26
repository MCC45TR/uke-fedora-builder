// SPDX-License-Identifier: MIT
// Host-side checks for compiled catalogs and mixed-direction counters.
#include "../i18n.hpp"
#include <cassert>
#include <cstdio>

int main() {
    using namespace i18n;
    constexpr std::string_view required[] = {
        "Language name", "Files", "Connections", "Backup", "System health",
        "Diagnostics", "Repair", "System and disk", "Settings",
        "Folders and permissions", "USB, Wi-Fi and SSH", "USB and snapshots",
        "Battery, thermals and storage", "Boot and error logs", "Fedora, disk and terminal",
        "Installation and partitioning", "Display, security and input",
        "Lock", "Boot", "Restart", "Terminal", "Unlock", "Back", "Cancel", "Language",
        "Password", "Done"
    };
    unsigned rtlCount = 0;
    for (const auto &l : locales) {
        for (auto id : required) {
            auto value = l.lookup(id);
            // Even when the word is identical it must be present in the MO.
            assert(!value.empty() && value.data() != id.data());
        }
        if (!rtl(l.code)) continue;
        ++rtlCount;
        auto slot = std::string(l.lookup("Slot ")) + "A";
        auto capacity = "12 / 128" + std::string(l.lookup(" GB free"));
        auto a = metricLabel(slot);
        auto b = metricLabel(capacity);
        assert(a.label && a.metricFirst && a.metric == "A");
        assert(b.label && !b.metricFirst && b.metric == "12 / 128");
        assert(!metricLabel("12/foo " + std::string(l.lookup("Files"))).label);
        assert(!metricLabel(std::string(l.lookup("Slot ")) + "\u202eA").label);
    }
    assert(rtlCount == 4);
    auto ja = find("ja");
    assert(ja && !rtl(ja->code));
    auto slot = std::string(ja->lookup("Slot ")) + "B";
    auto pair = metricLabel(slot);
    assert(pair.label && !pair.metricFirst && pair.metric == "B");
    std::printf("PASS %zu languages, %zu required messages, %u RTL locales\n",
                std::size(locales), std::size(required), rtlCount);
}
