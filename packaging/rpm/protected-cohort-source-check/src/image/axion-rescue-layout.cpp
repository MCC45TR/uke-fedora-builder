// SPDX-License-Identifier: MIT
#include "axion-rescue-layout.hpp"
#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <fcntl.h>
#include <linux/fs.h>
#include <nlohmann/json.hpp>
#include <poll.h>
#include <set>
#include <signal.h>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#include <utility>
#include <vector>

namespace uke::protected_boot {
namespace {
using Clock = std::chrono::steady_clock;
using Json = nlohmann::json;
constexpr uint64_t sector_bytes = 512, block_bytes = 4096;
constexpr size_t prefix_bytes = 1024 * 1024;
constexpr size_t metadata_start = 3 * block_bytes, copy_bytes = 3 * 65536;
constexpr size_t output_limit = 65536;
constexpr std::string_view rescue_name = "fedora_rescue", rescue_group = "senemos_recovery";
constexpr std::string_view fedora_group = "fedora_volumes";
constexpr std::array<std::string_view, 4> fedora_parts{"system_a", "fedora_esp", "fedora_boot", rescue_name};
constexpr uint64_t fedora_swap_bytes = 8ULL << 30, fedora_esp_bytes = 512ULL << 20;

enum class Layout { axion, fedora };

[[noreturn]] void refuse() { throw std::runtime_error("invalid rescue Super layout"); }

struct Fd {
    explicit Fd(int fd) : value(fd) { if (fd < 0) refuse(); }
    ~Fd() { if (value >= 0) close(value); }
    Fd(Fd&& other) noexcept : value(std::exchange(other.value, -1)) {}
    Fd& operator=(const Fd&) = delete;
    int value;
};

Fd memory_file(const char* name, unsigned flags) {
    const Fd raw(memfd_create(name, MFD_CLOEXEC | flags));
    return Fd(fcntl(raw.value, F_DUPFD_CLOEXEC, 4));
}

void copy_bytes_at(int fd, std::span<const unsigned char> bytes, off_t offset) {
    if (pwrite(fd, bytes.data(), bytes.size(), offset) != static_cast<ssize_t>(bytes.size())) refuse();
}

Fd view(std::span<const unsigned char> prefix, uint64_t capacity, size_t omit) {
    // Positions are identical to the physical geometry. The other copy is a
    // hole so liblp cannot silently fall back to it. No physical fd is passed.
    auto file = memory_file("uke-super-metadata", MFD_ALLOW_SEALING);
    if (ftruncate(file.value, static_cast<off_t>(capacity))) refuse();
    copy_bytes_at(file.value, prefix.first(omit), 0);
    copy_bytes_at(file.value, prefix.subspan(omit + copy_bytes), omit + copy_bytes);
    if (fcntl(file.value, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL)) refuse();
    return file;
}

std::string read_output(int fd) {
    struct stat state{};
    if (fstat(fd, &state) || state.st_size < 0 || static_cast<uint64_t>(state.st_size) >= output_limit) refuse();
    std::string result(static_cast<size_t>(state.st_size), '\0');
    if (pread(fd, result.data(), result.size(), 0) != static_cast<ssize_t>(result.size())) refuse();
    return result;
}

std::string dump(int input, int slot, bool json, Clock::time_point deadline) {
    if (Clock::now() >= deadline) refuse();
    const auto out = memory_file("uke-lpdump-out", 0);
    const auto err = memory_file("uke-lpdump-err", 0);
    std::string arg = "--slot=" + std::to_string(slot);
    const char* argv[]{"lpdump", arg.c_str(), json ? "--json" : "/proc/self/fd/3",
                       json ? "/proc/self/fd/3" : nullptr, nullptr};
    const char* environment[]{"LC_ALL=C", nullptr};
    const rlimit file_limit{output_limit, output_limit}, memory_limit{256 * 1024 * 1024, 256 * 1024 * 1024};
    const auto pid = fork();
    if (pid < 0) refuse();
    if (!pid) {
        if (dup2(out.value, STDOUT_FILENO) < 0 || dup2(err.value, STDERR_FILENO) < 0 || dup2(input, 3) < 0 ||
            syscall(SYS_close_range, 4U, ~0U, 0) || setrlimit(RLIMIT_FSIZE, &file_limit) ||
            setrlimit(RLIMIT_AS, &memory_limit)) _exit(126);
        close(STDIN_FILENO);
        execve("/usr/bin/lpdump", const_cast<char* const*>(argv), const_cast<char* const*>(environment));
        _exit(127);
    }

    const int handle = static_cast<int>(syscall(SYS_pidfd_open, pid, 0));
    const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(deadline - Clock::now()).count();
    pollfd ready{handle, POLLIN, 0};
    const bool exited = handle >= 0 && remaining > 0 && poll(&ready, 1, static_cast<int>(remaining)) == 1 &&
                        (ready.revents & POLLIN);
    if (!exited && (handle < 0 || syscall(SYS_pidfd_send_signal, handle, SIGKILL, nullptr, 0))) kill(pid, SIGKILL);
    if (handle >= 0) close(handle);
    int status = 0;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
    if (!exited || waited != pid || !WIFEXITED(status)) refuse();
    auto output = read_output(out.value);
    const auto diagnostic = read_output(err.value);
    // liblp can log an invalid primary header before reading the isolated
    // backup successfully. Only its explicit unreadable-copy exit is skipped.
    constexpr std::string_view unreadable = "Failed to read metadata.\n";
    if (!json && WEXITSTATUS(status) == 66 && output.empty() &&
        (diagnostic == unreadable || diagnostic.ends_with("\nFailed to read metadata.\n")))
        return {};
    if (WEXITSTATUS(status) || output.empty()) refuse();
    return output;
}

uint64_t number(std::string_view text) {
    uint64_t value = 0;
    const auto [end, result] = std::from_chars(text.data(), text.data() + text.size(), value);
    if (text.empty() || (text.size() > 1 && text.front() == '0') || result != std::errc{} ||
        end != text.data() + text.size()) refuse();
    return value;
}

std::string name(const Json& item, const char* key) {
    auto value = item.at(key).get<std::string>();
    if (value.empty() || value.size() > 36 || value.find_first_not_of(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_.-") != std::string::npos) refuse();
    return value;
}

void check_super(const Json& table, uint64_t capacity) {
    const auto& blocks = table.at("block_devices");
    if (!blocks.is_array() || blocks.size() != 1) refuse();
    const auto& super = blocks.at(0);
    if (name(super, "name") != "super" || number(super.at("size").get<std::string>()) != capacity ||
        number(super.at("block_size").get<std::string>()) != block_bytes ||
        number(super.at("alignment").get<std::string>()) != prefix_bytes) refuse();
}

std::set<std::string> check_roles(const Json& table, uint64_t capacity, uint64_t rescue_bytes) {
    check_super(table, capacity);
    const auto& groups = table.at("groups");
    const auto& parts = table.at("partitions");
    if (!groups.is_array() || !parts.is_array()) refuse();
    std::set<std::string> group_names, part_names;
    for (const auto& group : groups) {
        const auto current = name(group, "name");
        if (!group_names.insert(current).second) refuse();
        if (current == rescue_group && number(group.at("maximum_size").get<std::string>()) != rescue_bytes) refuse();
    }
    for (const auto& part : parts) {
        const auto current = name(part, "name"), group = name(part, "group_name");
        if (!part_names.insert(current).second || !group_names.contains(group)) refuse();
        if ((current == rescue_name) != (group == rescue_group)) refuse();
        if (current == rescue_name && (part.at("is_dynamic") != true ||
            number(part.at("size").get<std::string>()) != rescue_bytes)) refuse();
        if ((current == "system_a" && group != "xiaomi_dynamic_partitions_a") ||
            (current == "system_b" && group != "xiaomi_dynamic_partitions_b")) refuse();
    }
    if (!part_names.contains(std::string(rescue_name)) || !part_names.contains("system_a") ||
        !part_names.contains("system_b")) refuse();
    return part_names;
}

std::string_view take(std::string_view& line, char separator) {
    const auto point = line.find(separator);
    const auto first = line.substr(0, point);
    line.remove_prefix(point == line.npos ? line.size() : point + 1);
    return first;
}

struct Extent { uint64_t start, length; };

using FedoraExtents = std::array<Extent, fedora_parts.size()>;

FedoraExtents fedora_extents(uint64_t capacity, uint64_t rescue_bytes) {
    constexpr uint64_t fixed_bytes = prefix_bytes + fedora_swap_bytes + fedora_esp_bytes;
    if (capacity <= fixed_bytes || rescue_bytes >= capacity - fixed_bytes) refuse();
    const uint64_t boot_bytes = capacity - fixed_bytes - rescue_bytes;
    const uint64_t rescue_start = capacity - rescue_bytes;
    if (rescue_start % prefix_bytes) refuse();
    return {{
        {prefix_bytes / sector_bytes, fedora_swap_bytes / sector_bytes},
        {(prefix_bytes + fedora_swap_bytes) / sector_bytes, fedora_esp_bytes / sector_bytes},
        {fixed_bytes / sector_bytes, boot_bytes / sector_bytes},
        {rescue_start / sector_bytes, rescue_bytes / sector_bytes},
    }};
}

size_t fedora_part_index(std::string_view label) {
    const auto part = std::find(fedora_parts.begin(), fedora_parts.end(), label);
    if (part == fedora_parts.end()) refuse();
    return static_cast<size_t>(part - fedora_parts.begin());
}

void check_fedora_roles(const Json& table, uint64_t capacity, const FedoraExtents& expected) {
    check_super(table, capacity);
    const auto& groups = table.at("groups");
    const auto& parts = table.at("partitions");
    if (!groups.is_array() || groups.size() != 2 || !parts.is_array() || parts.size() != fedora_parts.size()) refuse();
    bool found_default = false, found_fedora = false;
    for (const auto& group : groups) {
        const auto label = name(group, "name");
        if (label == "default" && !found_default) {
            if (group.contains("maximum_size") && number(group.at("maximum_size").get<std::string>())) refuse();
            found_default = true;
        } else if (label == fedora_group && !found_fedora) {
            if (number(group.at("maximum_size").get<std::string>()) != capacity - prefix_bytes) refuse();
            found_fedora = true;
        } else {
            refuse();
        }
    }
    const auto& device = table.at("super_device");
    if (name(device, "name") != "super" || number(device.at("total_size").get<std::string>()) != capacity ||
        number(device.at("used_size").get<std::string>()) != capacity - prefix_bytes) refuse();
    std::array<bool, fedora_parts.size()> seen{};
    for (const auto& part : parts) {
        const auto index = fedora_part_index(name(part, "name"));
        if (seen[index] || name(part, "group_name") != fedora_group || part.at("is_dynamic") != true ||
            number(part.at("size").get<std::string>()) != expected[index].length * sector_bytes) refuse();
        seen[index] = true;
    }
}

void check_fedora_extents(std::string_view output, const FedoraExtents& expected) {
    const auto has_line = [output](std::string_view line) { return output.find(line) != output.npos; };
    if (!has_line("\nMetadata slot count: 3\n") || !has_line("\nMetadata max size: 65536 bytes\n") ||
        !has_line("\nHeader flags: none\n") || !has_line("\n  First sector: 2048\n")) refuse();
    constexpr std::string_view partition_table = "\nPartition table:\n", separator = "------------------------";
    const auto start = output.find(partition_table);
    const auto end = output.find("\nSuper partition layout:\n");
    if (start == output.npos || end == output.npos || start + partition_table.size() >= end) refuse();
    output = output.substr(start + partition_table.size(), end - start - partition_table.size());
    std::array<bool, fedora_parts.size()> seen{};
    if (take(output, '\n') != separator) refuse();
    while (!output.empty()) {
        const auto label = take(output, '\n');
        if (!label.starts_with("  Name: ")) refuse();
        const auto index = fedora_part_index(label.substr(8));
        const auto attributes = fedora_parts[index] == rescue_name ? "  Attributes: readonly" : "  Attributes: none";
        if (seen[index] || take(output, '\n') != "  Group: fedora_volumes" || take(output, '\n') != attributes ||
            take(output, '\n') != "  Extents:") refuse();
        const auto extent = expected[index];
        const auto exact = "    0 .. " + std::to_string(extent.length - 1) + " linear super " + std::to_string(extent.start);
        if (take(output, '\n') != exact || take(output, '\n') != separator) refuse();
        seen[index] = true;
    }
    if (!std::all_of(seen.begin(), seen.end(), [](bool present) { return present; })) refuse();
}

uint64_t check_extents(std::string_view output, std::set<std::string> expected,
                       uint64_t super_sectors, uint64_t rescue_sectors) {
    const auto has_line = [output](std::string_view line) { return output.find(line) != output.npos; };
    if (!has_line("\nMetadata slot count: 3\n") || !has_line("\nMetadata max size: 65536 bytes\n") ||
        !has_line("\nHeader flags: virtual_ab_device\n") || !has_line("\n  First sector: 2048\n")) refuse();
    constexpr std::string_view partition_table = "\nPartition table:\n";
    const auto begin = output.find(partition_table);
    const auto end = output.find("\nSuper partition layout:\n");
    if (begin == output.npos || end == output.npos || begin + partition_table.size() >= end) refuse();
    output = output.substr(begin + partition_table.size(), end - begin - partition_table.size());
    std::vector<Extent> used;
    std::string_view current;
    bool in_extents = false, readonly = false;
    uint64_t rescue = 0;
    while (!output.empty()) {
        auto line = take(output, '\n');
        if (line == "------------------------") { in_extents = false; continue; }
        if (line.starts_with("  Name: ")) {
            current = line.substr(8);
            if (!expected.erase(std::string(current))) refuse();
            continue;
        }
        if (line == "  Attributes: readonly" && current == rescue_name) readonly = true;
        if (line == "  Extents:") { in_extents = true; continue; }
        if (!in_extents) continue;
        if (!line.starts_with("    ") || current.empty()) refuse();
        line.remove_prefix(4);
        const auto first = number(take(line, ' '));
        if (take(line, ' ') != "..") refuse();
        const auto last = number(take(line, ' '));
        if (last < first || last >= super_sectors) refuse();
        if (line == "zero" && current != rescue_name) continue;
        if (take(line, ' ') != "linear" || take(line, ' ') != "super") refuse();
        const auto start = number(line), length = last - first + 1;
        if (start < 2048 || start >= super_sectors || start % 8 || length % 8 || length > super_sectors - start) refuse();
        if (current == rescue_name) {
            if (rescue || first || length != rescue_sectors) refuse();
            rescue = start;
        } else {
            used.push_back({start, length});
        }
    }
    if (!expected.empty() || !readonly || !rescue) refuse();
    for (const auto& extent : used)
        if (extent.start < rescue + rescue_sectors && rescue < extent.start + extent.length) refuse();
    return rescue;
}

uint64_t inspect(int fd, uint64_t capacity, uint64_t rescue_bytes, Layout layout) {
    if (!rescue_bytes || capacity < prefix_bytes || capacity > (2ULL << 40) || capacity <= rescue_bytes ||
        capacity % block_bytes || rescue_bytes % block_bytes) refuse();
    const auto fedora = layout == Layout::fedora ? fedora_extents(capacity, rescue_bytes) : FedoraExtents{};
    std::vector<unsigned char> snapshot(prefix_bytes);
    if (pread(fd, snapshot.data(), snapshot.size(), 0) != static_cast<ssize_t>(snapshot.size()) ||
        !std::all_of(snapshot.begin(), snapshot.begin() + block_bytes, [](auto byte) { return byte == 0; })) refuse();
    const auto primary = view(snapshot, capacity, metadata_start + copy_bytes);
    const auto backup = view(snapshot, capacity, metadata_start);
    const auto deadline = Clock::now() + std::chrono::seconds(5);
    const auto sectors = rescue_bytes / sector_bytes;
    uint64_t start = 0;
    for (int slot = 0; slot != 3; ++slot) {
        bool readable = false;
        for (const int copy : {primary.value, backup.value}) {
            const auto text = dump(copy, slot, false, deadline);
            if (text.empty()) continue;
            const auto json = Json::parse(dump(copy, slot, true, deadline));
            if (layout == Layout::fedora) {
                check_fedora_roles(json, capacity, fedora);
                check_fedora_extents(text, fedora);
            } else {
                const auto roles = check_roles(json, capacity, rescue_bytes);
                const auto local = check_extents(text, roles, capacity / sector_bytes, sectors);
                if (start && start != local) refuse();
                start = local;
            }
            readable = true;
        }
        if (!readable) refuse();
    }
    std::vector<unsigned char> verify(prefix_bytes);
    if (pread(fd, verify.data(), verify.size(), 0) != static_cast<ssize_t>(verify.size()) || verify != snapshot) refuse();
    return layout == Layout::fedora ? fedora.back().start : start;
}

uint64_t super_capacity(int fd) {
    struct stat state{};
    uint64_t capacity = 0;
    int size = 0;
    const auto flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) != O_RDONLY || (flags & (O_PATH | O_DIRECT)) || fstat(fd, &state) ||
        !S_ISBLK(state.st_mode) || ioctl(fd, BLKGETSIZE64, &capacity) || ioctl(fd, BLKSSZGET, &size) ||
        size != block_bytes) refuse();
    return capacity;
}
}

ObservedAxionRescueExtent inspect_axion_rescue_extent(int fd, uint64_t rescue_bytes) {
    const auto capacity = super_capacity(fd);
    return {capacity, block_bytes, inspect(fd, capacity, rescue_bytes, Layout::axion), rescue_bytes / sector_bytes};
}

ObservedFedoraRescueExtent inspect_fedora_rescue_extent(int fd, uint64_t rescue_bytes) {
    const auto capacity = super_capacity(fd);
    return {capacity, block_bytes, inspect(fd, capacity, rescue_bytes, Layout::fedora), rescue_bytes / sector_bytes};
}
}

