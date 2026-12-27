// SPDX-License-Identifier: MIT
#pragma once
// Uke's Senemos offline installation profile, abc4802f6db3465ca97e9135f6c0ebee078a03af.
// boot/image/{offline,provision} and the GPT GUID parser from boot-selector/state.hpp.
// Keep the packet constraints and durability order in sync with the PC installer.
#include <linux/loop.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/file.h>
#include <cctype>
#include <string>
#include <string_view>

namespace uke::offline {
enum class BootMode { normal, charger, invalid };
inline bool space(char c) { return std::isspace(static_cast<unsigned char>(c)); }
inline std::string_view trim(std::string_view s) {
    while (!s.empty() && space(s.front()))
        s.remove_prefix(1);
    while (!s.empty() && space(s.back()))
        s.remove_suffix(1);
    return s;
}
struct BootSignal {
    std::string value;
    bool invalid = false;
    void add(std::string_view v) {
        if (v.empty() || v.size() > 32) {
            invalid = true;
            return;
        }
        for (char c : v)
            if (!(std::isalnum(static_cast<unsigned char>(c)) || c == '_' || c == '-'))
                invalid = true;
        if (!value.empty() && value != v)
            invalid = true;
        value = std::string(v);
    }
    void command_line(std::string_view s) {
        if (s.size() > 16384) {
            invalid = true;
            return;
        }
        constexpr std::string_view key = "androidboot.mode=";
        while (!s.empty()) {
            s = trim(s);
            if (s.empty())
                break;
            const auto end = s.find_first_of(" \t\r\n\0", 0, 5);
            const auto token = s.substr(0, end);
            if (token == "--")
                break;
            if (token.substr(0, key.size()) == key)
                add(token.substr(key.size()));
            if (end == std::string_view::npos)
                break;
            s.remove_prefix(end + 1);
        }
    }
    void bootconfig(std::string_view s) {
        if (s.size() > 65536) {
            invalid = true;
            return;
        }
        while (!s.empty()) {
            const auto end = s.find('\n');
            auto line = trim(s.substr(0, end));
            const auto eq = line.find('=');
            if (eq != std::string_view::npos && trim(line.substr(0, eq)) == "androidboot.mode") {
                auto v = trim(line.substr(eq + 1));
                if (v.size() >= 2 && v.front() == '"' && v.back() == '"') {
                    v.remove_prefix(1);
                    v.remove_suffix(1);
                }
                add(v);
            }
            if (end == std::string_view::npos)
                break;
            s.remove_prefix(end + 1);
        }
    }
    BootMode mode() const {
        return invalid              ? BootMode::invalid
               : value == "charger" ? BootMode::charger
                                    : BootMode::normal;
    }
};
inline bool compatible(std::string_view bytes) {
    bool board = false, soc = false;
    while (!bytes.empty()) {
        const auto end = bytes.find('\0');
        const auto value = bytes.substr(0, end);
        board |= value == "xiaomi,uke";
        soc |= value == "qcom,sm7675";
        if (end == std::string_view::npos)
            break;
        bytes.remove_prefix(end + 1);
    }
    return board && soc;
}
} // namespace uke::offline
#include <fstream>
#include <stdexcept>

namespace uke::offline {
inline std::string read(const std::string &path, std::size_t limit = 65536) {
    std::ifstream stream(path, std::ios::binary);
    if (!stream)
        return {};
    std::string result;
    char c;
    while (stream.get(c)) {
        if (result.size() == limit)
            throw std::runtime_error("input_size_limit");
        result += c;
    }
    return result;
}
inline BootMode boot_mode(const std::string &root = "") {
    if (!compatible(read(root + "/sys/firmware/devicetree/base/compatible")))
        return BootMode::normal;
    BootSignal signal;
    signal.command_line(read(root + "/proc/cmdline"));
    signal.command_line(read(root + "/sys/firmware/devicetree/base/chosen/bootargs"));
    signal.bootconfig(read(root + "/proc/bootconfig"));
    return signal.mode();
}
} // namespace uke::offline

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <openssl/sha.h>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unistd.h>
#include <vector>
#include <zlib.h>

