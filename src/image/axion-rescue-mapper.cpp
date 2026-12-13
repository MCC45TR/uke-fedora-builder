// SPDX-License-Identifier: MIT
#include "axion-rescue-mapper.hpp"
#include "axion-rescue-layout.hpp"
#include <array>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <filesystem>
#include <libdevmapper.h>
#include <linux/fs.h>
#include <linux/magic.h>
#include <linux/openat2.h>
#include <openssl/rand.h>
#include <optional>
#include <stdexcept>
#include <string_view>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <utility>

namespace uke::protected_boot {
namespace detail {
constexpr uint64_t sector_bytes = 512;
constexpr uint64_t block_bytes = 4096;

void require(bool condition, const char* reason) {
    if (!condition) throw std::runtime_error(reason);
}

std::string device_number(dev_t device) {
    return std::to_string(major(device)) + ':' + std::to_string(minor(device));
}

std::string make_id() {
    std::array<unsigned char, 16> bytes{};
    require(RAND_bytes(bytes.data(), bytes.size()) == 1, "cannot obtain rescue map UUID");
    std::string result = "UKE-AXION-RESCUE-";
    for (const auto byte : bytes) {
        constexpr char hex[] = "0123456789abcdef";
        result += hex[byte >> 4];
        result += hex[byte & 15];
    }
    return result;
}

using Task = std::unique_ptr<dm_task, decltype(&dm_task_destroy)>;
Task new_task(int command, const std::string& uuid) {
    Task task(dm_task_create(command), dm_task_destroy);
    require(task && dm_task_set_uuid(task.get(), uuid.c_str()), "cannot initialize rescue map task");
    return task;
}

bool matches(const char* actual, const std::string& expected) {
    return actual && std::string_view(actual) == expected;
}

struct Target {
    uint64_t sectors;
    const char* type;
    std::string parameters;
};

template <class Extent>
Target linear_target(dev_t super, const Extent& extent) {
    return {extent.sectors, "linear", device_number(super) + ' ' + std::to_string(extent.start_sector)};
}

Target verity_target(dev_t parent, const RescueVerityParameters& verity) {
    const auto backing = device_number(parent);
    return {verity.data_blocks * (block_bytes / sector_bytes), "verity", "1 " + backing + ' ' + backing +
        " 4096 4096 " + std::to_string(verity.data_blocks) + ' ' + std::to_string(verity.hash_start_blocks) +
        " sha256 " + verity.root_sha256 + ' ' + verity.salt};
}

class KernelMap {
public:
    KernelMap(const char* name, std::string uuid) : name_(name), uuid_(std::move(uuid)) {}
    KernelMap(const KernelMap&) = delete;
    KernelMap& operator=(const KernelMap&) = delete;
    ~KernelMap() {
        if (!attempted_) return;
        try {
            auto status = new_task(DM_DEVICE_INFO, uuid_);
            dm_info info{};
            require(dm_task_run(status.get()) && dm_task_get_info(status.get(), &info),
                    "cannot query owned map before removal");
            if (!info.exists) return;
            require(matches(dm_task_get_uuid(status.get()), uuid_), "rescue map UUID changed");
            auto remove = new_task(DM_DEVICE_REMOVE, uuid_);
            require(dm_task_retry_remove(remove.get()) && dm_task_run(remove.get()),
                    "cannot remove owned map");
        } catch (const std::exception& error) {
            std::fprintf(stderr, "UKE_AXION_RESCUE_CLEANUP_FAILED %s: %s\n", uuid_.c_str(), error.what());
        }
    }

