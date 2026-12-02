// SPDX-License-Identifier: MIT
#include "axion-rescue-mapper.hpp"
#include <array>
#include <cstdio>
#include <fcntl.h>
#include <libdevmapper.h>
#include <linux/fs.h>
#include <openssl/rand.h>
#include <stdexcept>
#include <string_view>
#include <sys/ioctl.h>
#include <sys/stat.h>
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

Target linear_target(dev_t super, const ObservedAxionRescueExtent& extent) {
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

    void load(dev_t super, const ValidatedAxionRescue& proof) {
        const auto backing = linear.load(linear_target(super, proof.extent()));
        const auto device = root.load(verity_target(backing, proof.verity()));
        // The devtmpfs node is checked against the verified kernel major:minor;
        // it does not depend on udev populating the /dev/mapper aliases first.
        const auto dev = "/dev/dm-" + std::to_string(minor(device));
        fd = open(dev.c_str(), O_RDONLY | O_DIRECT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
        verify_root_fd(fd, device, proof.verity().data_blocks * block_bytes);
    }

    KernelMap linear, root;
    int fd = -1;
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

MappedAxionRescue map_axion_rescue(const PhysicalBootDevices& physical, const ValidatedAxionRescue& proof,
                                  InspectAxionRescueExtent inspect) {
    const auto& extent = proof.extent();
    const auto recheck = [&] {
        physical.revalidate();
        const auto& super = physical.partitions()[static_cast<size_t>(PhysicalRole::Super)];
        detail::require(super.capacity_bytes == extent.super_bytes && super.logical_bytes == extent.logical_block_bytes &&
                        inspect && inspect(physical.super_fd(), extent.sectors * detail::sector_bytes) == extent,
                        "physical rescue extent changed");
        return static_cast<dev_t>(super.device_number);
    };
    const auto super = recheck();
    auto state = std::make_unique<MappedAxionRescue::State>(detail::make_id());
    state->load(super, proof);
    detail::require(recheck() == super, "physical Super device changed");
    return MappedAxionRescue(std::move(state));
}
}
