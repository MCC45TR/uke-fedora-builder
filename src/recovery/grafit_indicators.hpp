// SPDX-License-Identifier: MIT
#pragma once
#include "grafit_health.hpp"
#include <cstring>
#include <ifaddrs.h>
#include <linux/genetlink.h>
#include <linux/nl80211.h>
#include <sys/socket.h>

namespace grafit {
struct Indicators {
    int memory = -1, peakMHz = -1, accessory = -1, generation = 0, dbm = 0;
    bool highClock = false, wlan = false, wifiBlocked = false, wifiUp = false, address = false;
    bool bluetooth = false, btBlocked = false, pairedLink = false;
    int usbOnline = -1;
    bool operator==(const Indicators &) const = default;
};
namespace indicators {
using namespace health_detail;
template <class Visit> inline void entries(const string &base, Visit visit) {
    auto *d = opendir(base.c_str());
    if (!d)
        return;
    for (int i = 0; i < 128; ++i) {
        auto e = readdir(d);
        if (!e)
            break;
        if (e->d_name[0] != '.')
            visit(string(e->d_name));
    }
    closedir(d);
}
inline int memoryUsage(string_view data) {
    long long total = -1, available = -1;
    while (!data.empty()) {
        auto row = take(data, '\n');
        auto key = take(row, ':');
        if (key != "MemTotal" && key != "MemAvailable")
            continue;
        auto pos = row.find_first_not_of(" \t");
        if (pos == row.npos || !row.ends_with(" kB"))
            continue;
        row.remove_prefix(pos);
        auto kb = number<long long>(take(row, ' ')).value_or(-1);
        if (key == "MemTotal")
            total = kb;
        else
            available = kb;
    }
    if (total <= 0 || available < 0 || available > total || total > (1LL << 50))
        return -1;
    return int(100 * (total - available) / total);
}
// Only look at negotiated rate records. A frequency band or an AP's
// advertised capabilities alone cannot identify the current Wi-Fi generation.
template <class Visit> inline void attributes(string_view bytes, Visit visit) {
    while (bytes.size() >= sizeof(nlattr)) {
        nlattr h{};
        memcpy(&h, bytes.data(), sizeof h);
        if (h.nla_len < sizeof h || h.nla_len > bytes.size())
            return;
        visit(h.nla_type & NLA_TYPE_MASK, bytes.substr(sizeof h, h.nla_len - sizeof h));
        size_t step = NLA_ALIGN(h.nla_len);
        if (step > bytes.size())
            return;
        bytes.remove_prefix(step);
    }
}
inline void stationInfo(Indicators &s, string_view bytes) {
    attributes(bytes, [&](int id, string_view data) {
        if (id == NL80211_STA_INFO_SIGNAL && data.size() == 1 && int8_t(data[0]) < 0)
            s.dbm = int8_t(data[0]);
        if (id != NL80211_STA_INFO_TX_BITRATE && id != NL80211_STA_INFO_RX_BITRATE)
            return;
        attributes(data, [&](int type, string_view v) {
            if (v.size() != 1)
                return;
            int gen = type == NL80211_RATE_INFO_EHT_MCS   ? 7
                      : type == NL80211_RATE_INFO_HE_MCS  ? 6
                      : type == NL80211_RATE_INFO_VHT_MCS ? 5
                      : type == NL80211_RATE_INFO_MCS     ? 4
                                                          : 0;
            s.generation = std::max(s.generation, gen);
        });
    });
}
inline void linkRate(Indicators &s, int index) {
    if (index <= 0)
        return;
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_GENERIC);
    if (fd < 0)
        return;
    // Local kernel only, one bounded response per request. No scan or association.
    uint16_t family = 0;
    auto query = [&](uint16_t kind, uint8_t cmd, uint16_t field, const void *value, size_t len) {
        struct Request {
            nlmsghdr h;
            genlmsghdr g;
            nlattr attr;
            char data[16];
        } req{};
        bool dump = kind != GENL_ID_CTRL;
        req.h.nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN + NLA_ALIGN(sizeof(nlattr) + len));
        req.h.nlmsg_type = kind;
        req.h.nlmsg_flags = NLM_F_REQUEST | (dump ? NLM_F_DUMP : 0);
        req.h.nlmsg_seq = dump ? 2 : 1;
        req.g.cmd = cmd;
        req.g.version = 1;
        req.attr.nla_type = field;
        req.attr.nla_len = sizeof(nlattr) + len;
        if (len > sizeof req.data)
            return;
        memcpy(req.data, value, len);
        sockaddr_nl peer{};
        peer.nl_family = AF_NETLINK;
        if (sendto(fd, &req, req.h.nlmsg_len, 0, reinterpret_cast<sockaddr *>(&peer), sizeof peer) <
            0)
            return;
        pollfd item{fd, POLLIN, 0};
        if (poll(&item, 1, 4) != 1)
            return;
        char buffer[8192];
        socklen_t size = sizeof peer;
        auto n = recvfrom(fd, buffer, sizeof buffer, MSG_TRUNC, reinterpret_cast<sockaddr *>(&peer),
                          &size);
        if (n < ssize_t(NLMSG_HDRLEN + GENL_HDRLEN) || n > ssize_t(sizeof buffer) || peer.nl_pid)
            return;
        nlmsghdr response{};
        memcpy(&response, buffer, sizeof response);
        size_t offset = NLMSG_HDRLEN + GENL_HDRLEN;
        if (response.nlmsg_type != kind || response.nlmsg_seq != req.h.nlmsg_seq ||
            response.nlmsg_len < offset || response.nlmsg_len > size_t(n))
            return;
        attributes(string_view(buffer + offset, response.nlmsg_len - offset),
                   [&](int id, string_view data) {
                       if (!dump && id == CTRL_ATTR_FAMILY_ID && data.size() == sizeof family)
                           memcpy(&family, data.data(), sizeof family);
                       if (dump && id == NL80211_ATTR_STA_INFO)
                           stationInfo(s, data);
                   });
    };
    query(GENL_ID_CTRL, CTRL_CMD_GETFAMILY, CTRL_ATTR_FAMILY_NAME, "nl80211", sizeof "nl80211");
    if (family > GENL_ID_CTRL)
        query(family, NL80211_CMD_GET_STATION, NL80211_ATTR_IFINDEX, &index, sizeof index);
    close(fd);
}
inline Indicators sample(const string &root = "") {
    Indicators s;
    s.memory = memoryUsage(readFile(root + "/proc/meminfo", 8192));
    string policy = root + "/sys/devices/system/cpu/cpufreq/";
    entries(policy, [&](const string &name) {
        if (!name.starts_with("policy"))
            return;
        auto path = policy + name + "/";
        auto cur = number(readFile(path + "scaling_cur_freq")).value_or(0);
        auto peak = number(readFile(path + "cpuinfo_max_freq")).value_or(0);
        if (cur > 0)
            s.peakMHz = std::max(s.peakMHz, cur / 1000);
        if (cur > 0 && peak > 0 && 10LL * cur >= 9LL * peak)
            s.highClock = true;
    });
    const string sys = root + "/sys/class/";
    entries(sys + "rfkill", [&](const string &name) {
        auto dir = sys + "rfkill/" + name + "/";
        auto type = readFile(dir + "type");
        bool disabled = readFile(dir + "hard") == "1" || readFile(dir + "soft") == "1";
        if (type == "bluetooth") {
            s.bluetooth = true;
            s.btBlocked |= disabled;
        }
        if (type == "wlan") {
            s.wlan = true;
            s.wifiBlocked |= disabled;
        }
    });
    entries(sys + "net", [&](const string &name) {
        const auto dir = sys + "net/" + name + "/";
        if (s.wifiUp ||
            (access((dir + "phy80211").c_str(), F_OK) && access((dir + "wireless").c_str(), F_OK)))
            return;
        s.wlan = true;
        if (readFile(dir + "carrier") != "1" || readFile(dir + "operstate") == "down")
            return;
        s.wifiUp = true;
        if (!root.empty())
            return;
        linkRate(s, number(readFile(dir + "ifindex")).value_or(0));
        ifaddrs *addresses = nullptr;
        if (getifaddrs(&addresses) == 0) {
            for (auto a = addresses; a; a = a->ifa_next)
                if (a->ifa_addr && a->ifa_addr->sa_family == AF_INET && name == a->ifa_name)
                    s.address = true;
            freeifaddrs(addresses);
        }
    });
    entries(sys + "bluetooth", [&](const string &name) {
        if (!name.starts_with("hci"))
            return;
        s.bluetooth = true;
        if (name.find(':') != string::npos)
            s.pairedLink = true;
        else
            entries(sys + "bluetooth/" + name, [&](const string &child) {
                if (child.starts_with(name + ":"))
                    s.pairedLink = true;
            });
    });
    entries(sys + "power_supply", [&](const string &name) {
        auto dir = sys + "power_supply/" + name + "/";
        if (name == "usb" || name == "qcom-battmgr-usb") {
            auto online = readFile(dir + "online");
            if (online == "1")
                s.usbOnline = 1;
            else if (online == "0" && s.usbOnline < 0)
                s.usbOnline = 0;
            return;
        }
        if (readFile(dir + "scope") != "Device" || readFile(dir + "present") == "0")
            return;
        char dest[1024];
        auto len = readlink((dir + "device").c_str(), dest, sizeof dest);
        auto uevent = readFile(dir + "device/uevent", 4096);
        if (uevent.find("HID_ID=0005:") == string::npos &&
            (len < 1 || string_view(dest, size_t(len)).find("/bluetooth/hci") == string_view::npos))
            return;
        auto level = number(readFile(dir + "capacity")).value_or(-1);
        if (level >= 0 && level <= 100 && (s.accessory < 0 || level < s.accessory))
            s.accessory = level;
    });
    return s;
}
} // namespace indicators
} // namespace grafit
