// SPDX-License-Identifier: MIT
// Installed at Fedora's init path in a disposable test-signed ext4 capsule.
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <linux/magic.h>
#include <linux/reboot.h>
#include <string_view>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/sysmacros.h>
#include <unistd.h>

namespace {
bool has_filesystem(const char* path, long expected) {
    struct statfs status{};
    return !statfs(path, &status) && status.f_type == expected;
}

bool verified_root() {
    struct stat status{};
    struct statvfs filesystem{};
    if (stat("/", &status) || statvfs("/", &filesystem) || !(filesystem.f_flag & ST_RDONLY)) return false;
    char path[96]{};
    std::snprintf(path, sizeof(path), "/sys/dev/block/%u:%u/dm/uuid", major(status.st_dev), minor(status.st_dev));
    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char uuid[128]{};
    const auto count = read(fd, uuid, sizeof(uuid));
    close(fd);
    if (count <= 1) return false;
    const std::string_view identity(uuid, static_cast<size_t>(count));
    return identity.starts_with("UKE-AXION-RESCUE-") && identity.ends_with("-root\n");
}
}

int main(int argc, char** argv) {
    if (getpid() != 1) return 2;
    const bool passed = argc == 2 && std::string_view(argv[1]) == "--unit=rescue.target" &&
        has_filesystem("/", EXT4_SUPER_MAGIC) && verified_root() &&
        has_filesystem("/dev", TMPFS_MAGIC) && has_filesystem("/proc", PROC_SUPER_MAGIC) &&
        has_filesystem("/sys", SYSFS_MAGIC) && has_filesystem("/run", TMPFS_MAGIC) &&
        !access("/.uke-rescue-init-fixture", F_OK) && access("/.uke-old-initrd-proof", F_OK) && errno == ENOENT;
    std::puts(passed ? "UKE_AXION_RESCUE_VM_PID1_HANDOFF_PASSED" : "UKE_AXION_RESCUE_VM_PID1_HANDOFF_FAILED");
    std::fflush(nullptr);
    reboot(LINUX_REBOOT_CMD_POWER_OFF);
    return 1;
}
