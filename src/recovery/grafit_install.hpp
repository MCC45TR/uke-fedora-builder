// SPDX-License-Identifier: MIT
#pragma once
// Display-only Uke inventory. No device nodes, writes, mounts or external tools.
// This cannot establish GPT provenance or authorize a partition operation.
#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <cstdint>
#include <cstdlib>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/openat2.h>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <vector>

namespace grafit {
enum class InstallKind { Unknown, AndroidLayout, LinuxOnly, LinuxCustom, Mixed, LinuxAB };

struct PhysicalPartition {
    std::string lun, device, name;
    uint64_t start{}, size{};
    std::string dev;
    unsigned lunNumber{};
};
struct Installation {
    InstallKind kind = InstallKind::Unknown;
    bool valid{}, verified{}, fedora{}, stockSize{}, bootAB{}, recoveryAB{}, advanced{};
    std::string lun, root;
    uint64_t capacity{}, pool{}, linuxBytes{};
    std::vector<PhysicalPartition> partitions;
    uint64_t bytes(std::string_view name) const {
        uint64_t found = 0;
        for (const auto &p : partitions) {
            if (p.name != name)
                continue;
            if (found)
                return 0;
            found = p.size;
        }
        return found;
    }
    std::string label(bool tr) const {
        switch (kind) {
        case InstallKind::LinuxOnly:
            return "LinuxOnly";
        case InstallKind::LinuxCustom:
            return tr ? "LinuxOnly · Özel" : "LinuxOnly · Custom";
        case InstallKind::Mixed:
            return "Linux + Android";
        case InstallKind::LinuxAB:
            return "LinuxOnlyAB";
        case InstallKind::AndroidLayout:
            return tr ? "Android bölüm düzeni" : "Android layout";
        default:
            return tr ? "Bilinmiyor" : "Unknown";
        }
    }
};

namespace install_detail {
using std::string;
using std::string_view;
using std::to_string;
constexpr uint64_t mib = 1024 * 1024;
constexpr uint64_t gib = mib * 1024;
inline string canonical(const string &path) {
    char buf[PATH_MAX];
    return realpath(path.c_str(), buf) ? buf : "";
}
inline string read(const string &path, size_t limit = 4096, bool installed = false) {
    constexpr int flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY;
    open_how how{flags, 0, RESOLVE_NO_SYMLINKS};
    int fd = installed ? int(syscall(SYS_openat2, AT_FDCWD, path.c_str(), &how, sizeof(how)))
                       : open(path.c_str(), flags);
    if (fd < 0)
        return {};
    struct stat st{};
    string result;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && (!installed || !(st.st_mode & 0022))) {
        char buffer[4096];
        while (result.size() <= limit) {
            auto n = ::read(fd, buffer, sizeof(buffer));
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0)
                result.clear();
            if (n <= 0)
                break;
            result.append(buffer, size_t(n));
        }
    }
    close(fd);
    if (result.size() > limit)
        return {};
    if (result.ends_with('\n'))
        result.pop_back();
    return result;
}

inline string_view take(string_view &s, char sep) {
    auto pos = s.find(sep);
    auto v = s.substr(0, pos);
    s = pos == s.npos ? string_view{} : s.substr(pos + 1);
    return v;
}
inline bool board(const string &base) {
    const auto data = read(base + "/proc/device-tree/compatible");
    string_view tokens = data;
    bool soc = false, uke = false;
    while (!tokens.empty()) {
        auto value = take(tokens, '\0');
        soc |= value == "qcom,sm7675";
        uke |= value == "xiaomi,uke";
    }
    return soc && uke;
}
inline std::optional<uint64_t> number(string_view value) {
    if (value.empty() || (value.size() > 1 && value.front() == '0'))
        return {};
    uint64_t result{};
    auto end = value.data() + value.size();
    auto [ptr, status] = std::from_chars(value.data(), end, result);
    if (ptr != end || status != std::errc{})
        return {};
    return result;
}
inline uint64_t extent(const string &path) {
    uint64_t sectors = number(read(path)).value_or(0);
    if (sectors % 8 || sectors > (1ULL << 32))
        return 0;
    return sectors * 512;
}
inline string field(string_view data, string_view key) {
    std::optional<string> found;
    while (!data.empty()) {
        auto line = take(data, '\n');
        if (take(line, '=') != key)
            continue;
        if (found)
            return {};
        found = line;
    }
    return found.value_or("");
}