namespace uke::provision {

using Bytes = std::vector<unsigned char>;
constexpr std::uint64_t max_disk = 512ULL * 1024 * 1024 * 1024;
constexpr std::uint64_t table_bytes = 128 * 128;

inline void require(bool condition, const char *message) {
    if (!condition)
        throw std::runtime_error(message);
}

inline Bytes read_at(int fd, std::uint64_t offset, std::size_t length) {
    Bytes bytes(length);
    std::size_t done = 0;
    while (done < length) {
        const auto result =
            pread(fd, bytes.data() + done, length - done, static_cast<off_t>(offset + done));
        if (result < 0 && errno == EINTR)
            continue;
        require(result > 0, "GPT source read was incomplete");
        done += static_cast<std::size_t>(result);
    }
    return bytes;
}

inline std::uint64_t little(const Bytes &bytes, unsigned at, unsigned count) {
    std::uint64_t value = 0;
    for (unsigned i = 0; i < count; ++i)
        value |= static_cast<std::uint64_t>(bytes.at(at + i)) << (8 * i);
    return value;
}

inline std::uint32_t checksum(const Bytes &bytes, unsigned count) {
    return static_cast<std::uint32_t>(crc32(0L, bytes.data(), count));
}

struct Header {
    std::uint64_t first, last;
    unsigned entries;
    std::uint32_t entries_crc;
};

inline Header check_header(Bytes header, std::uint64_t here, std::uint64_t other,
                           std::uint64_t table, std::uint64_t sector, std::uint64_t end) {
    const std::string_view magic(reinterpret_cast<const char *>(header.data()), 8);
    const auto size = static_cast<unsigned>(little(header, 12, 4));
    const auto crc = little(header, 16, 4);
    require(magic == "EFI PART" && little(header, 8, 4) == 0x10000 && size >= 92 &&
                size <= header.size() && little(header, 20, 4) == 0 &&
                little(header, 24, 8) == here && little(header, 32, 8) == other &&
                little(header, 72, 8) == table && little(header, 84, 4) == 128,
            "Unsupported GPT header geometry");
    std::fill_n(header.begin() + 16, 4, 0);
    require(checksum(header, size) == crc, "GPT header checksum differs");
    Header decoded{little(header, 40, 8), little(header, 48, 8),
                   static_cast<unsigned>(little(header, 80, 4)),
                   static_cast<std::uint32_t>(little(header, 88, 4))};
    require(decoded.first >= 2 + table_bytes / sector && decoded.first <= decoded.last &&
                decoded.last < end - table_bytes / sector && decoded.entries >= 32 &&
                decoded.entries <= 128 && decoded.entries % 32 == 0,
            "GPT metadata overlaps usable storage");
    return decoded;
}

struct Region {
    const char *name;
    std::uint64_t offset;
    Bytes bytes;
};

inline std::string digest(const Bytes &bytes) {
    std::array<unsigned char, SHA256_DIGEST_LENGTH> hash{};
    require(SHA256(bytes.data(), bytes.size(), hash.data()) != nullptr, "GPT digest failed");
    constexpr char digits[] = "0123456789abcdef";
    std::string output;
    for (auto byte : hash) {
        output += digits[byte >> 4];
        output += digits[byte & 15U];
    }
    return output;
}

struct Geometry {
    std::uint64_t capacity;
    unsigned sector;

    std::uint64_t end() const { return capacity / sector - 1; }
    std::uint64_t backup_table() const { return end() - table_bytes / sector; }
    std::size_t snapshot_size() const { return 3 * sector + 2 * table_bytes; }
};

inline Geometry geometry(std::uint64_t capacity, unsigned sector) {
    require((sector == 512 || sector == 4096) && capacity <= max_disk && capacity % sector == 0 &&
                capacity / sector >= 128,
            "Invalid GPT source capacity");
    return {capacity, sector};
}

using Snapshot = std::array<Region, 5>;

inline Snapshot empty_snapshot(Geometry disk) {
    return {{{"protective_mbr", 0, Bytes(disk.sector)},
             {"primary_header", disk.sector, Bytes(disk.sector)},
             {"primary_table", 2 * disk.sector, Bytes(table_bytes)},
             {"backup_table", disk.backup_table() * disk.sector, Bytes(table_bytes)},
             {"backup_header", disk.end() * disk.sector, Bytes(disk.sector)}}};
}

inline Snapshot read_snapshot(int fd, Geometry disk) {
    auto snapshot = empty_snapshot(disk);
    for (auto &region : snapshot)
        region.bytes = read_at(fd, region.offset, region.bytes.size());
    return snapshot;
}

inline Header check_snapshot(const Snapshot &ranges, Geometry disk) {
    const auto &mbr = ranges[0].bytes;
    const auto &primary = ranges[1].bytes;
    const auto &main_entries = ranges[2].bytes;
    const auto &backup_entries = ranges[3].bytes;
    const auto &backup = ranges[4].bytes;
    require(mbr[510] == 0x55 && mbr[511] == 0xaa, "Protective MBR signature differs");
    const auto a = check_header(primary, 1, disk.end(), 2, disk.sector, disk.end());
    const auto b =
        check_header(backup, disk.end(), 1, disk.backup_table(), disk.sector, disk.end());
    require(a.first == b.first && a.last == b.last && a.entries == b.entries &&
                a.entries_crc == b.entries_crc &&
                std::equal(primary.begin() + 56, primary.begin() + 72, backup.begin() + 56),
            "The two GPT headers disagree");
    const unsigned entries_bytes = a.entries * 128;
    require(checksum(main_entries, entries_bytes) == a.entries_crc &&
                checksum(backup_entries, entries_bytes) == b.entries_crc &&
                std::equal(main_entries.begin(), main_entries.begin() + entries_bytes,
                           backup_entries.begin()),
            "The two GPT tables disagree or are corrupt");
    return a;
}

inline bool matches_snapshot(int fd, const Snapshot &ranges) {
    return std::all_of(ranges.begin(), ranges.end(), [&](const auto &region) {
        return read_at(fd, region.offset, region.bytes.size()) == region.bytes;
    });
}

} // namespace uke::provision
namespace uke::boot_selector {
using InstallId = std::array<std::uint8_t, 16>;
using Record = std::array<std::uint8_t, 4096>;

inline unsigned hex(char digit) {
    if (digit >= '0' && digit <= '9')
        return static_cast<unsigned>(digit - '0');
    if (digit >= 'a' && digit <= 'f')
        return static_cast<unsigned>(digit - 'a' + 10);
    throw std::invalid_argument("Expected lowercase hexadecimal");
}

inline InstallId parse_id(std::string_view text) {
    if (text.size() != 36)
        throw std::invalid_argument("Expected a lowercase GPT PARTUUID");
    InstallId id{};
    unsigned cursor = 0;
    for (unsigned byte = 0; byte < id.size(); ++byte) {
        if ((byte == 4 || byte == 6 || byte == 8 || byte == 10) && text[cursor++] != '-')
            throw std::invalid_argument("Invalid GPT PARTUUID separator");
        const auto high = hex(text[cursor++]);
        id[byte] = static_cast<std::uint8_t>((high << 4) | hex(text[cursor++]));
    }
    if (id == InstallId{})
        throw std::invalid_argument("Empty GPT PARTUUID");
    return id;
}
} // namespace uke::boot_selector