#if defined(UKE_AXION_RESCUE_LAYOUT_TEST) || defined(UKE_FEDORA_RESCUE_LAYOUT_CLI)
#include <iostream>

namespace uke::protected_boot {
namespace {
uint64_t image_capacity(int fd) {
    struct stat state{};
    if (fstat(fd, &state) || !S_ISREG(state.st_mode) || state.st_size < 0) refuse();
    return static_cast<uint64_t>(state.st_size);
}
}
}
#endif

#ifdef UKE_AXION_RESCUE_LAYOUT_TEST
int main(int argc, char** argv) {
    using namespace uke::protected_boot;
    const bool fedora = argc == 4 && std::string_view(argv[1]) == "--fedora";
    if (argc != 3 && !fedora) return 2;
    try {
        const Fd input(open(argv[fedora ? 2 : 1], O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
        const auto rescue_bytes = number(argv[fedora ? 3 : 2]);
        const auto start = inspect(input.value, image_capacity(input.value), rescue_bytes,
                                   fedora ? Layout::fedora : Layout::axion);
        std::cout << Json{{"start_sector", start}, {"sectors", rescue_bytes / sector_bytes}}.dump() << '\n';
        return 0;
    } catch (const std::exception&) {
        std::cerr << (fedora ? "UKE_FEDORA_RESCUE_LAYOUT_REJECTED\n" : "UKE_AXION_RESCUE_LAYOUT_REJECTED\n");
        return 1;
    }
}
#elif defined(UKE_FEDORA_RESCUE_LAYOUT_CLI)
int main(int argc, char** argv) {
    using namespace uke::protected_boot;
    if (argc != 3) return 2;
    try {
        const Fd input(open(argv[1], O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
        const auto capacity = image_capacity(input.value);
        const auto rescue_bytes = number(argv[2]);
        const auto start = inspect(input.value, capacity, rescue_bytes, Layout::fedora);
        const Json mapping{{"start_sector", start}, {"sectors", rescue_bytes / sector_bytes}};
        std::cout << Json{{"schema_version", 1}, {"layout", "fedora-standalone-rescue-v1"},
                          {"logical_partition", rescue_name}, {"logical_group", fedora_group},
                          {"verified_metadata_slots", Json::array({0, 1, 2})}, {"super_bytes", capacity},
                          {"mapping", mapping}}.dump() << '\n';
        return 0;
    } catch (const std::exception&) {
        std::cerr << "UKE_FEDORA_RESCUE_LAYOUT_REJECTED\n";
        return 1;
    }
}
#endif