struct Disk {
    string path;
    uint64_t capacity;
    unsigned index;
};
inline bool collect(const string &base, Installation &result, std::map<string, Disk> &disks) {
    const auto sys = base + "/sys";
    const auto controller = sys + "/devices/platform/soc/1d84000.ufshc";
    if (canonical(controller + "/driver") != sys + "/bus/platform/drivers/ufshcd-qcom")
        return false;
    const auto blocks = sys + "/class/block/";
    DIR *entries = opendir(blocks.c_str());
    if (!entries)
        return false;
    std::map<string, string> nodes;
    bool complete = false;
    for (unsigned count = 0; count < 2048; ++count) {
        errno = 0;
        auto entry = readdir(entries);
        if (!entry) {
            complete = !errno;
            break;
        }
        string name = entry->d_name;
        if (!name.starts_with("sd"))
            continue;
        const auto path = canonical(blocks + name);
        if (path.empty())
            break;
        if (path.starts_with(controller + "/"))
            nodes.emplace(name, path);
    }
    closedir(entries);
    if (!complete || nodes.empty() || nodes.size() > 512)
        return false;
    std::set<string> devices;
    std::set<unsigned> luns;
    for (auto &[name, path] : nodes) {
        if (name.size() < 3 || name[2] < 'a' || name[2] > 'z')
            return false;
        const auto lun = name.substr(0, 3);
        const auto dev = read(path + "/dev");
        string_view ids = dev;
        auto majorPart = take(ids, ':');
        if (number(majorPart).value_or(4096) >= 4096 || number(ids).value_or(1048576) >= 1048576 ||
            !devices.insert(dev).second || canonical(sys + "/dev/block/" + dev) != path)
            return false;
        const auto size = extent(path + "/size");
        if (!size)
            return false;
        if (name == lun) {
            if (!path.ends_with("/block/" + lun) ||
                read(path + "/queue/logical_block_size") != "4096")
                return false;
            auto prefix = path.substr(0, path.size() - lun.size() - 7);
            auto colon = prefix.rfind(':');
            if (colon == string::npos)
                return false;
            auto index = number(string_view(prefix).substr(colon + 1)).value_or(256);
            if (index > 255 || !luns.insert(unsigned(index)).second)
                return false;
            disks.emplace(lun, Disk{path, size, unsigned(index)});
            continue;
        }
        auto parent = disks.find(lun);
        if (parent == disks.end() || path != parent->second.path + "/" + name)
            return false;
        auto index = read(path + "/partition");
        auto start = extent(path + "/start");
        auto info = read(path + "/uevent");
        auto role = field(info, "PARTNAME");
        if (!number(index).value_or(0) || name != lun + index || field(info, "PARTN") != index ||
            field(info, "DEVNAME") != name || field(info, "DEVTYPE") != "partition" ||
            field(info, "MAJOR") != majorPart || field(info, "MINOR") != ids || role.empty() ||
            role.size() > 36 ||
            role.find_first_not_of(
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-") !=
                string::npos ||
            !start || start >= parent->second.capacity || size > parent->second.capacity - start)
            return false;
        result.partitions.push_back({lun, name, role, start, size, dev, parent->second.index});
    }
    auto &p = result.partitions;
    std::sort(p.begin(), p.end(), [](auto &a, auto &b) {
        return a.lunNumber != b.lunNumber ? a.lunNumber < b.lunNumber : a.start < b.start;
    });
    for (size_t i = 1; i < p.size(); ++i)
        if (p[i - 1].lun == p[i].lun && p[i].start < p[i - 1].start + p[i - 1].size)
            return false;
    return !p.empty();
}

// Resolve the actual mount major:minor, never the next boot selection, the
// name of an Android slot, or the path reported by a bootloader.
inline string mounted(const string &base, bool trial, bool &hasFedora) {
    const string mount = trial ? "/" : "/system";
    const string release = base + (trial ? "" : mount) + "/usr/lib/fedora-release";
    hasFedora = read(release, 1024, true).starts_with("Fedora ");
    if (!hasFedora) {
        auto id =
            field(read(base + (trial ? "" : mount) + "/usr/lib/os-release", 8192, true), "ID");
        hasFedora = id == "fedora" || id == "\"fedora\"";
    }
    if (!hasFedora)
        return {};
    const auto data = read(base + "/proc/self/mountinfo", 512 * 1024);
    string_view rows = data;
    string device;
    while (!rows.empty()) {
        auto line = take(rows, '\n');
        take(line, ' ');
        take(line, ' ');
        auto dev = take(line, ' ');
        auto subtree = take(line, ' ');
        if (take(line, ' ') != mount)
            continue;
        if (!device.empty() || subtree != "/" || line.find(" - ext4 ") == line.npos)
            return {};
        device = dev;
    }
    if (base.empty()) {
        struct stat st{};
        if (stat(mount.c_str(), &st) ||
            device != to_string(major(st.st_dev)) + ":" + to_string(minor(st.st_dev)))
            return {};
    }
    return device;
}

inline Installation probe(const string &base, bool trial) {
    Installation s;
    std::map<string, Disk> disks;
    if (!board(base) || !collect(base, s, disks))
        return {};
    static constexpr std::array<string_view, 10> roles{
        "userdata", "uke_boot_state", "fedora_rescue", "esp",    "linux_boot",
        "linux",    "linux_swap",     "windows",       "shared", "linux2"};
    using Part = const PhysicalPartition *;
    std::map<string, Part> named;
    for (const auto &part : s.partitions) {
        if (!named.emplace(part.name, &part).second) {
            if (part.name == "super" ||
                std::find(roles.begin(), roles.end(), part.name) != roles.end())
                return {};
            named[part.name] = nullptr;
        }
    }
    auto pair = [&](const string &prefix) {
        Part a = named[prefix + "_a"], b = named[prefix + "_b"];
        return a && b && a->lun == b->lun && a->size == b->size;
    };
    s.bootAB = pair("boot");
    s.recoveryAB = pair("recovery");
    s.valid = true;
    Part super = named["super"], user = named["userdata"], linuxRoot = named["linux"];
    Part state = named["uke_boot_state"];
    if (!super)
        return s;
    s.lun = super->lun;
    s.capacity = disks.at(s.lun).capacity;
    bool hasFedora = false;
    const auto dev = mounted(base, trial, hasFedora);
    for (const auto &p : s.partitions) {
        if (p.dev != dev)
            continue;
        s.root = p.name;
        s.fedora = true;
        break;
    }
    if ((!user && !linuxRoot) || (user && user->lun != s.lun) ||
        (linuxRoot && linuxRoot->lun != s.lun))
        return s;
    s.linuxBytes = linuxRoot ? linuxRoot->size : s.root == "userdata" ? user->size : 0;
    // These are the only three stock userdata sizes admitted by the Uke
    // Fastboot size guard. A matching number alone never proves a stock GPT.
    if (user)
        s.stockSize =
            user->size == 0x73d7700000 || user->size == 0x37d7700000 || user->size == 0x1a767fb000;
    uint64_t cursor = super->start + super->size;
    const uint64_t first = cursor;
    bool ordered = true, extras = false;
    for (const auto &p : s.partitions) {
        const auto role = std::find(roles.begin(), roles.end(), p.name);
        if (role == roles.end()) {
            if (p.lun == s.lun && p.start >= first && p.name != "last_parti")
                ordered = false;
            continue;
        }
        if (p.name != "userdata" && p.name != "linux")
            extras = true;
        if (role - roles.begin() >= 7)
            s.advanced = true;
        if (p.lun != s.lun || p.start != cursor)
            ordered = false;
        cursor = p.start + p.size;
    }
    // Only a continuous, accounted-for run of physical roles may be shown
    // as the current allocation. Never include super, free space, a rescue
    // image inside super, or slots on a different LUN.
    if (ordered && cursor > first)
        s.pool = cursor - first;
    if (!ordered || (hasFedora && !s.fedora))
        return s;
    if (user && !linuxRoot && !extras && !s.fedora && s.stockSize) {
        s.kind = InstallKind::AndroidLayout;
    } else if (user && !linuxRoot && s.root == "userdata" && !state && !named["windows"]) {
        s.kind = s.stockSize && !extras ? InstallKind::LinuxOnly : InstallKind::LinuxCustom;
        s.verified = true;
    } else if (linuxRoot && !user && !state && s.root == "linux" && !named["windows"]) {
        s.kind = InstallKind::LinuxCustom;
        s.verified = true;
    } else if (linuxRoot && user && s.root == "linux" && !s.stockSize &&
               (!state || state->size == 4 * mib)) {
        s.kind = InstallKind::Mixed;
        s.verified = state != nullptr;
    }
    // LinuxOnlyAB would require independently identified Fedora roots.
    // Stock boot_a/boot_b and dynamic system_a/system_b cannot prove it.
    return s;
}
} // namespace install_detail

inline Installation installation(bool trial) { return install_detail::probe("", trial); }
} // namespace grafit