    dev_t load(const Target& target) {
        auto create = new_task(DM_DEVICE_CREATE, uuid_);
        require(dm_task_set_name(create.get(), name_.c_str()) && dm_task_set_ro(create.get()) &&
                dm_task_set_add_node(create.get(), DM_ADD_NODE_ON_RESUME), "cannot prepare rescue map");
        // A failed call may already have created the kernel object. All
        // subsequent ioctls select the unique UUID, including rollback.
        attempted_ = true;
        require(dm_task_run(create.get()), "cannot create rescue map");

        auto reload = new_task(DM_DEVICE_RELOAD, uuid_);
        require(dm_task_set_ro(reload.get()) &&
                dm_task_add_target(reload.get(), 0, target.sectors, target.type, target.parameters.c_str()) &&
                dm_task_run(reload.get()), "cannot load read-only rescue table");

        auto resume = new_task(DM_DEVICE_RESUME, uuid_);
        require(dm_task_set_ro(resume.get()) && dm_task_set_mode(resume.get(), 0600) &&
                dm_task_run(resume.get()), "cannot activate rescue map");
        return verify_table(target);
    }

private:
    dev_t verify_table(const Target& expected) const {
        auto table = new_task(DM_DEVICE_TABLE, uuid_);
        dm_info info{};
        require(dm_task_run(table.get()) && dm_task_get_info(table.get(), &info) && info.exists &&
                info.read_only && info.live_table && !info.suspended && !info.internal_suspend &&
                !info.deferred_remove && !info.inactive_table && info.target_count == 1 && info.major &&
                matches(dm_task_get_uuid(table.get()), uuid_) && matches(dm_task_get_name(table.get()), name_),
                "rescue map has unexpected kernel state");
        uint64_t start = 0, sectors = 0;
        char *type = nullptr, *parameters = nullptr;
        auto next = dm_get_next_target(table.get(), nullptr, &start, &sectors, &type, &parameters);
        require(!next && !start && sectors == expected.sectors && type &&
                std::string_view(type) == expected.type && matches(parameters, expected.parameters),
                "rescue map table differs from authenticated parameters");
        return makedev(info.major, info.minor);
    }

    std::string name_, uuid_;
    bool attempted_ = false;
};

void verify_root_fd(int fd, dev_t device, uint64_t data_bytes) {
    struct stat state{};
    int read_only = 0;
    uint64_t size = 0;
    require(fd >= 0 && !fstat(fd, &state) && S_ISBLK(state.st_mode) && state.st_rdev == device &&
            !ioctl(fd, BLKROGET, &read_only) && read_only == 1 &&
            !ioctl(fd, BLKGETSIZE64, &size) && size == data_bytes, "unexpected rescue root block device");
    alignas(block_bytes) std::array<unsigned char, block_bytes> probe{};
    require(pread(fd, probe.data(), probe.size(), 0) == static_cast<ssize_t>(probe.size()),
            "first rescue block failed verity read");
}

struct RescueMaps {
    explicit RescueMaps(const std::string& id)
        : linear("uke-axion-rescue-container", id + "-container"), root("uke-axion-rescue", id + "-root") {}
    ~RescueMaps() { if (fd >= 0) close(fd); }

    template <class Proof>
    void load(dev_t super, const Proof& proof) {
        load(linear_target(super, proof.extent()), proof.verity());
    }

    void load(const Target& container, const RescueVerityParameters& verity) {
        const auto backing = linear.load(container);
        const auto device = root.load(verity_target(backing, verity));
        // The devtmpfs node is checked against the verified kernel major:minor;
        // it does not depend on udev populating the /dev/mapper aliases first.
        const auto dev = "/dev/dm-" + std::to_string(minor(device));
        fd = open(dev.c_str(), O_RDONLY | O_DIRECT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
        verify_root_fd(fd, device, verity.data_blocks * block_bytes);
    }

    KernelMap linear, root;
    int fd = -1;
};

struct UsbDisk {
    dev_t device;
    uint64_t sequence;
    bool operator==(const UsbDisk&) const = default;
};

bool usb_storage(const std::filesystem::path& device) {
    namespace fs = std::filesystem;
    for (auto path = device; path.string().starts_with("/sys/devices/"); path = path.parent_path()) {
        std::error_code error;
        if (fs::canonical(path / "subsystem", error) == "/sys/bus/usb") return true;
    }
    return false;
}

std::optional<UsbDisk> read_usb_disk(uint64_t sectors) {
    namespace fs = std::filesystem;
    std::optional<UsbDisk> selected;
    for (const auto& entry : fs::directory_iterator("/sys/block")) {
        std::error_code error;
        const auto sysfs = fs::canonical(entry.path(), error);
        if (error || !usb_storage(sysfs)) continue;

        const auto block = fs::path("/dev") / entry.path().filename();
        const int fd = open(block.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0 && errno == ENOENT) continue;
        require(fd >= 0, "cannot open USB rescue device");
        struct stat state{};
        UsbDisk disk{};
        uint64_t capacity = 0;
        int logical = 0;
        const bool observed = !fstat(fd, &state) && S_ISBLK(state.st_mode) &&
                              !ioctl(fd, BLKGETSIZE64, &capacity) &&
                              !ioctl(fd, BLKSSZGET, &logical) &&
                              !ioctl(fd, BLKGETDISKSEQ, &disk.sequence);
        close(fd);
        require(observed, "cannot measure USB rescue device");

        disk.device = state.st_rdev;
        const auto binding = fs::canonical(fs::path("/sys/dev/block") / device_number(disk.device), error);
        require(!error && binding == sysfs, "USB rescue device binding changed");
        if (sectors > capacity / sector_bytes) continue;
        require(disk.sequence != 0 && (logical == 512 || logical == 4096), "unsupported USB rescue geometry");
        require(!selected, "ambiguous USB rescue device");
        selected = disk;
    }
    return selected;
}

class MountedRoot {
public:
    MountedRoot() = default;
    MountedRoot(const MountedRoot&) = delete;
    MountedRoot& operator=(const MountedRoot&) = delete;
    ~MountedRoot() {
        if (mounted_ && umount(MountedAxionRescue::path))
            std::fputs("UKE_AXION_RESCUE_CLEANUP_FAILED root unmount\n", stderr);
    }

