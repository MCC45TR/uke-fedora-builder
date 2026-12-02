// SPDX-License-Identifier: MIT
// Init for a disposable QEMU guest with one read-only virtio Super fixture.
// Include the backend to exercise its real device-mapper calls without
// exposing a synthetic physical-device admission path in the API.
#include "../src/image/axion-rescue-mapper.cpp"
#include <fstream>
#include <linux/reboot.h>
#include <sys/reboot.h>
#include <type_traits>

using namespace uke::protected_boot;
using namespace uke::protected_boot::detail;
namespace {
ValidatedAxionRescue proof(const std::string& label, const std::string& pin,
                           const ObservedAxionRescueExtent& extent) {
    const ImmutableKernelContext context{"11111111111111111111111111111111", "7.3.7-8-unstable",
        "6a0174c48bfc0d1e772f5b8dde7d207133b573be"};
    const auto bytes = verify_cohort_signature("/fixture/key.pub", pin,
        "/fixture/" + label + ".bytes", "/fixture/" + label + ".sig", MetadataDomain::axion_rescue);
    const auto enrolled = validate_axion_rescue_manifest(bytes, context);
    require(enrolled.extent() == extent, "signed rescue manifest differs from the LP observation");
    return enrolled;
}

bool exists(const std::string& id) {
    auto task = new_task(DM_DEVICE_INFO, id);
    dm_info info{};
    require(dm_task_run(task.get()) && dm_task_get_info(task.get(), &info), "cannot query map UUID");
    return info.exists;
}

void exercise() {
    constexpr ObservedAxionRescueExtent extent{11274289152, 4096, 14897152, 2097152};
    std::ifstream pins("/fixture/pin");
    std::string pin;
    require(static_cast<bool>(pins >> pin), "cannot read fixture pin");
    struct stat source{};
    uint64_t capacity = 0;
    int block_size = 0, read_only = 0;
    const auto fixture = open("/dev/vda", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    require(fixture >= 0 && !fstat(fixture, &source) && S_ISBLK(source.st_mode) &&
            !ioctl(fixture, BLKGETSIZE64, &capacity) && capacity == extent.super_bytes &&
            !ioctl(fixture, BLKSSZGET, &block_size) && block_size == static_cast<int>(extent.logical_block_bytes) &&
            !ioctl(fixture, BLKROGET, &read_only) && read_only == 1, "missing read-only virtual Super fixture");
    const auto observed = inspect_axion_rescue_extent(fixture, extent.sectors * 512);
    require(observed == extent, "LP extent differs from the enrolled test geometry");
    close(fixture);
    const auto valid = proof("valid", pin, observed);
    const auto invalid = proof("invalid", pin, observed);

    const auto valid_id = make_id();
    {
        RescueMaps maps(valid_id);
        maps.load(source.st_rdev, valid);
        alignas(4096) std::array<unsigned char, 4096> buffer{};
        require(pread(maps.fd, buffer.data(), buffer.size(), 0) == 4096 &&
                buffer[1080] == 0x53 && buffer[1081] == 0xef, "verified ext4 superblock absent");
        require(pread(maps.fd, buffer.data(), buffer.size(), valid.verity().data_blocks * 4096) == 0,
                "verity hash tree exposed past root boundary");
        {
            MountedRoot root;
            root.attach(maps.fd);
            if (!access("/fixture/expect-dedicated", F_OK)) {
                root.verify_linux_profile();
                std::puts("UKE_AXION_RESCUE_VM_DEDICATED_PROFILE_PASSED");
            } else {
                try {
                    root.verify_linux_profile();
                    throw std::runtime_error("legacy rescue profile was accepted for AxionOS");
                } catch (const std::runtime_error& error) {
                    require(std::string_view(error.what()) == "verified root has no dedicated Fedora profile", error.what());
                }
            }
            const int probe = open("/sysroot/.uke-rescue-write-probe", O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
            const bool readonly = probe < 0 && errno == EROFS;
            if (probe >= 0) close(probe);
            require(readonly, "rescue mount allowed a write");
        }
        require(!mount("tmpfs", MountedAxionRescue::path, "tmpfs", MS_NOSUID | MS_NODEV, "size=64k"),
                "cannot prepare a foreign mount");
        try {
            MountedRoot root;
            root.attach(maps.fd);
            throw std::runtime_error("occupied rescue root was accepted");
        } catch (const std::runtime_error& error) {
            require(std::string_view(error.what()) == "rescue target is already mounted", error.what());
        }
        struct statfs foreign{};
        require(!statfs(MountedAxionRescue::path, &foreign) && foreign.f_type == TMPFS_MAGIC &&
                !umount(MountedAxionRescue::path), "foreign mount was not preserved");
    }
    require(!exists(valid_id + "-root") && !exists(valid_id + "-container"), "maps leaked after success");

    const auto invalid_id = make_id();
    try {
        RescueMaps maps(invalid_id);
        maps.load(source.st_rdev, invalid);
        throw std::runtime_error("wrong root was accepted");
    } catch (const std::runtime_error& error) {
        require(std::string_view(error.what()) == "first rescue block failed verity read", error.what());
    }
    require(!exists(invalid_id + "-root") && !exists(invalid_id + "-container"), "maps leaked after read failure");

    const auto foreign_id = make_id();
    const auto occupied_id = make_id();
    {
        KernelMap existing("uke-axion-rescue", foreign_id);
        existing.load(linear_target(source.st_rdev, extent));
        try {
            RescueMaps maps(occupied_id);
            maps.load(source.st_rdev, valid);
            throw std::runtime_error("occupied map name was accepted");
        } catch (const std::runtime_error& error) {
            require(std::string_view(error.what()) == "cannot create rescue map", error.what());
        }
        require(exists(foreign_id) && !exists(occupied_id + "-root") && !exists(occupied_id + "-container"),
                "name collision interfered with existing map or leaked a map");
    }
    require(!exists(foreign_id), "foreign fixture map survived teardown");

    if (!access("/fixture/expect-handoff", F_OK)) {
        const auto failed_id = make_id();
        constexpr auto program = "/usr/bin/switch_root";
        constexpr auto saved = "/usr/bin/switch_root.fixture";
        require(!rename(program, saved), "cannot prepare the missing switch_root control");
        try {
            RescueMaps maps(failed_id);
            maps.load(source.st_rdev, valid);
            MountedRoot root;
            root.attach(maps.fd);
            root.verify_linux_profile();
            root.enter();
        } catch (const std::runtime_error& error) {
            require(std::string_view(error.what()) == "initramfs lacks util-linux switch_root", error.what());
        }
        require(!rename(saved, program) && !exists(failed_id + "-root") && !exists(failed_id + "-container"),
                "missing switch_root control leaked an owned mapping");
        std::puts("UKE_AXION_RESCUE_VM_FAILED_HANDOFF_CLEANUP_PASSED");

        RescueMaps maps(make_id());
        maps.load(source.st_rdev, valid);
        MountedRoot root;
        root.attach(maps.fd);
        root.verify_linux_profile();
        std::puts("UKE_AXION_RESCUE_VM_ENTERING_VERIFIED_ROOT");
        std::fflush(nullptr);
        root.enter();
    }
}
}

int main() {
    static_assert(!std::is_default_constructible_v<ValidatedAxionRescue>);
    static_assert(!std::is_copy_assignable_v<ValidatedAxionRescue>);
    static_assert(!std::is_copy_constructible_v<MappedAxionRescue>);
    if (getpid() != 1) return 2;
    try {
        exercise();
        std::puts("UKE_AXION_RESCUE_VM_PASSED observed_lp verified_ext4 readonly_mount foreign_mount_preserved read_boundary wrong_root_rollback foreign_uuid_preserved");
    } catch (const std::exception& error) {
        std::fprintf(stderr, "UKE_AXION_RESCUE_VM_FAILED %s\n", error.what());
    }
    std::fflush(nullptr);
    reboot(LINUX_REBOOT_CMD_POWER_OFF);
    return 1;
}