#include <set>

namespace uke::provision {

constexpr std::uint64_t mib = 1024 * 1024;
constexpr std::uint64_t gib = 1024 * mib;
constexpr std::size_t entry_bytes = 128;
using Entry = std::array<unsigned char, entry_bytes>;
using Guid = std::array<unsigned char, 16>;
enum class GptAction { setup, restore, linuxOnly, restoreLinux };
inline bool restoring(GptAction a) {
    return a == GptAction::restore || a == GptAction::restoreLinux;
}
inline bool linux_only(GptAction a) {
    return a == GptAction::linuxOnly || a == GptAction::restoreLinux;
}

inline Entry entry_at(const Snapshot &snapshot, unsigned index) {
    Entry entry{};
    std::copy_n(snapshot[2].bytes.begin() + index * entry_bytes, entry.size(), entry.begin());
    return entry;
}

inline std::uint64_t entry_value(const Entry &entry, unsigned at) {
    std::uint64_t value = 0;
    for (unsigned i = 0; i < 8; ++i)
        value |= static_cast<std::uint64_t>(entry.at(at + i)) << (8 * i);
    return value;
}

inline bool has_name(const Entry &entry, std::string_view name) {
    for (unsigned i = 0; i < 36; ++i) {
        const auto expected = i < name.size() ? static_cast<unsigned char>(name[i]) : 0U;
        if (entry[56 + i * 2] != expected || entry[57 + i * 2] != 0)
            return false;
    }
    return true;
}

inline Guid gpt_type(std::string_view name) {
    auto bytes = boot_selector::parse_id(name);
    std::reverse(bytes.begin(), bytes.begin() + 4);
    std::reverse(bytes.begin() + 4, bytes.begin() + 6);
    std::reverse(bytes.begin() + 6, bytes.begin() + 8);
    return bytes;
}

struct NamedRole {
    std::string_view name;
    std::uint64_t minimum, maximum;
};

constexpr std::array<NamedRole, 7> roles{{
    {"userdata", 64 * gib, max_disk},
    {"uke_boot_state", 4 * mib, 4 * mib},
    {"fedora_rescue", mib, max_disk},
    {"esp", 512000000, 4 * gib},
    {"linux_boot", 512000000, max_disk},
    {"linux", 40 * gib, max_disk},
    {"linux_swap", gib, max_disk},
}};

inline void check_entries(const Snapshot &snapshot, const Header &header, Geometry disk) {
    std::vector<std::pair<std::uint64_t, std::uint64_t>> extents;
    std::set<Guid> identities;
    for (unsigned i = 0; i < header.entries; ++i) {
        const auto entry = entry_at(snapshot, i);
        if (entry == Entry{})
            continue;
        Guid type{}, id{};
        std::copy_n(entry.begin(), type.size(), type.begin());
        std::copy_n(entry.begin() + 16, id.size(), id.begin());
        const auto first = entry_value(entry, 32), last = entry_value(entry, 40);
        const bool oem_reservation = disk.sector == 4096 && has_name(entry, "last_parti") &&
                                     entry_value(entry, 48) == (1ULL << 60) && last == header.last;
        require((type != Guid{} || oem_reservation) && id != Guid{} &&
                    identities.insert(id).second && first >= header.first && first <= last &&
                    last <= header.last,
                "GPT contains an invalid partition entry");
        extents.emplace_back(first, last);
    }
    std::sort(extents.begin(), extents.end());
    for (std::size_t i = 1; i < extents.size(); ++i)
        require(extents[i - 1].second < extents[i].first, "GPT partition entries overlap");
}

inline void check_header_preservation(const Bytes &stock, const Bytes &split) {
    for (std::size_t i = 0; i < stock.size(); ++i) {
        const bool changed_field =
            (i >= 16 && i < 20) || (i >= 80 && i < 84) || (i >= 88 && i < 92);
        require(changed_field || stock[i] == split[i], "A protected GPT header field changed");
    }
}

inline void check_split(const Snapshot &stock, const Snapshot &split, Geometry disk, bool single) {
    const auto old_header = check_snapshot(stock, disk);
    const auto new_header = check_snapshot(split, disk);
    require(old_header.entries <= new_header.entries && stock[0].bytes == split[0].bytes,
            "The GPT entry reserve or protective MBR changed");
    for (unsigned i = old_header.entries * entry_bytes; i < new_header.entries * entry_bytes; ++i)
        require(stock[2].bytes[i] == 0 && stock[3].bytes[i] == 0, "Protected GPT padding in use");
    check_header_preservation(stock[1].bytes, split[1].bytes);
    check_header_preservation(stock[4].bytes, split[4].bytes);
    check_entries(stock, old_header, disk);
    check_entries(split, new_header, disk);

    unsigned userdata_index = old_header.entries;
    unsigned super_count = 0;
    for (unsigned i = 0; i < old_header.entries; ++i) {
        const auto old = entry_at(stock, i);
        for (unsigned j = 1; j < roles.size(); ++j)
            require(!has_name(old, roles[j].name),
                    "Original GPT already contains a managed partition");
        if (has_name(old, "userdata")) {
            require(userdata_index == old_header.entries,
                    "Original GPT has duplicate userdata entries");
            userdata_index = i;
        }
        if (has_name(old, "super"))
            ++super_count;
    }
    require(userdata_index < old_header.entries && super_count == 1,
            "Original GPT lacks a unique Android userdata or super entry");
    auto old_userdata = entry_at(stock, userdata_index);
    const auto new_userdata = entry_at(split, userdata_index);
    const auto first = entry_value(old_userdata, 32), end = entry_value(old_userdata, 40) + 1;
    const auto alignment = mib / disk.sector;
    require(first % alignment == 0 && entry_value(old_userdata, 48) == 0,
            "Original userdata is not aligned or carries protected attributes");
    if (single) {
        require(has_name(new_userdata, "linux"), "LinuxOnly must replace userdata with Fedora");
    } else {
        std::copy_n(new_userdata.begin() + 40, 8, old_userdata.begin() + 40);
        require(new_userdata == old_userdata && entry_value(new_userdata, 40) + 1 < end,
                "Android userdata identity or original start changed");
        constexpr std::array<std::uint64_t, 3> stock_userdata_sizes{0x73d7700000, 0x37d7700000,
                                                                    0x1a767fb000};
        const auto remaining = (entry_value(new_userdata, 40) + 1 - first) * disk.sector;
        require(std::find(stock_userdata_sizes.begin(), stock_userdata_sizes.end(), remaining) ==
                    stock_userdata_sizes.end(),
                "Android userdata would match a Fedora-only Fastboot size");
    }

    const auto linux_type = gpt_type("0fc63daf-8483-4772-8e79-3d69d8477de4");
    const auto esp_type = gpt_type("c12a7328-f81f-11d2-ba4b-00a0c93ec93b");
    const auto swap_type = gpt_type("0657fd6d-a4ab-43c4-84e5-0933c84b4f4f");
    std::array<Entry, roles.size()> selected{};
    if (!single)
        selected[0] = new_userdata;
    for (unsigned i = 0; i < table_bytes / entry_bytes; ++i) {
        if (!single && i == userdata_index)
            continue;
        const auto old = i == userdata_index ? Entry{} : entry_at(stock, i);
        const auto current = entry_at(split, i);
        if (i >= new_header.entries || old != Entry{}) {
            require(old == current && (i < old_header.entries || i >= new_header.entries),
                    "A protected GPT partition or reserved slot changed");
            continue;
        }
        if (current == Entry{})
            continue;
        const auto role = std::find_if(roles.begin() + 1, roles.end(), [&](const auto &field) {
            return has_name(current, field.name);
        });
        require(role != roles.end(), "Unsupported new GPT partition name");
        const auto index = static_cast<std::size_t>(role - roles.begin());
        const auto &type = role->name == "esp"          ? esp_type
                           : role->name == "linux_swap" ? swap_type
                                                        : linux_type;
        require(selected[index] == Entry{} &&
                    std::equal(type.begin(), type.end(), current.begin()) &&
                    entry_value(current, 48) == 0,
                "A new GPT partition has an invalid type, attributes or duplicate role");
        selected[index] = current;
    }

    require((selected[1] == Entry{}) == single && selected[5] != Entry{},
            "Wrong Fedora root or boot state layout");
    std::uint64_t cursor = first;
    for (std::size_t i = 0; i < roles.size(); ++i) {
        const auto &entry = selected[i];
        if (entry == Entry{})
            continue;
        const auto stop = entry_value(entry, 40) + 1;
        require(entry_value(entry, 32) == cursor && stop > cursor && stop <= end &&
                    stop % alignment == 0,
                "New partition escapes the original userdata allocation or violates its order");
        const auto size = (stop - cursor) * disk.sector;
        require(size >= roles[i].minimum && size <= roles[i].maximum,
                "New GPT partition has an invalid size");
        cursor = stop;
    }
    require(end - cursor < alignment,
            "New layout leaves unaccounted space inside the aligned userdata allocation");

    // The OEM reservation beyond the declared array must stay byte exact on both copies.
    const auto end_of_entries = static_cast<std::ptrdiff_t>(new_header.entries * entry_bytes);
    for (const unsigned side : {2U, 3U}) {
        const auto &old = stock[side].bytes;
        const auto &current = split[side].bytes;
        require(
            std::equal(old.begin() + end_of_entries, old.end(), current.begin() + end_of_entries),
            "Reserved GPT table padding changed");
    }
}

inline bool same_snapshot(const Snapshot &a, const Snapshot &b) {
    return std::equal(a.begin(), a.end(), b.begin(), [](const Region &x, const Region &y) {
        return x.offset == y.offset && x.bytes == y.bytes;
    });
}

inline void check_transition(const Snapshot &stock, const Snapshot &before, const Snapshot &target,
                             Geometry disk, GptAction action) {
    const bool setup = !restoring(action);
    require(same_snapshot(stock, setup ? before : target),
            "Transition does not use the exact original GPT");
    check_split(stock, setup ? target : before, disk, linux_only(action));
}

constexpr std::array<unsigned, 4> gpt_write_order{3U, 4U, 2U, 1U};

inline std::size_t verify_preimage(int fd, const Snapshot &before, const Snapshot &target,
                                   Geometry disk, bool resume) {
    const auto live = read_snapshot(fd, disk);
    std::size_t next = 0;
    if (resume) {
        auto checkpoint = before;
        bool recognized = same_snapshot(live, checkpoint);
        for (std::size_t i = 0; i < gpt_write_order.size(); ++i) {
            checkpoint[gpt_write_order[i]] = target[gpt_write_order[i]];
            if (same_snapshot(live, checkpoint)) {
                recognized = true;
                next = i + 1;
            }
        }
        require(recognized, "Live GPT differs from every verified checkpoint in this transaction");
    } else {
        require(same_snapshot(live, before), "Current GPT differs from the reviewed preimage");
    }
    require(matches_snapshot(fd, live), "Current GPT changed during verification");
    return next;
}

inline void commit_gpt(int fd, const Snapshot &stock, const Snapshot &before,
                       const Snapshot &target, Geometry disk, GptAction action, bool resume,
                       unsigned stop_after = 0) {
    check_transition(stock, before, target, disk, action);
    auto next = verify_preimage(fd, before, target, disk, resume);
    unsigned writes = 0;
    // Verify each durable range while the other GPT copy remains available.
    for (; next < gpt_write_order.size(); ++next) {
        const auto index = gpt_write_order[next];
        const auto &region = target[index];
        if (region.bytes == before[index].bytes)
            continue;
        std::size_t done = 0;
        while (done < region.bytes.size()) {
            const auto count = pwrite(fd, region.bytes.data() + done, region.bytes.size() - done,
                                      static_cast<off_t>(region.offset + done));
            if (count < 0 && errno == EINTR)
                continue;
            require(count > 0, "GPT write incomplete. Recapture the disk before retrying.");
            done += static_cast<std::size_t>(count);
        }
        int sync_status;
        do {
            sync_status = fdatasync(fd);
        } while (sync_status < 0 && errno == EINTR);
        require(sync_status == 0 && read_at(fd, region.offset, region.bytes.size()) == region.bytes,
                "GPT durability or readback failed. Recapture the disk before retrying.");
        require(++writes != stop_after, "Interrupted after a verified GPT write");
    }
    require(matches_snapshot(fd, target),
            "Final GPT readback differs. Recapture the disk before retrying.");
}

} // namespace uke::provision