    void attach(int device) {
        constexpr char label[16] = "FEDORA_RESCUE";
        alignas(block_bytes) std::array<unsigned char, block_bytes> header{};
        struct stat block{};
        require(!mounted_ && !fstat(device, &block) && S_ISBLK(block.st_mode) &&
                pread(device, header.data(), header.size(), 0) == static_cast<ssize_t>(header.size()) &&
                header[1080] == 0x53 && header[1081] == 0xef && !std::memcmp(header.data() + 1144, label, sizeof(label)),
                "verified device has no Fedora rescue ext4 superblock");
        struct statfs initramfs{};
        require(!statfs("/", &initramfs) && (initramfs.f_type == RAMFS_MAGIC || initramfs.f_type == TMPFS_MAGIC),
                "AxionOS rescue requires the initial ramdisk root");

        // Both directories must belong to the initial root mount. An existing
        // mount at /sysroot belongs to the caller and is never replaced.
        struct statx initial{}, target{};
        constexpr int direction = AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT;
        require(!statx(AT_FDCWD, "/", direction, STATX_MNT_ID, &initial) && (initial.stx_mask & STATX_MNT_ID),
                "cannot identify the initial mount");
        auto dir = open_root();
        require(!statx(dirfd(dir.get()), "", AT_EMPTY_PATH, STATX_MNT_ID, &target) &&
                (target.stx_mask & STATX_MNT_ID) && target.stx_mnt_id == initial.stx_mnt_id,
                "rescue target is already mounted");
        for (;;) {
            errno = 0;
            const auto* entry = readdir(dir.get());
            if (!entry) { require(!errno, "cannot read rescue target"); break; }
            const std::string_view name(entry->d_name);
            require(name == "." || name == "..", "rescue target is not empty");
        }
        dir.reset();

        const auto source = "/proc/self/fd/" + std::to_string(device);
        require(!mount(source.c_str(), MountedAxionRescue::path, "ext4", MS_RDONLY | MS_NOSUID | MS_NODEV, "noload"),
                "cannot mount verified Fedora rescue");
        mounted_ = true;
        verified_dev_ = block.st_rdev;
        const auto root = verified_root();
        const auto how = open_how{.flags = O_PATH | O_CLOEXEC, .mode = 0,
            .resolve = RESOLVE_IN_ROOT | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_XDEV};
        const auto init = static_cast<int>(syscall(SYS_openat2, dirfd(root.get()), "usr/lib/systemd/systemd", &how, sizeof(how)));
        require(init >= 0, "verified root has no Fedora init");
        struct stat program{};
        const bool executable = !fstat(init, &program) && S_ISREG(program.st_mode) && (program.st_mode & 0111);
        close(init);
        require(executable, "verified Fedora init is not executable");
    }

    void verify_linux_profile(std::string_view profile = "linux\n") {
        const auto root = verified_root();
        const auto how = open_how{.flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK, .mode = 0,
            .resolve = RESOLVE_IN_ROOT | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV};
        const auto file = static_cast<int>(syscall(SYS_openat2, dirfd(root.get()),
            "usr/libexec/uke-rescue/credential-source", &how, sizeof(how)));
        require(file >= 0, "verified root has no dedicated Fedora profile");
        struct stat state{};
        std::array<char, sizeof("usb-console\n") - 1> value{};
        const bool valid = !fstat(file, &state) && state.st_mode == (S_IFREG | 0444) && !state.st_uid &&
            !state.st_gid && state.st_nlink == 1 && profile.size() <= value.size() &&
            state.st_size == static_cast<off_t>(profile.size()) &&
            pread(file, value.data(), profile.size(), 0) == static_cast<ssize_t>(profile.size()) &&
            std::string_view(value.data(), profile.size()) == profile;
        close(file);
        require(valid, "verified root has an invalid dedicated Fedora profile");
    }

