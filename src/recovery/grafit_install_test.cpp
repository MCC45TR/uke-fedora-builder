// SPDX-License-Identifier: MIT
#include "grafit_install.hpp"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>

namespace fs = std::filesystem;
using grafit::InstallKind;
using std::string;
using std::to_string;

struct Fixture {
    string base;
    static constexpr const char *ufs = "/sys/devices/platform/soc/1d84000.ufshc";
    void put(string path, string value) {
        fs::create_directories(fs::path(base + path).parent_path());
        assert(std::ofstream(base + path) << value);
    }
    void symlink(string path, string target) {
        fs::create_directories(base + target);
        fs::create_directories(fs::path(base + path).parent_path());
        fs::create_directory_symlink(base + target, base + path);
    }
    Fixture() {
        char dir[] = "install-XXXXXX";
        assert(mkdtemp(dir));
        base = fs::absolute(dir).string();
        using namespace std::string_literals;
        put("/proc/device-tree/compatible", "xiaomi,uke\0qcom,sm7675\0"s);
        symlink(string(ufs) + "/driver", "/sys/bus/platform/drivers/ufshcd-qcom");
    }
    ~Fixture() { fs::remove_all(base); }
    void mount(string dev, bool trial = true, string type = "ext4") {
        string prefix = trial ? "" : "/system";
        put(prefix + "/usr/lib/fedora-release", "Fedora Linux 45\n");
        put("/proc/self/mountinfo", "12 1 " + dev + " / " + (trial ? "/" : "/system") +
                                        " ro,relatime - " + type + " /dev/root ro\n");
    }
    void row(string name, string dev, string size, string start, string number, string label,
             string path) {
        symlink("/sys/class/block/" + name, path);
        symlink("/sys/dev/block/" + dev, path);
        put(path + "/dev", dev);
        put(path + "/size", size + "\n");
        if (number == "-") {
            put(path + "/queue/logical_block_size", "4096\n");
            return;
        }
        put(path + "/partition", number);
        put(path + "/start", start);
        put(path + "/uevent", "MAJOR=" + dev.substr(0, dev.find(':')) +
                                  "\nMINOR=" + dev.substr(dev.find(':') + 1) + "\nDEVNAME=" + name +
                                  "\nDEVTYPE=partition\nPARTN=" + number + "\nPARTNAME=" + label +
                                  "\n");
    }
    static constexpr uint64_t gib = 1ULL << 30;
    static constexpr uint64_t mib = 1ULL << 20;
    static constexpr uint64_t stock = 0x73d7700000;
    string disk = string(ufs) + "/host0/target0:0:0/0:0:0:0/block/sdc";
    uint64_t at = mib;
    void setup() {
        row("sdc", "8:32", "995442688", "-", "-", "-", disk);
        add(1, "super", 11274289152ULL);
    }
    void add(int id, string role, uint64_t bytes) {
        string part = "sdc" + to_string(id);
        row(part, "259:" + to_string(id), to_string(bytes / 512), to_string(at / 512),
            to_string(id), role, disk + "/" + part);
        at += bytes;
    }
    auto get(bool trial = true) const { return grafit::install_detail::probe(base, trial); }
};

