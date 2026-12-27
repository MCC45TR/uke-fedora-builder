// SPDX-License-Identifier: MIT
#pragma once
// Local GPT planning for the authenticated, independent recovery. This
// interface has no filesystem formatter and cannot authorize an installer.
#include <linux/magic.h>
#include <sys/vfs.h>

namespace grafit::disk {
struct DataArea {
    unsigned slot;
    Amount begin, size;
};
inline DataArea originalArea(const Snapshot &stock, Geometry d) {
    const auto h = check_snapshot(stock, d);
    check_entries(stock, h, d);
    DataArea found{};
    unsigned super = 0;
    for (unsigned i = 0; i < h.entries; ++i) {
        const auto entry = entry_at(stock, i);
        for (unsigned j = 1; j < roles.size(); ++j)
            require(!has_name(entry, roles[j].name), "A managed partition already exists");
        if (has_name(entry, "super"))
            ++super;
        if (!has_name(entry, "userdata"))
            continue;
        require(!found.size && !entry_value(entry, 48), "Unexpected userdata identity");
        const auto first = entry_value(entry, 32);
        found = {i, first * d.sector, (entry_value(entry, 40) + 1 - first) * d.sector};
    }
    require(super == 1 && found.size && found.begin % MiB == 0, "Missing stock data area");
    return found;
}
inline bool stockCapacity(Amount bytes) {
    return bytes == 0x73d7700000ULL || bytes == 0x37d7700000ULL || bytes == 0x1a767fb000ULL;
}
inline DataArea physicalArea(const Snapshot &stock, Geometry d) {
    const auto area = originalArea(stock, d);
    require(d.sector == 4096 && stockCapacity(area.size), "Unknown Uke userdata geometry");
    auto h = check_snapshot(stock, d);
    for (unsigned i = 0; i < h.entries; ++i) {
        const auto entry = entry_at(stock, i);
        const auto end = (entry_value(entry, 40) + 1) * d.sector;
        const auto begin = entry_value(entry, 32) * d.sector;
        if (has_name(entry, "super"))
            require(end == area.begin && end - begin == 11274289152ULL,
                    "Unexpected stock super extent");
        if (entry != Entry{} && i != area.slot && begin >= area.begin)
            require(has_name(entry, "last_parti") && entry_value(entry, 48) == (1ULL << 60) &&
                        entry_value(entry, 40) == h.last,
                    "Non-stock tail partition");
    }
    return area;
}
template <class Buffer>
inline void putField(Buffer &out, unsigned at, Amount value, unsigned count = 8) {
    for (unsigned i = 0; i < count; ++i)
        out.at(at + i) = static_cast<unsigned char>(value >> (8 * i));
}
inline void sealTables(Snapshot &out, unsigned count) {
    for (int i : {1, 4}) {
        auto &header = out[i].bytes;
        putField(header, 80, count, 4);
        putField(header, 88, checksum(out[i == 1 ? 2 : 3].bytes, count * entry_bytes), 4);
        putField(header, 16, 0, 4);
        putField(header, 16, checksum(header, little(header, 12, 4)), 4);
    }
}

// The new partition GUIDs bind the original GPT to this UFS and split.
// Restoring an untrusted USB copy requires re-deriving all on-disk bytes.
inline Guid layoutGuid(const std::string &seed, unsigned role) {
    auto name = seed + " " + std::string(roles[role].name);
    auto hash = digest(Bytes(name.begin(), name.end()));
    hash[12] = '8'; // UUIDv8, application-defined name
    hash[16] = '9';
    return gpt_type(hash.substr(0, 8) + "-" + hash.substr(8, 4) + "-" + hash.substr(12, 4) + "-" +
                    hash.substr(16, 4) + "-" + hash.substr(20, 12));
}
inline Packet generate(const Snapshot &stock, Geometry d, const std::string &unit, Mode mode,
                       const Sizes &s) {
    const bool single = mode == Mode::Single;
    require(valid_digest(unit) && (single || mode == Mode::Dual) &&
                s.review(single) == Problem::None && (!single || s.extras(true)),
            "Invalid local layout request");
    const auto area = originalArea(stock, d);
    require(s.pool == area.size / MiB, "Manual capacity differs from stock extent");
    const std::array<Amount, 7> sizes{single ? 0 : s.android(),
                                      single ? 0U : 4U,
                                      s.rescue,
                                      s.esp,
                                      s.boot,
                                      s.fedora(single),
                                      s.swap};
    std::string seed = "uke-local-layout-v1 " + unit + " " + std::to_string(d.capacity) + " " +
                       std::to_string(d.sector) + " " + digest(snapshotBytes(stock));
    for (auto amount : sizes)
        seed += " " + std::to_string(amount);
    auto next = stock;
    auto count = check_snapshot(stock, d).entries;
    auto cursor = area.begin;
    for (unsigned i = 0; i < sizes.size(); ++i) {
        if (!sizes[i])
            continue;
        require(sizes[i] <= s.pool, "Excessive allocation");
        const auto bytes = sizes[i] * MiB;
        require(bytes <= area.begin + area.size - cursor, "Allocation above stock boundary");
        Entry entry{};
        unsigned slot = area.slot;
        if (!i)
            entry = entry_at(stock, area.slot);
        else {
            if (!(single && i == 5)) {
                for (slot = 0; slot < 128; ++slot)
                    if (slot != area.slot && entry_at(next, slot) == Entry{})
                        break;
                require(slot < 128, "No free GPT record");
                count = std::max(count, (slot / 32 + 1) * 32);
            }
            const auto type = gpt_type(i == 3   ? "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
                                       : i == 6 ? "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f"
                                                : "0fc63daf-8483-4772-8e79-3d69d8477de4");
            const auto guid = layoutGuid(seed, i);
            std::copy(type.begin(), type.end(), entry.begin());
            std::copy(guid.begin(), guid.end(), entry.begin() + 16);
            for (unsigned j = 0; j < roles[i].name.size(); ++j)
                entry[56 + j * 2] = roles[i].name[j];
            putField(entry, 32, cursor / d.sector);
        }
        cursor += bytes;
        putField(entry, 40, cursor / d.sector - 1);
        for (int table : {2, 3})
            std::copy(entry.begin(), entry.end(), next[table].bytes.begin() + slot * entry_bytes);
    }
    sealTables(next, count);
    Packet p{d, single ? GptAction::linuxOnly : GptAction::setup, unit, stock, stock, next};
    matchPlan(p, mode, s);
    return p;
}
inline Packet restoreLocal(const Snapshot &stock, const Snapshot &live, Geometry d,
                           const std::string &unit) {
    const auto h = check_snapshot(live, d);
    check_entries(live, h, d);
    Sizes sizes;
    sizes.pool = originalArea(stock, d).size / MiB;
    bool mixed = false;
    for (unsigned i = 0; i < h.entries; ++i) {
        auto entry = entry_at(live, i);
        auto size = (entry_value(entry, 40) + 1 - entry_value(entry, 32)) * d.sector / MiB;
        if (has_name(entry, "userdata"))
            mixed = true;
        if (has_name(entry, "fedora_rescue"))
            sizes.rescue = size;
        if (has_name(entry, "esp"))
            sizes.esp = size;
        if (has_name(entry, "linux_boot"))
            sizes.boot = size;
        if (has_name(entry, "linux"))
            sizes.root = size;
        if (has_name(entry, "linux_swap"))
            sizes.swap = size;
    }
    auto p = generate(stock, d, unit, mixed ? Mode::Dual : Mode::Single, sizes);
    require(same_snapshot(p.target, live), "Not the original backup for this Uke layout");
    p.action = mixed ? GptAction::restore : GptAction::restoreLinux;
    std::swap(p.before, p.target);
    matchPlan(p, Mode::Stock, sizes);
    return p;
}
inline bool localProfile(bool trial,bool factoryZip=false) {
    if (trial || getpid() != 1 || geteuid() != 0)
        return false;
    try {
        struct statfs root{};
        require(!statfs("/", &root) && (root.f_type == RAMFS_MAGIC || root.f_type == TMPFS_MAGIC) &&
                    fs::equivalent("/proc/self/exe", "/init") &&
                    uke::offline::trim(uke::offline::read("/etc/initrd-release", 128)) ==
                        "ID=uke-recovery" &&
                    !fs::exists("/etc/uke-provision.pem"),
                "A standalone RAM recovery is required");
        verify_profile("", true, true, factoryZip);
        return true;
    } catch (...) {
        return false;
    }
}
inline Amount measuredPool(bool trial) noexcept {
    if (!localProfile(trial))
        return 0;
    try {
        const auto parent = userdata_lun();
        const File disk(fs::path("/dev") / parent.filename());
        const auto d = verify_lun(disk.fd, parent);
        const auto current = read_snapshot(disk.fd, d);
        const auto area = physicalArea(current, d);
        if (!matches_snapshot(disk.fd, current))
            return 0;
        return area.size / MiB;
    } catch (...) {
        return 0;
    }
}

inline Bytes encodeLocal(const Packet &packet) {
    std::string operation;
    switch (packet.action) {
    case GptAction::setup:
        operation = "setup";
        break;
    case GptAction::linuxOnly:
        operation = "linux-only";
        break;
    case GptAction::restore:
        operation = "restore-default";
        break;
    case GptAction::restoreLinux:
        operation = "restore-linux";
        break;
    }
    auto header = "UKE-GPT-APPLY 1\n" + std::to_string(packet.disk.sector) + " " +
                  std::to_string(packet.disk.capacity) + " " + operation + " " + packet.unit + "\n";
    Bytes raw(header.begin(), header.end());
    for (auto snapshot : {&packet.stock, &packet.before, &packet.target})
        for (const auto &part : *snapshot)
            raw.insert(raw.end(), part.bytes.begin(), part.bytes.end());
    return raw;
}
inline std::string localFolder(const std::string &unit) {
    require(valid_digest(unit), "Unknown storage unit");
    return "uke-layout-" + unit.substr(0, 16);
}
inline int backupDir(int root, const std::string &unit, bool create) {
    auto name = localFolder(unit);
    if (create) {
        const int result = mkdirat(root, name.c_str(), 0700);
        require(!result || errno == EEXIST, "Cannot create external backup folder");
        require(!fsync(root), "Cannot sync backup parent");
    }
    const int fd = openat(root, name.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0)
        return -1;
    struct stat a{}, b{};
    if (fstat(root, &a) || fstat(fd, &b) || a.st_dev != b.st_dev) {
        close(fd);
        return -1;
    }
    return fd;
}
// Never truncate an earlier recovery copy. Interrupted files remain for
// inspection and cannot be reused unless every byte matches.
inline void durableMember(int root, const std::string &name, const Bytes &bytes, bool create) {
    if (create) {
        const int fd =
            openat(root, name.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) {
            File file(fd);
            size_t offset = 0;
            while (offset < bytes.size()) {
                const auto n = write(fd, bytes.data() + offset, bytes.size() - offset);
                if (n < 0 && errno == EINTR)
                    continue;
                require(n > 0, "Failed writing GPT recovery record");
                offset += size_t(n);
            }
            require(!fsync(fd), "Failed syncing GPT recovery record");
        } else
            require(errno == EEXIST, "External GPT backup unavailable");
        require(!fsync(root), "Failed syncing GPT recovery directory");
    }
    require(member(root, name.c_str(), bytes.size()) == bytes,
            "Missing or conflicting GPT recovery record");
}
inline void preserveLocal(int root, const Packet &packet, bool create) {
    const File dir(backupDir(root, packet.unit, create));
    auto raw = encodeLocal(packet);
    const auto handle = digest(raw);
    durableMember(dir.fd, "stock.gpt", snapshotBytes(packet.stock), create);
    durableMember(dir.fd, "rollback-" + handle + ".gpt", snapshotBytes(packet.before), create);
    durableMember(dir.fd, "transaction-" + handle + ".gpt", raw, create);
    require(syncfs(dir.fd) == 0, "External media sync failed");
}
inline Snapshot loadStock(int root, const std::string &unit, Geometry d) {
    const File dir(backupDir(root, unit, false));
    const auto bytes = member(dir.fd, "stock.gpt", d.snapshot_size());
    std::string_view view(reinterpret_cast<const char *>(bytes.data()), bytes.size());
    auto result = packet_snapshot(view, d);
    require(view.empty(), "Trailing GPT copy data");
    return result;
}
inline void localMedia(int root) {
    verifyExternal(root, true);
    struct statvfs vfs{};
    require(!fstatvfs(root, &vfs) && vfs.f_frsize && vfs.f_bavail > 2 * MiB / vfs.f_frsize &&
                (vfs.f_files == 0 || vfs.f_favail >= 8),
            "Insufficient external recovery space");
    struct stat st{};
    for (auto name : {"transaction.gpt", "approval.sig", "method"})
        require(fstatat(root, name, &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT,
                "Use the signed provisioning entry for installer media");
}
inline void localIdle(int fd, const Packet &packet) {
    const auto misc = android_extent(packet, "misc", 4 * mib);
    verify_misc(fd, misc);
    verify_metadata(fd, android_extent(packet, "metadata", 64 * mib));
    verify_misc(fd, misc);
}
inline std::string localReview(const Packet &packet, int root) {
    struct stat st{};
    require(!fstat(root, &st), "Detached backup media");
    auto boot = uke::offline::read("/proc/sys/kernel/random/boot_id", 64);
    require(uke::offline::trim(boot).size() == 36, "Unknown boot");
    const auto binding = "local-gpt-v1 " + boot + " " + std::to_string(st.st_dev) + " " +
                         digest(encodeLocal(packet));
    return digest(Bytes(binding.begin(), binding.end()));
}
// Local mode changes only GPT metadata. It cannot install images, stage a
// boot, consume unsigned installer requests or override signed provisioning.
template <class Gate>
inline Review inspectLocalWith(Gate gate, bool trial, Mode mode, const Sizes &s,
                               bool backupConfirmed, const Review *previous = nullptr,
                               std::string_view typed = {}) noexcept {
    Review r;
    try {
        if (mode == Mode::Invalid || !localProfile(trial))
            return r;
        r.step = Step::Power;
        require(power(), "Battery unavailable");
        r.step = Step::Signature;
        require(backupConfirmed, "Personal backup and independent fallback must be confirmed");
        if (previous)
            require(previous->step == Step::Ready && typed == phrase(mode) && !previous->resume,
                    "Fresh physical confirmation required");
        r.step = Step::Media;
        require(gate(67), "External recovery volume unavailable");
        const File root("/run/uke-provision", O_RDONLY | O_DIRECTORY);
        localMedia(root.fd);
        r.step = Step::Device;
        require(gate(68), "Authenticated offline session required");
        const auto parent = userdata_lun();
        const auto path = fs::path("/dev") / parent.filename();
        r.step = Step::Busy;
        File disk(path, O_RDONLY | O_EXCL);
        const auto d = verify_lun(disk.fd, parent);
        const auto unit = ufs_unit(parent);
        const auto live = read_snapshot(disk.fd, d);
        r.step = Step::Layout;
        auto packet = mode == Mode::Stock ? restoreLocal(loadStock(root.fd, unit, d), live, d, unit)
                                          : generate(live, d, unit, mode, s);
        const auto area = physicalArea(packet.stock, d);
        r.begin = area.begin;
        r.size = area.size;
        r.step = Step::Device;
        targetCheck(disk.fd, parent, packet);
        verify_preimage(disk.fd, packet.before, packet.target, d, false);
        r.step = Step::Android;
        localIdle(disk.fd, packet);
        r.step = Step::Backup;
        r.seal = localReview(packet, root.fd);
        if (previous)
            require(previous->seal == r.seal, "Stale GPT review");
        preserveLocal(root.fd, packet, !previous);
        require(matches_snapshot(disk.fd, live), "Stale GPT");
        if (!previous) {
            r.step = Step::Ready;
            return r;
        }
        r.step = Step::Busy;
        require(gate(68) && localProfile(trial) && power(), "Expired offline authorization");
        disk.closeNow();
        File writer(path, O_RDWR | O_EXCL);
        targetCheck(writer.fd, parent, packet);
        verify_preimage(writer.fd, packet.before, packet.target, d, false);
        localIdle(writer.fd, packet);
        localMedia(root.fd);
        preserveLocal(root.fd, packet, false);
        require(localProfile(trial) && power() && localReview(packet, root.fd) == r.seal &&
                    gate(69),
                "Detached session expired");
        r.step = Step::Write;
        commit_gpt(writer.fd, packet.stock, packet.before, packet.target, d, packet.action, false);
        r.step = Step::Done;
    } catch (...) {
    }
    return r;
}
} // namespace grafit::disk