#include <charconv>

namespace uke::provision {

constexpr std::size_t max_packet_size = 3 * (32768 + 3 * 4096) + 192;

inline std::uint64_t number(std::string_view value) {
    std::uint64_t parsed{};
    const auto result = std::from_chars(value.begin(), value.end(), parsed);
    require(result.ec == std::errc{} && result.ptr == value.end(), "Invalid transaction number");
    return parsed;
}

inline std::string_view token(std::string_view &header, char delimiter) {
    const auto next = header.find(delimiter);
    require(next != std::string_view::npos, "Missing transaction header field");
    const auto value = header.substr(0, next);
    header.remove_prefix(next + 1);
    return value;
}

inline bool valid_digest(std::string_view value) {
    return value.size() == 64 && std::all_of(value.begin(), value.end(), [](char c) {
               return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
           });
}

inline Snapshot packet_snapshot(std::string_view &contents, Geometry disk) {
    auto result = empty_snapshot(disk);
    for (auto &region : result) {
        require(contents.size() >= region.bytes.size(), "Missing GPT bytes");
        std::copy_n(contents.begin(), region.bytes.size(), region.bytes.begin());
        contents.remove_prefix(region.bytes.size());
    }
    return result;
}

struct Packet {
    Geometry disk;
    GptAction action;
    std::string unit;
    Snapshot stock, before, target;
};

inline Packet decode_packet(const Bytes &packet, std::string_view sha) {
    require(!packet.empty() && packet.size() <= max_packet_size && valid_digest(sha) &&
                digest(packet) == sha,
            "GPT transaction digest does not match approval");
    std::string_view contents(reinterpret_cast<const char *>(packet.data()), packet.size());
    require(token(contents, '\n') == "UKE-GPT-APPLY 1", "Unsupported GPT transaction version");
    const auto sector = number(token(contents, ' '));
    const auto capacity = number(token(contents, ' '));
    const auto action_name = token(contents, ' ');
    const auto unit = token(contents, '\n');
    require(unit == "-" || valid_digest(unit), "Invalid GPT unit identity");
    require(sector == 512 || sector == 4096, "Unsupported transaction sector size");
    const auto disk = geometry(capacity, static_cast<unsigned>(sector));
    require(action_name == "setup" || action_name == "restore-default" ||
                action_name == "linux-only" || action_name == "restore-linux",
            "Unexpected GPT transaction action");
    const auto action = action_name == "setup"           ? GptAction::setup
                        : action_name == "linux-only"    ? GptAction::linuxOnly
                        : action_name == "restore-linux" ? GptAction::restoreLinux
                                                         : GptAction::restore;
    require(contents.size() == 3 * disk.snapshot_size(), "Unexpected number of GPT metadata bytes");
    return {disk,
            action,
            std::string(unit),
            packet_snapshot(contents, disk),
            packet_snapshot(contents, disk),
            packet_snapshot(contents, disk)};
}
inline Packet parse_packet(const Bytes &packet, std::string_view sha, std::string_view phrase) {
    auto parsed = decode_packet(packet, sha);
    require(phrase == (restoring(parsed.action) ? "RESTORE DEFAULT" : "ERASE USERDATA"),
            "The exact destructive confirmation is required");
    return parsed;
}

} // namespace uke::provision

