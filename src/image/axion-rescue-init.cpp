// SPDX-License-Identifier: MIT
// Entry point for an explicitly selected and enrolled recovery initramfs.
#include "axion-rescue-mapper.hpp"
#include <array>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <fcntl.h>
#include <libdevmapper.h>
#include <linux/magic.h>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <system_error>
#include <unistd.h>

namespace {
using namespace uke::protected_boot;
#ifdef UKE_FEDORA_RESCUE_INIT
constexpr std::string_view enrollment_dir = "/usr/lib/uke-fedora-rescue/";
#ifdef UKE_FEDORA_USB_RESCUE_INIT
constexpr auto metadata_domain = MetadataDomain::fedora_usb_rescue;
constexpr auto validate_manifest = validate_fedora_usb_rescue_manifest;
constexpr auto mount_rescue = mount_fedora_rescue_usb;
#else
constexpr auto metadata_domain = MetadataDomain::fedora_rescue;
constexpr auto mount_rescue = mount_fedora_rescue;
auto validate_manifest(const VerifiedCohortBytes& bytes, const ImmutableKernelContext& kernel) {
    return validate_fedora_rescue_manifest(bytes, kernel);
}
#endif
constexpr auto rejection = "UKE_FEDORA_RESCUE_REJECTED";
constexpr auto context_mismatch = "Fedora rescue requires matching PID 1 kernel context";
#else
constexpr std::string_view enrollment_dir = "/usr/lib/uke-axion-rescue/";
constexpr auto metadata_domain = MetadataDomain::axion_rescue;
constexpr auto mount_rescue = mount_axion_rescue;
constexpr auto rejection = "UKE_AXION_RESCUE_REJECTED";
constexpr auto context_mismatch = "AxionOS rescue requires matching PID 1 kernel context";
auto validate_manifest(const VerifiedCohortBytes& bytes, const ImmutableKernelContext& kernel) {
    return validate_axion_rescue_manifest(bytes, kernel);
}
#endif

void require_dir(const char* path) {
    if (mkdir(path, 0755) && errno != EEXIST)
        throw std::system_error(errno, std::generic_category(), path);
    struct stat state{};
    if (lstat(path, &state) || !S_ISDIR(state.st_mode) || state.st_uid || (state.st_mode & 0022))
        throw std::runtime_error(std::string("untrusted recovery mountpoint: ") + path);
}

class EarlyMounts {
public:
    EarlyMounts() = default;
    EarlyMounts(const EarlyMounts&) = delete;
    EarlyMounts& operator=(const EarlyMounts&) = delete;
    ~EarlyMounts() {
        // Device-mapper caches its control descriptor under the private /dev.
        dm_lib_release();
        while (count_) {
            const auto* path = owned_[--count_];
            if (umount(path)) std::fprintf(stderr, "UKE_AXION_RESCUE_CLEANUP_FAILED %s\n", path);
        }
    }

    void prepare() {
        constexpr auto restricted = MS_NOSUID | MS_NOEXEC | MS_NODEV;
        require_dir("/sysroot");
        attach("proc", "/proc", PROC_SUPER_MAGIC, restricted);
        attach("sysfs", "/sys", SYSFS_MAGIC, restricted);
        attach("devtmpfs", "/dev", TMPFS_MAGIC, MS_NOSUID | MS_NOEXEC, "mode=0755");
        attach("tmpfs", "/run", TMPFS_MAGIC, MS_NOSUID | MS_NODEV, "mode=0755");
    }

private:
    void attach(const char* type, const char* path, long magic, unsigned long flags,
                const char* data = nullptr) {
        require_dir(path);
        struct statx root{}, existing{};
        constexpr auto no_follow = AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT;
        if (statx(AT_FDCWD, "/", no_follow, STATX_MNT_ID, &root) ||
            statx(AT_FDCWD, path, no_follow, STATX_MNT_ID, &existing) ||
            !(root.stx_mask & existing.stx_mask & STATX_MNT_ID) || root.stx_mnt_id != existing.stx_mnt_id)
            throw std::runtime_error(std::string("recovery mountpoint already occupied: ") + path);
        if (mount(type, path, type, flags, data))
            throw std::system_error(errno, std::generic_category(), path);
        owned_[count_++] = path;
        struct statfs mounted{};
        if (statfs(path, &mounted) || mounted.f_type != magic)
            throw std::runtime_error(std::string("unexpected recovery mount type: ") + path);
    }

