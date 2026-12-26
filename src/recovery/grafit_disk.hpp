// SPDX-License-Identifier: MIT
#pragma once
// OpenSSL also declares a UI typedef. Keep its name local to these headers.
#define UI OpenSSL_UI
#include "grafit_provision.hpp"
#include <openssl/evp.h>
#include <openssl/pem.h>
#undef UI
#include "grafit_health.hpp"
#include <sys/statvfs.h>

namespace grafit::disk {
using namespace uke::provision;
enum class Mode { Invalid, Dual, Single, Stock };
enum class Step {
    Profile,
    Power,
    Media,
    Signature,
    Layout,
    Backup,
    Device,
    Busy,
    Android,
    Ready,
    Write,
    Done
};
struct Review {
    Step step = Step::Profile;
    std::string seal;
    bool resume = false;
    Amount begin = 0, size = 0;
};

inline bool checkProfile(bool trial) {
    if (trial)
        return false;
    try {
        verify_profile("senemos.boot=provision-write-v1", true);
        return true;
    } catch (...) {
        return false;
    }
}
inline std::string_view phrase(Mode mode) {
    return mode == Mode::Stock ? "RESTORE DEFAULT" : "ERASE USERDATA";
}
inline void matchPlan(const Packet &p, Mode mode, const Sizes &s) {
    require(valid_digest(p.unit), "Unit binding required");
    check_transition(p.stock, p.before, p.target, p.disk, p.action);
    require(mode != Mode::Invalid && (mode == Mode::Stock) == restoring(p.action),
            "Unexpected transaction");
    if (mode == Mode::Stock)
        return;
    const bool solo = mode == Mode::Single;
    require(linux_only(p.action) == solo && (!solo || s.extras(true)) &&
                s.review(solo) == Problem::None,
            "The selected profile does not match the transaction");
    const std::array<Amount, 7> selected{
        solo ? 0 : s.android(), solo ? 0U : 4U, s.rescue, s.esp, s.boot, s.fedora(solo), s.swap};
    std::array<Amount, 7> actual{};
    auto header = check_snapshot(p.target, p.disk);
    for (unsigned i = 0; i < header.entries; ++i) {
        auto entry = entry_at(p.target, i);
        for (unsigned j = 0; j < roles.size(); ++j) {
            if (!has_name(entry, roles[j].name))
                continue;
            actual[j] = (entry_value(entry, 40) - entry_value(entry, 32) + 1) * p.disk.sector / MiB;
        }
    }
    require(selected == actual, "The reviewed sizes differ from the packet");
}

inline Bytes snapshotBytes(const Snapshot &snapshot) {
    Bytes bytes;
    for (const auto &r : snapshot)
        bytes.insert(bytes.end(), r.bytes.begin(), r.bytes.end());
    return bytes;
}
inline Bytes member(int root, const char *name, Amount maximum) {
    const File file(openat(root, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC));
    struct stat st{}, base{};
    require(fstat(root, &base) == 0 && fstat(file.fd, &st) == 0 && S_ISREG(st.st_mode) &&
                st.st_dev == base.st_dev && st.st_nlink == 1 && st.st_size > 0 &&
                Amount(st.st_size) <= maximum,
            "Invalid transaction member");
    return read_at(file.fd, 0, st.st_size);
}
inline void verifySignature(EVP_PKEY *key, const std::string &message, const Bytes &signature) {
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> ctx(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    require(ctx && key && EVP_PKEY_is_a(key, "ED25519") == 1 &&
                EVP_DigestVerifyInit(ctx.get(), nullptr, nullptr, nullptr, key) == 1 &&
                EVP_DigestVerify(ctx.get(), signature.data(), signature.size(),
                                 reinterpret_cast<const unsigned char *>(message.data()),
                                 message.size()) == 1,
            "Provisioning authorization is not signed");
}
// The independent installer signs the specific boot, packet and verified
// backup, payload and fallback receipts. A user-edited status file never suffices.
inline std::string approval(int root, const Bytes &raw, std::string_view boot, bool resume) {
    require(boot.size() == 36, "Missing boot identity");
    std::string message = "uke-grafit-gpt-v1\n" + std::string(boot) + "\n" +
                          (resume ? "RESUME\n" : "APPLY\n") + digest(raw) + "\n";
    for (auto name : {"backup.verified", "payload.verified", "fallback.verified"})
        message += digest(member(root, name, 65536)) + "\n";
    return message;
}
inline void verifyBackup(int root, const Packet &p) {
    require(member(root, "stock.gpt", p.disk.snapshot_size()) == snapshotBytes(p.stock) &&
                member(root, "rollback.gpt", p.disk.snapshot_size()) == snapshotBytes(p.before),
            "Missing or wrong original GPT and preimage");
}
inline void verifyExternal(int root, bool writable = false) {
    struct stat st{};
    struct statvfs vfs{};
    require(fstat(root, &st) == 0 && fstatvfs(root, &vfs) == 0 &&
                (vfs.f_flag & (ST_RDONLY | ST_NOSUID | ST_NODEV | ST_NOEXEC)) ==
                    ((writable ? 0 : ST_RDONLY) | ST_NOSUID | ST_NODEV | ST_NOEXEC),
            "Unexpected provisioning media mount flags");
    auto path = sysfs_block(st.st_dev);
    require(fs::is_regular_file(path / "partition") &&
                std::any_of(path.begin(), path.end(),
                            [](const auto &part) {
                                auto name = part.string();
                                return name.starts_with("usb") && name.size() > 3 &&
                                       name.find_first_not_of("0123456789", 3) == name.npos;
                            }),
            "External USB recovery copy required");
}
inline bool power() {
    const std::string dir = "/sys/class/power_supply/qcom-battmgr-bat/";
    auto value = [&](const char *leaf) {
        return std::string(uke::offline::trim(uke::offline::read(dir + leaf, 256)));
    };
    auto current = [&] { return health_detail::epoch(value("device/uke_battmgr_state")); };
    auto start = current();
    auto status = value("status");
    const auto charge = uke::provision::number(value("capacity"));
    const auto temp = uke::provision::number(value("temp"));
    return start && charge >= 36 && charge <= 100 && temp <= 450 && value("health") == "Good" &&
           current() == start &&
           (status == "Charging" || status == "Full" || status == "Discharging");
}
inline void targetCheck(int fd, const fs::path &parent, const Packet &p) {
    auto actual = verify_lun(fd, parent);
    int ro = 1;
    require(ioctl(fd, BLKROGET, &ro) == 0 && !ro && actual.sector == 4096 &&
                actual.capacity == p.disk.capacity && actual.sector == p.disk.sector &&
                ufs_unit(parent) == p.unit &&
                fs::canonical(parent / "device").filename().string().ends_with(":0"),
            "Wrong UFS geometry or target identity");
    require(fs::is_empty(parent / "holders"), "UFS in use");
    for (const auto &child : fs::directory_iterator(parent))
        if (child.is_directory() && fs::is_regular_file(child.path() / "partition"))
            require(fs::is_empty(child.path() / "holders"), "A partition is in use");
}

// No path overrides or writable target descriptors from callers. In particular,
// a desktop trial, a regular file or a receipt alone cannot select a block node.
template <class Gate>
inline Review inspectWith(Gate gate, bool trial, Mode mode, const Sizes &s,
                          const Review *previous = nullptr, std::string_view typed = {}) noexcept {
    Review r;
    try {
        if (mode == Mode::Invalid || !checkProfile(trial))
            return r;
        r.step = Step::Power;
        require(power(), "Battery unavailable");
        r.step = Step::Media;
        require(gate(62), "USB provisioning media unavailable");
        const File root("/run/uke-provision", O_RDONLY | O_DIRECTORY);
        verifyExternal(root.fd);
        const auto raw = member(root.fd, "transaction.gpt", max_packet_size);
        auto method = member(root.fd, "method", 7);
        r.resume = method == Bytes{'R', 'E', 'S', 'U', 'M', 'E', '\n'};
        require(r.resume || method == Bytes{'A', 'P', 'P', 'L', 'Y', '\n'}, "Unknown method");
        r.step = Step::Signature;
        auto boot = uke::offline::read("/proc/sys/kernel/random/boot_id", 64);
        auto message = approval(root.fd, raw, uke::offline::trim(boot), r.resume);
        const File keyFile("/etc/uke-provision.pem");
        struct stat st{};
        require(!fstat(keyFile.fd, &st) && S_ISREG(st.st_mode) && st.st_uid == 0 &&
                    !(st.st_mode & 022) && st.st_size > 0 && st.st_size <= 4096,
                "Untrusted provisioner");
        std::unique_ptr<BIO, decltype(&BIO_free)> pem(BIO_new_fd(keyFile.fd, BIO_NOCLOSE),
                                                      BIO_free);
        require(bool(pem), "Missing provisioning key");
        std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key(
            PEM_read_bio_PUBKEY(pem.get(), nullptr, nullptr, nullptr), EVP_PKEY_free);
        verifySignature(key.get(), message, member(root.fd, "approval.sig", 64));
        r.seal = digest(Bytes(message.begin(), message.end()));
        r.step = Step::Layout;
        const auto packet =
            previous ? parse_packet(raw, digest(raw), typed) : decode_packet(raw, digest(raw));
        matchPlan(packet, mode, s);
        auto stock = check_snapshot(packet.stock, packet.disk);
        for (unsigned i = 0; i < stock.entries; ++i) {
            auto entry = entry_at(packet.stock, i);
            if (!has_name(entry, "userdata"))
                continue;
            r.begin = entry_value(entry, 32) * packet.disk.sector;
            r.size = (entry_value(entry, 40) + 1) * packet.disk.sector - r.begin;
        }
        require(r.size == 0x73d7700000ULL || r.size == 0x37d7700000ULL || r.size == 0x1a767fb000ULL,
                "Unknown Uke stock geometry");
        r.step = Step::Backup;
        verifyBackup(root.fd, packet);
        if (previous) {
            require(previous->step == Step::Ready && previous->seal == r.seal &&
                        typed == phrase(mode),
                    "Fresh review and destructive confirmation required");
        }
        r.step = Step::Device;
        require(gate(63), "Authenticated offline handoff required");
        auto parent = userdata_lun();
        const auto node = fs::path("/dev") / parent.filename();
        File readOnly(node, O_RDONLY | O_EXCL);
        targetCheck(readOnly.fd, parent, packet);
        verify_preimage(readOnly.fd, packet.before, packet.target, packet.disk, r.resume);
        r.step = Step::Android;
        const auto misc = android_extent(packet, "misc", 4 * mib);
        verify_misc(readOnly.fd, misc);
        verify_metadata(readOnly.fd, android_extent(packet, "metadata", 64 * mib));
        verify_misc(readOnly.fd, misc);
        if (!previous) {
            r.step = Step::Ready;
            return r;
        }
        r.step = Step::Busy;
        // Release only this read claim. Recheck identity and all affected
        // regions under the exclusive writer before even the first write.
        readOnly.closeNow();
        const File writer(node, O_RDWR | O_EXCL);
        targetCheck(writer.fd, parent, packet);
        verify_preimage(writer.fd, packet.before, packet.target, packet.disk, r.resume);
        verify_misc(writer.fd, misc);
        verify_metadata(writer.fd, android_extent(packet, "metadata", 64 * mib));
        verify_misc(writer.fd, misc);
        verifyExternal(root.fd);
        verifyBackup(root.fd, packet);
        require(member(root.fd, "method", 7) == method &&
                    approval(root.fd, member(root.fd, "transaction.gpt", max_packet_size),
                             uke::offline::trim(boot), r.resume) == message &&
                    checkProfile(trial) && power(),
                "Stale inputs");
        require(gate(64), "Expired handoff");
        r.step = Step::Write;
        commit_gpt(writer.fd, packet.stock, packet.before, packet.target, packet.disk,
                   packet.action, r.resume);
        r.step = Step::Done;
    } catch (...) {
    }
    return r;
}
} // namespace grafit::disk
#include "grafit_layout.hpp"