#include <filesystem>
#include <fcntl.h>
#include <linux/fs.h>
#include <sstream>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <termios.h>

namespace uke::provision {

namespace fs = std::filesystem;

struct File {
    explicit File(int descriptor) : fd(descriptor) {
        require(fd >= 0, "Cannot open provisioning input");
    }
    explicit File(const fs::path &path, int flags = O_RDONLY)
        : File(open(path.c_str(), flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)) {}
    ~File() { closeNow(); }
    void closeNow() {
        if (fd >= 0) {
            close(fd);
            fd = -1;
        }
    }
    File(const File &) = delete;
    File &operator=(const File &) = delete;
    int fd;
};

inline fs::path sysfs_block(dev_t device) {
    const auto number = std::to_string(major(device)) + ":" + std::to_string(minor(device));
    return fs::canonical(fs::path("/sys/dev/block") / number);
}

struct DataLun {
    fs::path parent;
    bool userdata = false, linux = false;
    void add(std::string_view label, const fs::path &lun) {
        require(label == "userdata" || label == "linux", "Unknown Uke partition");
        bool &seen = label == "userdata" ? userdata : linux;
        require(!seen && (parent.empty() || parent == lun), "Duplicate or foreign data partition");
        seen = true;
        parent = lun;
    }
};

inline fs::path userdata_lun() {
    // Uke mixed layouts contain both labels on one UFS LUN. Never select a
    // partition on USB media or infer the device from a hard-coded sd name.
    DataLun data;
    const fs::path controller("/sys/devices/platform/soc/1d84000.ufshc");
    require(fs::canonical(controller / "driver") == "/sys/bus/platform/drivers/ufshcd-qcom",
            "Unexpected UFS controller");
    for (const auto &entry : fs::directory_iterator("/sys/class/block")) {
        if (!fs::is_regular_file(entry.path() / "partition"))
            continue;
        const auto fields = offline::read((entry.path() / "uevent").string());
        for (auto part : {"userdata", "linux"}) {
            if (fields.find(std::string("\nPARTNAME=") + part + "\n") == std::string::npos)
                continue;
            auto partition = fs::canonical(entry.path());
            auto node = fs::path("/dev") / entry.path().filename();
            struct stat st{};
            require(partition.string().starts_with(controller.string() + "/") &&
                        partition.filename() == node.filename() && lstat(node.c_str(), &st) == 0 &&
                        S_ISBLK(st.st_mode) && sysfs_block(st.st_rdev) == partition,
                    "Foreign partition or mismatched block node");
            data.add(part, partition.parent_path());
        }
    }
    require(!data.parent.empty(), "No unique Uke data LUN");
    return data.parent;
}
inline std::string ufs_unit(const fs::path &parent) {
    for (const auto *name : {"wwid", "serial"}) {
        const auto value = offline::read((parent / "device" / name).string(), 512);
        const auto trimmed = offline::trim(value);
        if (trimmed.empty())
            continue;
        const auto id = std::string(name) + ":" + std::string(trimmed);
        return digest(Bytes(id.begin(), id.end()));
    }
    throw std::runtime_error("The Uke UFS has no persistent unit identity");
}

inline Geometry verify_lun(int fd, const fs::path &parent) {
    struct stat info{};
    std::uint64_t bytes{};
    unsigned sector{};
    require(fstat(fd, &info) == 0 && S_ISBLK(info.st_mode) && sysfs_block(info.st_rdev) == parent &&
                ioctl(fd, BLKGETSIZE64, &bytes) == 0 && ioctl(fd, BLKSSZGET, &sector) == 0 &&
                userdata_lun() == parent,
            "Unable to verify the Uke UFS device");
    return geometry(bytes, sector);
}

// On this Uke ABL the bootloader publishes the AVB orange state, without
// the optional fastboot/AVB lock strings. Only a pinned factory ZIP may
// use this form. Require the native kernel's checked ABL handoff as well.
inline bool reportedUnlocked(const std::string &root="/sys/firmware/uke/") {
    auto field=[&](const char *key, std::string_view expected){
        return offline::trim(offline::read(root+key,128))==expected;
    };
    return field("identity_source","bootconfig") && field("bootconfig_footer","checksum_ok") &&
        field("bootconfig_error_offset","-1") && field("avb_status","reported") &&
        field("verified_boot_state","orange") && field("flash_locked","unknown") &&
        field("vbmeta_device_state","unknown");
}
inline void verify_profile(std::string_view expected, bool writer = false,
                           bool standalone = false, bool factoryZip=false) {
    require(geteuid() == 0 &&
                offline::compatible(offline::read("/sys/firmware/devicetree/base/compatible")) &&
                offline::boot_mode() == offline::BootMode::normal &&
                fs::is_regular_file("/etc/initrd-release"),
            "The Uke installation initramfs is required");
    std::istringstream cmdline(offline::read("/proc/cmdline"));
    unsigned profile = 0, target = 0, admitted = 0, init = 0;
    std::array<unsigned, 3> cmd_state{}, bootconfig_state{};
    constexpr std::array<std::pair<std::string_view, std::string_view>, 3> lock_fields{{
        {"androidboot.flash.locked", "0"},
        {"androidboot.vbmeta.device_state", "unlocked"},
        {"androidboot.verifiedbootstate", "orange"},
    }};
    const auto check_lock = [&](std::string_view key, std::string_view value, auto &counts) {
        for (std::size_t i = 0; i < lock_fields.size(); ++i) {
            if (key == lock_fields[i].first)
                require(value == lock_fields[i].second && ++counts[i] == 1,
                        "Invalid bootloader lock state");
        }
    };
    for (std::string word; cmdline >> word && word != "--";) {
        if (standalone && word.starts_with("rdinit="))
            require(word == "rdinit=/init" && ++init == 1, "Not the standalone recovery");
        if (word.rfind("senemos.boot=", 0) == 0) {
            require(word == expected && ++profile == 1, "Unexpected Senemos boot profile");
        }
        if (!writer)
            continue;
        const auto match = [&](std::string_view key, std::string_view valid, unsigned &count) {
            if (word.rfind(key, 0) == 0)
                require(word == valid && ++count == 1,
                        "Invalid provisioning target or bootloader state");
        };
        match("rd.systemd.unit=", "rd.systemd.unit=uke-provision-write.target", target);
        match("senemos.android_handoff=", "senemos.android_handoff=valid", admitted);
        const std::string_view setting(word);
        const auto equal = setting.find('=');
        if (equal != std::string_view::npos)
            check_lock(setting.substr(0, equal), setting.substr(equal + 1), cmd_state);
    }
    if (standalone)
        require(writer && init == 1 && !target && !profile, "Unexpected local boot profile");
    else
        require(profile == 1, "The Senemos provisioning profile is required");
    if (!writer)
        return;
    std::istringstream bootconfig(offline::read("/proc/bootconfig"));
    for (std::string line; std::getline(bootconfig, line);) {
        const auto eq = line.find('=');
        if (eq == std::string::npos)
            continue;
        const auto key = offline::trim(std::string_view(line).substr(0, eq));
        auto value = offline::trim(std::string_view(line).substr(eq + 1));
        if (value.size() >= 2 && value.front() == '"' && value.back() == '"') {
            value.remove_prefix(1);
            value.remove_suffix(1);
        }
        check_lock(key, value, bootconfig_state);
    }
    std::array<unsigned, 3> abl_state{};
    if (standalone) {
        auto raw = offline::read("/sys/firmware/devicetree/base/chosen/bootargs");
        if (!raw.empty() && raw.back() == '\0')
            raw.pop_back();
        require(raw.find('\0') == std::string::npos, "Invalid boot arguments");
        std::istringstream bootargs(raw);
        for (std::string word; bootargs >> word && word != "--";) {
            const auto eq = word.find('=');
            if (eq != std::string::npos)
                check_lock(word.substr(0, eq), word.substr(eq + 1), abl_state);
        }
    }
    require((standalone || (target == 1 && admitted == 1)) &&
                (cmd_state[2] || bootconfig_state[2] || abl_state[2]) &&
                (cmd_state[0] || cmd_state[1] || bootconfig_state[0] || bootconfig_state[1] ||
                 abl_state[0] || abl_state[1] ||
                 (factoryZip && standalone && expected.empty() && bootconfig_state[2]==1 &&
                  reportedUnlocked())),
            "The dedicated GPT target and a verified unlocked bootloader are required");
}

inline void raw_serial() {
    termios settings{};
    require(tcgetattr(STDIN_FILENO, &settings) == 0, "The provisioning serial TTY is required");
    cfmakeraw(&settings);
    require(tcsetattr(STDIN_FILENO, TCSANOW, &settings) == 0, "Cannot set raw serial mode");
}

} // namespace uke::provision