int main(int argc, char **argv) {
    umask(0077);
    using F = Fixture;
    {
        F f;
        assert(!f.get().valid);
        f.setup();
        f.add(2, "userdata", F::stock);
        auto s = f.get();
        assert(s.kind == InstallKind::AndroidLayout && !s.verified && s.stockSize);
        f.mount("259:2");
        s = f.get();
        assert(s.kind == InstallKind::LinuxOnly && s.verified && s.valid && s.fedora);
        assert(s.pool == F::stock && s.linuxBytes == F::stock && s.lun == "sdc");
        f.mount("259:2", false);
        assert(f.get(false).kind == InstallKind::LinuxOnly);
        f.mount("259:7");
        assert(!f.get().verified && f.get().kind == InstallKind::Unknown);
        f.mount("259:2", true, "tmpfs");
        assert(!f.get().verified);
        f.put(f.disk + "/sdc2/start", "512");
        assert(!f.get().valid);
    }
    {
        F f;
        f.setup();
        f.add(2, "userdata", 120 * F::gib);
        f.add(3, "uke_boot_state", 4 * F::mib);
        f.add(4, "esp", F::gib);
        f.add(5, "linux", 80 * F::gib);
        f.add(6, "linux_swap", 4 * F::gib);
        f.mount("259:5");
        auto s = f.get();
        assert(s.kind == InstallKind::Mixed && s.verified && s.root == "linux");
        assert(s.bytes("esp") == F::gib && s.pool == 205 * F::gib + 4 * F::mib);
        f.add(7, "linux", 40 * F::gib);
        assert(!f.get().valid);
    }
    {
        F f;
        f.setup();
        f.add(2, "fedora_rescue", 2 * F::gib);
        f.add(3, "linux", 96 * F::gib);
        f.mount("259:3");
        assert(f.get().kind == InstallKind::LinuxCustom);
        f.put(f.disk + "/sdc3/size", "18446744073709551608\n");
        assert(!f.get().valid);
    }
    {
        F f;
        f.setup();
        f.add(2, "userdata", 100 * F::gib);
        f.add(3, "esp", F::gib);
        f.add(4, "linux", 96 * F::gib);
        f.add(5, "shared", 20 * F::gib);
        f.add(6, "linux2", 64 * F::gib);
        f.mount("259:4");
        fs::remove(f.base + "/usr/lib/fedora-release");
        f.put("/usr/lib/os-release", "ID=fedora\nVERSION_ID=45\n");
        auto s = f.get();
        assert(s.advanced && s.kind == InstallKind::Mixed && !s.verified);
        assert(s.pool == 281 * F::gib && s.linuxBytes == 96 * F::gib);
        f.put("/usr/lib/os-release", "ID=fedora\nID=other\n");
        assert(!f.get().fedora);
    }
    {
        F f;
        f.setup();
        f.add(2, "userdata", F::stock);
        f.mount("259:2");
        f.put(f.disk + "/queue/logical_block_size", "512");
        assert(!f.get().valid);
        f.put(f.disk + "/queue/logical_block_size", "4096");
        f.put(f.disk + "/sdc2/dev", "259:1");
        assert(!f.get().valid);
    }
    {
        F f;
        f.setup();
        f.add(2, "userdata", 100 * F::gib);
        f.at += 8 * F::mib;
        f.add(3, "linux", 64 * F::gib);
        f.mount("259:3");
        assert(f.get().valid && !f.get().pool && !f.get().verified);
    }
    if (argc == 2) {
        F f;
        std::ifstream in(argv[1]);
        assert(in);
        bool inventory = false;
        string line;
        while (std::getline(in, line)) {
            if (line == "INVENTORY") {
                inventory = true;
                continue;
            }
            std::istringstream fields(line);
            string node, dev, size, start, number, label, path;
            if (!inventory) {
                if (line.starts_with("/dev/sd") && fields >> node >> dev >> size)
                    f.mount(dev, true, size);
                continue;
            }
            if (!(fields >> node >> dev >> size >> start >> number >> label >> path))
                continue;
            assert(path.starts_with(string(F::ufs) + "/") && path.find("..") == string::npos &&
                   node.find('/') == string::npos && dev.find('/') == string::npos);
            f.row(node, dev, size, start, number, label, path);
        }
        auto s = f.get();
        std::cout << s.label(false) << " valid=" << s.valid << " verified=" << s.verified
                  << " root=" << s.root << " lun=" << s.lun << " capacity=" << s.capacity
                  << " pool=" << s.pool << " linux=" << s.linuxBytes
                  << " count=" << s.partitions.size() << " bootAB=" << s.bootAB
                  << " recoveryAB=" << s.recoveryAB << "\n";
        if (!s.valid)
            return 1;
    }
    std::cout << "Uke installation detection passed\n";
}