    std::array<const char*, 4> owned_{};
    size_t count_{};
};

void load_module(const std::string& name) {
    const auto path = std::string(enrollment_dir) + "modules/" + name;
    const int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) throw std::system_error(errno, std::generic_category(), name);
    struct stat state{};
    const bool trusted = !fstat(fd, &state) && S_ISREG(state.st_mode) &&
                         state.st_uid == 0 && !(state.st_mode & 0022);
    const auto result = trusted ? syscall(SYS_finit_module, fd, "", 0) : -1;
    const int failure = errno;
    close(fd);
    if (!trusted) throw std::runtime_error("untrusted recovery module: " + name);
    if (result && failure != EEXIST) throw std::system_error(failure, std::generic_category(), name);
}

#ifndef UKE_FEDORA_USB_RESCUE_INIT
PhysicalBootDevices wait_for_storage() {
    using Clock = std::chrono::steady_clock;
    const auto deadline = Clock::now() + std::chrono::seconds(20);
    for (;;) {
        try {
            return open_physical_boot_devices();
        } catch (const std::runtime_error&) {
            if (Clock::now() >= deadline) throw;
            sleep(1);
        }
    }
}
#endif

std::vector<unsigned char> input(std::string_view name, size_t limit) {
    return read_cohort_metadata_file(std::string(enrollment_dir) + std::string(name), limit);
}

void load_modules() {
    // The builder stages raw modules in kernel dependency order. The
    // kernel verifies every module signature during finit_module.
#ifdef UKE_FEDORA_USB_RESCUE_INIT
    for (const auto* name : {"dm-mod.ko", "dm-bufio.ko", "dm-verity.ko"}) load_module(name);
    const auto list = input("modules.usb", 4096);
    std::string_view names(reinterpret_cast<const char*>(list.data()), list.size());
    if (names.empty()) throw std::runtime_error("USB rescue modules are missing");
    while (!names.empty()) {
        const auto end = names.find('\n');
        const auto name = names.substr(0, end);
        if (end == names.npos || name.size() > 128 || !name.ends_with(".ko") ||
            name.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != name.npos)
            throw std::runtime_error("invalid USB rescue module list");
        load_module(std::string(name));
        names.remove_prefix(end + 1);
    }
#else
    for (const auto* name : {"phy-qcom-qmp-ufs.ko", "qcom_ice.ko", "ufs-qcom.ko",
                             "dm-mod.ko", "dm-bufio.ko", "dm-verity.ko"}) load_module(name);
#endif
}

std::string field(std::string_view& policy, std::string_view prefix) {
    const auto end = policy.find('\n');
    if (end == policy.npos || end <= prefix.size() || !policy.starts_with(prefix))
        throw std::runtime_error("invalid embedded recovery policy");
    const auto value = policy.substr(prefix.size(), end - prefix.size());
    policy.remove_prefix(end + 1);
    return std::string(value);
}
}

int main(int argc, char**) {
    struct statfs fs{};
    if (argc != 1 || getpid() != 1 || geteuid() != 0 || statfs("/", &fs) ||
        (fs.f_type != RAMFS_MAGIC && fs.f_type != TMPFS_MAGIC)) return 2;
    try {
        const auto settings = input("policy", 512);
        std::string_view policy(reinterpret_cast<const char*>(settings.data()), settings.size());
        if (field(policy, "schema_version=") != "1") throw std::runtime_error("unknown recovery policy version");
        ImmutableKernelContext kernel{field(policy, "cohort_id="), field(policy, "kernel_release="),
                                      field(policy, "kernel_source_commit=")};
        const auto pin = field(policy, "signer_spki_sha256=");
        if (!policy.empty()) throw std::runtime_error("extra embedded recovery policy fields");
        struct utsname running{};
        if (uname(&running) || kernel.kernel_release != running.release)
            throw std::runtime_error(context_mismatch);
        const auto pubkey = input("key.pub", 8192);
        const auto manifest = input("manifest.bytes", 65536);
        const auto signature = input("manifest.sig", 512);
        const auto signed_bytes = verify_cohort_signature_bytes(pubkey, pin, manifest, signature,
                                                                metadata_domain);
        const auto proof = validate_manifest(signed_bytes, kernel);
        EarlyMounts mounts;
        mounts.prepare();
        load_modules();
#ifdef UKE_FEDORA_USB_RESCUE_INIT
        auto rescue = mount_rescue(proof);
#else
        const auto physical = wait_for_storage();
        auto rescue = mount_rescue(physical, proof);
#endif
        dm_lib_release();
        rescue.enter();
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s: %s\n", rejection, error.what());
        return 1;
    }
}