#include <dirent.h>
#include <memory>

namespace uke::provision {

struct Extent {
    std::uint64_t offset, size;
};

inline Extent android_extent(const Packet &packet, std::string_view name, std::uint64_t bytes) {
    const auto header = check_snapshot(packet.stock, packet.disk);
    Extent found{};
    for (unsigned i = 0; i < header.entries; ++i) {
        const auto entry = entry_at(packet.stock, i);
        if (!has_name(entry, name))
            continue;
        const auto first = entry_value(entry, 32), last = entry_value(entry, 40);
        require(found.size == 0 && first <= last && last < packet.disk.end(),
                "Android partition is out of bounds or duplicated");
        found = {first * packet.disk.sector, (last - first + 1) * packet.disk.sector};
    }
    require(found.size == bytes, "Android partition has an unexpected size");
    return found;
}

inline bool idle_misc(const Bytes &command, const Bytes &merge) {
    return command.size() == 32 && command.front() == 0 && merge.size() == 64 && merge[0] == 2 &&
           little(merge, 1, 4) == 0x56740ab0 && merge[5] == 0 && merge[6] <= 1 &&
           std::all_of(merge.begin() + 7, merge.end(), [](auto byte) { return byte == 0; });
}

inline bool clean_f2fs_checkpoint(std::string_view value) {
    unsigned flags{};
    const auto result = std::from_chars(value.begin(), value.end(), flags, 16);
    constexpr unsigned clean = 0x0001;
    constexpr unsigned dirty_or_disabled = 0x0002 | 0x0008 | 0x0010 | 0x1000 | 0x2000;
    return result.ec == std::errc{} && result.ptr == value.end() && (flags & clean) != 0 &&
           (flags & dirty_or_disabled) == 0;
}

inline void verify_misc(int fd, Extent misc) {
    const auto command = read_at(fd, misc.offset, 32);
    const auto merge = read_at(fd, misc.offset + 32 * 1024, 64);
    require(idle_misc(command, merge), "Android recovery or Virtual A/B update state is not idle");
    require(command == read_at(fd, misc.offset, command.size()) &&
                merge == read_at(fd, misc.offset + 32 * 1024, merge.size()),
            "Android misc changed during verification");
}

inline std::vector<std::string> directory_entries(int fd) {
    const auto clone = openat(fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY);
    require(clone >= 0, "Cannot reopen the Android OTA directory");
    auto *raw = fdopendir(clone);
    if (!raw)
        close(clone);
    require(raw != nullptr, "Cannot inspect the Android OTA directory");
    const std::unique_ptr<DIR, int (*)(DIR *)> dir(raw, closedir);
    std::vector<std::string> names;
    while (true) {
        errno = 0;
        const auto *entry = readdir(dir.get());
        if (!entry) {
            require(errno == 0, "Cannot read the Android OTA directory");
            return names;
        }
        const std::string_view name(entry->d_name);
        if (name == "." || name == "..")
            continue;
        require(names.size() < 2, "Android metadata contains pending OTA entries");
        names.emplace_back(name);
    }
}

inline void verify_ota_directory(int root) {
    const auto fd = openat(root, "ota", O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0 && errno == ENOENT)
        return;
    const File ota(fd);
    struct stat info{};
    require(fstat(ota.fd, &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == 0,
            "Android OTA directory ownership differs");
    for (const auto &name : directory_entries(ota.fd)) {
        if (name == "state") {
            require(fstatat(ota.fd, name.c_str(), &info, AT_SYMLINK_NOFOLLOW) == 0 &&
                        S_ISREG(info.st_mode) && info.st_uid == 0 && info.st_nlink == 1 &&
                        info.st_size == 0,
                    "Android metadata reports a pending OTA state");
        } else if (name == "snapshots") {
            const File snapshots(
                openat(ota.fd, name.c_str(), O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW));
            require(fstat(snapshots.fd, &info) == 0 && info.st_uid == 0 &&
                        directory_entries(snapshots.fd).empty(),
                    "Android metadata contains a prepared or active snapshot");
        } else {
            throw std::runtime_error("Android metadata contains an unexpected OTA marker");
        }
    }
}

} // namespace uke::provision
namespace uke::provision {
class MetadataMount {
  public:
    MetadataMount(const fs::path &source, const char *type, const char *options)
        : path(mkdtemp(directory)) {
        require(path != nullptr, "Cannot create the private Android metadata mountpoint");
        if (mount(source.c_str(), path, type, MS_RDONLY | MS_NODEV | MS_NOEXEC | MS_NOSUID,
                  options) == 0)
            return;
        rmdir(path);
        throw std::runtime_error("Android metadata cannot be mounted read-only without replay");
    }
    ~MetadataMount() {
        umount2(path, MNT_DETACH);
        rmdir(path);
    }
    MetadataMount(const MetadataMount &) = delete;
    MetadataMount &operator=(const MetadataMount &) = delete;

