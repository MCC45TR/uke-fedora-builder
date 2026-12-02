// SPDX-License-Identifier: MIT
// PID 1 for a RAM-only guest with no enrolled modules.
#define main axion_rescue_entry
#include "../src/image/axion-rescue-init.cpp"
#undef main
#include <sys/reboot.h>

namespace {
uint64_t mount_id(const char* path) {
    struct statx state{};
    if (statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, STATX_MNT_ID, &state) || !(state.stx_mask & STATX_MNT_ID))
        throw std::runtime_error("missing mount identity");
    return state.stx_mnt_id;
}
}

int main() {
    if (getpid() != 1) return 2;
    try {
        constexpr std::array paths{"/proc", "/sys", "/dev", "/run"};
        const auto initial = mount_id("/");
        {
            EarlyMounts mounts;
            mounts.prepare();
            for (const auto* path : paths)
                if (mount_id(path) == initial)
                    throw std::runtime_error(std::string("missing boot mount ") + path);
            try {
                load_modules();
                throw std::runtime_error("missing module accepted");
            } catch (const std::system_error& error) {
                if (error.code().value() != ENOENT ||
                    !std::string_view(error.what()).starts_with("phy-qcom-qmp-ufs.ko:")) throw;
            }
        }
        for (const auto* path : paths)
            if (mount_id(path) != initial)
                throw std::runtime_error(std::string("boot mount leaked ") + path);
        if (mount("sysfs", "/sys", "sysfs", MS_NODEV | MS_NOSUID | MS_NOEXEC, nullptr))
            throw std::runtime_error("cannot install foreign mount");
        const auto foreign = mount_id("/sys");
        try {
            EarlyMounts mounts;
            mounts.prepare();
            throw std::logic_error("foreign sysfs replaced");
        } catch (const std::runtime_error& error) {
            if (std::string_view(error.what()) != "recovery mountpoint already occupied: /sys") throw;
        }
        if (mount_id("/proc") != initial || mount_id("/sys") != foreign || umount("/sys"))
            throw std::runtime_error("foreign mount lost or earlier mount leaked");
        std::puts("UKE_AXION_RESCUE_EARLY_MOUNTS_PASSED");
        std::fflush(stdout);
        return reboot(RB_POWER_OFF);
    } catch (const std::exception& error) {
        std::fprintf(stderr, "UKE_AXION_RESCUE_EARLY_MOUNTS_FAILED: %s\n", error.what());
        return 1;
    }
}
