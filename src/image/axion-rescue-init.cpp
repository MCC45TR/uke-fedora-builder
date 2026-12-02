// SPDX-License-Identifier: MIT
// Entry point for an explicitly selected and enrolled recovery initramfs.
#include "axion-rescue-mapper.hpp"
#include <cstdio>
#include <linux/magic.h>
#include <stdexcept>
#include <string_view>
#include <sys/statfs.h>
#include <unistd.h>

namespace {
using namespace uke::protected_boot;
constexpr std::string_view enrollment_dir = "/usr/lib/uke-axion-rescue/";

std::vector<unsigned char> input(std::string_view name, size_t limit) {
    return read_cohort_metadata_file(std::string(enrollment_dir) + std::string(name), limit);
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
        const auto pubkey = input("key.pub", 8192);
        const auto manifest = input("manifest.bytes", 65536);
        const auto signature = input("manifest.sig", 512);
        auto rescue = mount_enrolled_axion_rescue({kernel, pin, pubkey, manifest, signature});
        rescue.enter();
    } catch (const std::exception& error) {
        std::fprintf(stderr, "UKE_AXION_RESCUE_REJECTED: %s\n", error.what());
        return 1;
    }
}