    [[noreturn]] void enter() {
        struct statfs initramfs{};
        require(getpid() == 1 && !statfs("/", &initramfs) &&
                (initramfs.f_type == RAMFS_MAGIC || initramfs.f_type == TMPFS_MAGIC),
                "AxionOS rescue handoff requires PID 1 in the initial ramdisk");
        const auto root = verified_root();
        struct statx initial{};
        require(!statx(AT_FDCWD, "/", AT_NO_AUTOMOUNT, STATX_MNT_ID, &initial) && (initial.stx_mask & STATX_MNT_ID),
                "cannot identify the initial mount");
        for (const char* path : {"/dev", "/proc", "/sys", "/run"}) {
            struct statx source{};
            require(!statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT, STATX_MNT_ID | STATX_TYPE, &source) &&
                    (source.stx_mask & (STATX_MNT_ID | STATX_TYPE)) == (STATX_MNT_ID | STATX_TYPE) &&
                    S_ISDIR(source.stx_mode) && source.stx_mnt_id != initial.stx_mnt_id,
                    "required initramfs mount is absent");
            const int target = openat(dirfd(root.get()), path + 1, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            require(target >= 0, "verified Fedora root lacks a mount directory");
            close(target);
        }

        constexpr char program[] = "/usr/bin/switch_root";
        const auto how = open_how{.flags = O_PATH | O_CLOEXEC, .mode = 0,
            .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS};
        const auto handoff_fd = static_cast<int>(syscall(SYS_openat2, AT_FDCWD, program, &how, sizeof(how)));
        require(handoff_fd >= 0, "initramfs lacks util-linux switch_root");
        struct stat binary{};
        if (fstat(handoff_fd, &binary) || !S_ISREG(binary.st_mode) || !(binary.st_mode & 0111) ||
            binary.st_uid || (binary.st_mode & 0022)) {
            close(handoff_fd);
            throw std::runtime_error("initramfs switch_root has unexpected permissions");
        }
        char arg0[] = "switch_root", arg1[] = "/sysroot", arg2[] = "/usr/lib/systemd/systemd";
        char target[] = "--unit=rescue.target", path[] = "PATH=/usr/sbin:/usr/bin:/sbin:/bin";
        char* const args[]{arg0, arg1, arg2, target, nullptr};
        char* const env[]{path, nullptr};
        syscall(SYS_execveat, handoff_fd, "", args, env, AT_EMPTY_PATH);
        close(handoff_fd);
        throw std::runtime_error("cannot exec Fedora recovery handoff");
    }

private:
    static constexpr auto close_directory = [](DIR* dir) { closedir(dir); };
    using Dir = std::unique_ptr<DIR, decltype(close_directory)>;
    Dir open_root() {
        const int fd = open(MountedAxionRescue::path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        require(fd >= 0, "cannot open rescue target");
        Dir dir(fdopendir(fd));
        if (!dir) close(fd);
        require(static_cast<bool>(dir), "cannot read rescue target directory");
        return dir;
    }

    Dir verified_root() {
        require(mounted_, "rescue root is not mounted");
        auto root = open_root();
        struct stat mounted{};
        struct statvfs fs{};
        constexpr auto flags = ST_RDONLY | ST_NOSUID | ST_NODEV;
        require(!fstat(dirfd(root.get()), &mounted) && mounted.st_dev == verified_dev_ &&
                !fstatvfs(dirfd(root.get()), &fs) && (fs.f_flag & flags) == flags,
                "rescue root lost its verified read-only mount");
        return root;
    }

    bool mounted_ = false;
    dev_t verified_dev_ = 0;
};
}

struct MappedAxionRescue::State : detail::RescueMaps {
    using RescueMaps::RescueMaps;
};

MappedAxionRescue::MappedAxionRescue(std::unique_ptr<State> state) : state_(std::move(state)) {}
MappedAxionRescue::~MappedAxionRescue() = default;
MappedAxionRescue::MappedAxionRescue(MappedAxionRescue&&) noexcept = default;
MappedAxionRescue& MappedAxionRescue::operator=(MappedAxionRescue&&) noexcept = default;
int MappedAxionRescue::fd() const noexcept { return state_ ? state_->fd : -1; }

namespace detail {
template <class State, class Proof, class Inspect>
std::unique_ptr<State> map_rescue(const PhysicalBootDevices& physical, const Proof& proof, Inspect inspect) {
    const auto& extent = proof.extent();
    const auto recheck = [&] {
        physical.revalidate();
        const auto& super = physical.partitions()[static_cast<size_t>(PhysicalRole::Super)];
        detail::require(super.capacity_bytes == extent.super_bytes && super.logical_bytes == extent.logical_block_bytes &&
                        inspect(physical.super_fd(), extent.sectors * detail::sector_bytes) == extent,
                        "physical rescue extent changed");
        return static_cast<dev_t>(super.device_number);
    };
    const auto super = recheck();
    auto state = std::make_unique<State>(detail::make_id());
    state->load(super, proof);
    detail::require(recheck() == super, "physical Super device changed");
    return state;
}
}

MappedAxionRescue map_axion_rescue(const PhysicalBootDevices& physical, const ValidatedAxionRescue& proof) {
    return MappedAxionRescue(detail::map_rescue<MappedAxionRescue::State>(physical, proof, inspect_axion_rescue_extent));
}

MappedAxionRescue map_fedora_rescue(const PhysicalBootDevices& physical, const ValidatedFedoraRescue& proof) {
    return MappedAxionRescue(detail::map_rescue<MappedAxionRescue::State>(physical, proof, inspect_fedora_rescue_extent));
}

MappedAxionRescue map_fedora_rescue_usb(const ValidatedFedoraUsbRescue& proof) {
    const auto sectors = proof.container_bytes() / detail::sector_bytes;
    using Clock = std::chrono::steady_clock;
    const auto deadline = Clock::now() + std::chrono::seconds(20);
    auto disk = detail::read_usb_disk(sectors);
    while (!disk && Clock::now() < deadline) {
        sleep(1);
        disk = detail::read_usb_disk(sectors);
    }
    detail::require(disk.has_value(), "no USB rescue device");
    auto state = std::make_unique<MappedAxionRescue::State>(detail::make_id());
    state->load(detail::Target{sectors, "linear", detail::device_number(disk->device) + " 0"}, proof.verity());
    detail::require(detail::read_usb_disk(sectors) == disk, "USB rescue device changed");
    return MappedAxionRescue(std::move(state));
}

struct MountedAxionRescue::State {
    explicit State(MappedAxionRescue mapped, std::string_view profile = "linux\n") : mapping(std::move(mapped)) {
        root.attach(mapping.fd());
        root.verify_linux_profile(profile);
    }
    MappedAxionRescue mapping;
    detail::MountedRoot root;
};

MountedAxionRescue::MountedAxionRescue(std::unique_ptr<State> state) : state_(std::move(state)) {}
MountedAxionRescue::~MountedAxionRescue() = default;
MountedAxionRescue::MountedAxionRescue(MountedAxionRescue&&) noexcept = default;
MountedAxionRescue& MountedAxionRescue::operator=(MountedAxionRescue&&) noexcept = default;

void MountedAxionRescue::enter() {
    detail::require(static_cast<bool>(state_), "AxionOS rescue has no mount owner");
    state_->root.enter();
}

MountedAxionRescue mount_axion_rescue(const PhysicalBootDevices& physical, const ValidatedAxionRescue& proof) {
    detail::require(getpid() == 1, "AxionOS rescue mount requires PID 1");
    return MountedAxionRescue(std::make_unique<MountedAxionRescue::State>(map_axion_rescue(physical, proof)));
}

MountedAxionRescue mount_fedora_rescue(const PhysicalBootDevices& physical, const ValidatedFedoraRescue& proof) {
    detail::require(getpid() == 1, "Fedora rescue mount requires PID 1");
    return MountedAxionRescue(std::make_unique<MountedAxionRescue::State>(map_fedora_rescue(physical, proof)));
}

MountedAxionRescue mount_fedora_rescue_usb(const ValidatedFedoraUsbRescue& proof) {
    detail::require(getpid() == 1, "Fedora USB rescue mount requires PID 1");
    return MountedAxionRescue(std::make_unique<MountedAxionRescue::State>(map_fedora_rescue_usb(proof), "usb-console\n"));
}
}