    char directory[sizeof("/run/uke-gpt-metadata.XXXXXX")] = "/run/uke-gpt-metadata.XXXXXX";
    const char *const path;
};

inline void copy_metadata(int disk, int copy, Extent metadata) {
    for (std::uint64_t offset = 0; offset < metadata.size;) {
        const auto count =
            static_cast<std::size_t>(std::min<std::uint64_t>(256 * 1024, metadata.size - offset));
        const auto bytes = read_at(disk, metadata.offset + offset, count);
        std::size_t written = 0;
        while (written < bytes.size()) {
            const auto result = write(copy, bytes.data() + written, bytes.size() - written);
            if (result < 0 && errno == EINTR)
                continue;
            require(result > 0, "Android metadata copy was incomplete");
            written += static_cast<std::size_t>(result);
        }
        offset += bytes.size();
    }
    require(fcntl(copy, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL) == 0,
            "Cannot make the Android metadata copy immutable");
}

inline void verify_checkpoint(const fs::path &loop) {
    const auto text = uke::offline::read(
        (fs::path("/sys/fs/f2fs") / loop.filename() / "stat/cp_status").string(), 32);
    require(clean_f2fs_checkpoint(uke::offline::trim(text)),
            "Android metadata F2FS checkpoint is dirty or cannot be verified");
}

inline void verify_metadata(int disk, Extent extent) {
    const auto swaps = uke::offline::read("/proc/swaps");
    const auto newline = swaps.find('\n');
    require(newline != std::string::npos && swaps.rfind("Filename", 0) == 0 &&
                uke::offline::trim(std::string_view(swaps).substr(newline)).empty(),
            "The provisioning environment must not have disk swap enabled");
    const File archive(memfd_create("uke-android-metadata", MFD_CLOEXEC | MFD_ALLOW_SEALING));
    copy_metadata(disk, archive.fd, extent);
    const auto super = read_at(archive.fd, 1024, 1024);
    const bool f2fs = little(super, 0, 4) == 0xf2f52010;
    require(f2fs || (little(super, 0x38, 2) == 0xef53 && little(super, 0x3a, 2) == 1 &&
                     (little(super, 0x60, 4) & 0x04) == 0),
            "Unknown or unclean Android metadata filesystem");

    const File control("/dev/loop-control", O_RDWR);
    const auto index = ioctl(control.fd, LOOP_CTL_GET_FREE);
    require(index >= 0, "No loop device is available for the Android state check");
    const auto device = fs::path("/dev") / ("loop" + std::to_string(index));
    const File loop(device);
    loop_config configuration{};
    configuration.fd = static_cast<__u32>(archive.fd);
    configuration.info.lo_flags = LO_FLAGS_READ_ONLY | LO_FLAGS_AUTOCLEAR;
    require(ioctl(loop.fd, LOOP_CONFIGURE, &configuration) == 0,
            "Cannot attach the read-only Android metadata copy");
    const MetadataMount mount(device, f2fs ? "f2fs" : "ext4", f2fs ? "norecovery" : "noload");
    if (f2fs)
        verify_checkpoint(device);
    const File root(mount.path, O_RDONLY | O_DIRECTORY);
    verify_ota_directory(root.fd);
}
} // namespace uke::provision
