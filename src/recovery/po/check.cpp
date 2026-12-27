// SPDX-License-Identifier: MIT
// Host-side checks for compiled catalogs and mixed-direction counters.
#include "../i18n.hpp"
#include <cassert>
#include <cstdio>
#include <vector>

// Compare every catalog with the complete English MO, including identical
// words. A successful fallback to the caller's string is not a translation.
static uint32_t word(const i18n::Locale &l, size_t index) {
    assert(index+4 <= l.mo.size());
    return l.mo[index] | (l.mo[index+1]<<8) | (l.mo[index+2]<<16) |
           (uint32_t(l.mo[index+3])<<24);
}
int main() {
    using namespace i18n;
    auto &en = *find("en");
    std::vector<std::string_view> required;
    for (unsigned i=1; i<word(en,8); ++i) {
        auto offset=word(en,12)+8*i;
        auto size=word(en,offset), start=word(en,offset+4);
        assert(size && start+size<en.mo.size());
        required.emplace_back(reinterpret_cast<const char *>(en.mo.data()+start),size);
    }
    assert(std::size(locales)==99 && required.size()>=1184);
    unsigned rtlCount = 0;
    for (const auto &l : locales) {
        assert(word(l,8)==required.size()+1);
        for (auto id : required) {
            auto value = l.lookup(id);
            // Even when the word is identical it must be present in the MO.
            assert(!value.empty() && value.data() != id.data());
            assert(value.find_first_not_of(' ')==id.find_first_not_of(' '));
            assert(value.size()-value.find_last_not_of(' ')==id.size()-id.find_last_not_of(' '));
            for (auto literal : {"ERASE USERDATA","WRITE","adb sideload file.zip","ssh-key",
                                 "known_hosts","id_ed25519","/uke-linux/","-unstable"})
                if (id.find(literal)!=id.npos) assert(value.find(literal)!=value.npos);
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
