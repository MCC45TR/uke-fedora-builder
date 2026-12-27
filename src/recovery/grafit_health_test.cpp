// SPDX-License-Identifier: MIT
#include "grafit_health.hpp"
#include "grafit_indicators.hpp"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>

int main() {
    namespace fs = std::filesystem;
    namespace detail = grafit::health_detail;
    umask(0077);
    char path[] = "health-XXXXXX";
    assert(mkdtemp(path));
    std::string root(path);
    auto put = [&](std::string name, std::string value) {
        auto file = fs::path(root + name);
        fs::create_directories(file.parent_path());
        assert(std::ofstream(file) << value);
    };
    const auto read = [&] { return detail::snapshot(root, true, 1, false, 1793836800, getuid()); };
    assert(!detail::setupTime("Plasma Setup completed at 2026-02-31T19:14:49Z"));
    assert(!detail::setupTime("Plasma Setup completed at 2026-11-02T00:00:00Zx"));
    assert(detail::setupTime("Plasma Setup completed at 2026-11-02T00:00:00ZZ") == 1793577600);
    assert(detail::channel("7.4.0-17-senemos-development") == "Dev");
    assert(detail::channel("7.4.0-0-senemos-development").empty());
    assert(detail::channel("7.4.0-17-senemos-development-old").empty());
    assert(detail::channel("7.4.0-dev") == "Dev");
    assert(detail::channel("7.3.10-senemos") == "Stable");
    assert(detail::channel("7.4.0-1-dev") == "Dev");
    assert(detail::channel("7.4.0-dev-unknown").empty());
    auto empty = read();
    assert(empty.cpu == "—" && empty.brightness == -1 && empty.installAge == "—");
    assert(empty.latestStable == "—" && empty.latestDev == "—");
    assert(empty.slotA == "—" && empty.channel == "—" && empty.charge == "—");
    const std::string zones = "/sys/class/thermal/thermal_zone";
    auto sensor = [&](int id, std::string name, std::string temp) {
        put(zones + std::to_string(id) + "/type", name + "\n");
        put(zones + std::to_string(id) + "/temp", temp + "\n");
    };
    sensor(0, "cpuss-1", "40000");
    sensor(1, "cpu-0-0-0", "42200");
    sensor(2, "cpu-not-a-sensor", "90000");
    sensor(3, "gpuss-1", "-700");
    sensor(4, "gpuss-0", "-274000");
    sensor(5, "gpuss-0", "70000bad");
    const std::string bl = "/sys/class/backlight/uke-backlight/";
    put(bl + "max_brightness", "2047");
    put(bl + "actual_brightness", "1024");
    put(bl + "brightness", "1024");
    const std::string bat = "/sys/class/power_supply/qcom-battmgr-bat/";
    put(bat + "temp", "315");
    put(bat + "status", "Charging");
    put(bat + "health", "Good");
    put(bat + "charge_type", "Fast");
    put(bat + "device/uke_battmgr_state", "1 1 2 0 1 0 0 0 0 0 1234 5678");
    put(bat + "current_now", "-1500000");
    put(bat + "voltage_now", "4000000");
    put(bat + "capacity", "50");
    put(bat + "charge_full", "6000000");
    const std::string ufs = "/sys/devices/platform/soc/1d84000.ufshc/health_descriptor/";
    put(ufs + "life_time_estimation_a", "0x01");
    put(ufs + "life_time_estimation_b", "0x0b");
    put(ufs + "eol_info", "0x02");
    auto stats = read();
    assert(stats.electrical == "6.00 W · 4.00 V · 1.50 A" && stats.minutes == 120);
    assert(stats.wearA == "0–10%" && stats.wearB == ">100%" && stats.eol == 2);
    put(bat + "time_to_full_now", "70");
    assert(read().minutes == 2);
    put(bat + "status", "Full");
    assert(read().minutes == -1);
    put(bat + "status", "Charging");
    put("/proc/sys/kernel/osrelease", "7.3.6-49-unstable\n");
    put("/proc/uptime", "217.50 987.80");
    put("/usr/lib/os-release", "ID=fedora\nVERSION_ID=rawhide\n");
    put("/root/anaconda-ks.cfg", "installation source file\n");
    assert(read().installAge == "—");
    const std::string base = "/usr/lib/senemos/kernel-updates/";
    auto bundle = [&](std::string name) {
        std::string manifest = "format=1\nkernel_release=" + name + "\n";
        for (auto field :
             {"linux_image", "userdata_image", "linux_kernel", "userdata_kernel", "modules"})
            manifest += std::string(field) + "_sha256=" + std::string(64, 'b') + "\n";
        put(base + name + "/manifest", manifest);
        put("/usr/lib/modules/" + name + "/vmlinuz", "fixture");
        return manifest;
    };
    bundle("7.3.8-9-unstable");
    bundle("7.3.8-20-unstable");
    bundle("7.3.7-55-unstable");
    bundle("7.3.6-2");
    bundle("7.3.6-0003");
    assert(read().latestStable == "7.3.6-2" && read().latestDev == "7.3.8-20-unstable");
    auto manifest = bundle("7.3.6-4");
    put(base + "7.3.6-4/manifest", manifest + "format=1\n");
    assert(read().latestStable == "—" && read().latestDev == "7.3.8-20-unstable");
    put(base + "7.3.6-4/manifest", manifest);
    assert(read().latestStable == "7.3.6-4");
    put("/usr/lib/modules/7.3.6-4/vmlinuz", "");
    assert(read().latestStable == "—");
    put("/usr/lib/modules/7.3.6-4/vmlinuz", "fixture");
    fs::create_directory_symlink(fs::absolute(root + base + "7.3.6-4"), root + base + "7.3.6-5");
    assert(read().latestStable == "—");
    put("/etc/plasma-setup-done","Plasma Setup completed at 2026-11-02T00:00:00ZZ\n");
    assert(read().installAge=="3 days");
    fs::remove(root+"/etc/plasma-setup-done");
    const std::string first = "/var/lib/uke-recovery/first-install.utc";
    put(first, "1793577600\n");
    auto h = read();
    assert(h.cpu == "42.2 °C" && h.gpu == "-0.7 °C" && h.batteryTemp == "31.5 °C");
    assert(h.charge == "Charging" && h.batteryHealth == "Good");
    assert(h.capacity == 50 && h.powerPhase == "Fast" && h.powerHealth == "Good" && !h.cpuHot);
    put(zones + "1/trip_point_0_type", "passive");
    put(zones + "1/trip_point_0_temp", "41000");
    assert(read().cpuHot);
    put(bat + "present", "0");
    assert(read().present == 0 && read().capacity == -1);
    put(bat + "present", "1");
    assert(read().present == 1 && read().capacity == 50);
    assert(grafit::indicators::memoryUsage("MemTotal: 100 kB\nMemFree: 2 kB\n") == -1);
    put("/proc/meminfo", "MemTotal: 100 kB\nMemFree: 2 kB\nMemAvailable: 42 kB\n");
    const std::string policy = "/sys/devices/system/cpu/cpufreq/policy0/";
    put(policy + "cpuinfo_max_freq", "2000000");
    put(policy + "scaling_cur_freq", "1800000");
    put("/sys/class/rfkill/rfkill1/type", "wlan");
    put("/sys/class/rfkill/rfkill1/hard", "1");
    put("/sys/class/bluetooth/hci0/hci0:12/type", "test");
    auto fixture = grafit::indicators::sample(root);
    assert(fixture.peakMHz == 1800 && fixture.highClock && fixture.memory == 58);
    assert(fixture.wifiBlocked && fixture.pairedLink && fixture.accessory == -1);
    auto attr = [](uint16_t type, const std::string &value) {
        nlattr h{uint16_t(sizeof(nlattr) + value.size()), type};
        std::string data(reinterpret_cast<const char *>(&h), sizeof h);
        data += value;
        data.resize(NLA_ALIGN(data.size()), '\0');
        return data;
    };
    auto rate = [&](uint16_t type) { return attr(NL80211_STA_INFO_RX_BITRATE, attr(type, "x")); };
    grafit::indicators::stationInfo(fixture, rate(NL80211_RATE_INFO_HE_MCS));
    assert(fixture.generation == 6);
    grafit::indicators::stationInfo(fixture, rate(NL80211_RATE_INFO_EHT_MCS));
    assert(fixture.generation == 7);
    fixture.generation = 0;
    grafit::indicators::stationInfo(fixture, rate(NL80211_RATE_INFO_VHT_MCS).substr(0, 7));
    assert(fixture.generation == 0);
    assert(h.kernel == "7.3.6-49-unstable" && h.channel == "Dev");
    assert(h.slotA == h.kernel && h.slotB == "—" && h.brightness == 50);
    assert(h.installDate == "2026-11-02" && h.installAge == "3 days" && h.uptime == "3 min");
    assert(h.os == "Fedora Rawhide");
    assert(detail::snapshot(root, false, 1, false, 1793836800, getuid()).slotA == "—");
    assert(!detail::setPanel(root, 50));
    put("/proc/device-tree/compatible", std::string("xiaomi,uke\0qcom,sm7675\0", 23));
    put("/proc/device-tree/model", "POCO Pad X1");
    assert(!detail::setPanel(root, 0) && !detail::setPanel(root, 101));
    assert(detail::setPanel(root, 50));
    put(bl + "max_brightness", "4095");
    assert(!detail::setPanel(root, 100));
    put(bat + "charge_type", "Turbo");
    assert(read().charge == "Charging");
    put(bat + "device/uke_battmgr_state", "1 1 2 0 1 0 1 0 0 0 1234 5678");
    assert(read().charge == "—" && read().batteryTemp == "—");
    put(first, "1793836801");
    assert(read().installAge == "—");
    fs::remove(root + first);
    fs::create_symlink(fs::absolute(root + "/proc/uptime"), root + first);
    assert(read().installDate == "—");
    put("/proc/sys/kernel/osrelease", "7.3.6-49-secret");
    assert(read().kernel == "—" && read().channel == "—");
    put("/proc/sys/kernel/osrelease", "7.3.6-49");
    assert(read().channel == "Stable");
    auto proof = R"({"schema":"org.uke.control.update-status.v1","available":true,"read_only":true,
        "current_slot_source":"unique_running_kernel_hash","current_slot":"a","running_kernel":"7.3.6-49-unstable",
        "slots":[{"slot":"b","kernel_source":"boot_image_linux_banner","kernel_release":"7.3.6-45-unstable","matches_running_kernel":false},
                 {"slot":"a","kernel_source":"boot_image_linux_banner","kernel_release":"7.3.6-49-unstable","matches_running_kernel":true}]})";
    detail::applySlots(h, 2, proof);
    assert(h.slotB == "—");
    detail::applySlots(h, 1, proof);
    assert(h.slotB == "7.3.6-45-unstable");
    auto changed = std::string(proof);
    changed.replace(changed.find("\"matches_running_kernel\":false"), 30,
                    "\"matches_running_kernel\":true");
    auto stale = h;
    stale.slotB = "—";
    detail::applySlots(stale, 1, changed);
    assert(stale.slotB == "—");
    assert(!detail::capture({"/usr/bin/jq", "-nr", "\"x\" * 99999"}));
    put("/sys/fs/pstore/dmesg-ramoops-0", "Kernel panic - not syncing: password=SECRET\n");
    put("/sys/fs/pstore/pmsg-ramoops-0", "Out of memory: data");
    fs::create_symlink(fs::absolute(root + "/sys/fs/pstore/pmsg-ramoops-0"),
                       root + "/sys/fs/pstore/dmesg-ramoops-1");
    auto d = detail::summarize(root, h, 1, false, "I/O error SECRET\n", "Failed to start SECRET\n",
                               getuid());
    assert(d.pstore.find("Kernel panic") != std::string::npos);
    assert(d.pstore.find("memory") == std::string::npos);
    assert(d.current.find("I/O") != std::string::npos &&
           d.previous.find("service") != std::string::npos);
    for (const auto &s : {d.current, d.previous, d.pstore, d.errors, d.report})
        assert(s.find("SECRET") == std::string::npos && s.size() < 4096);
    fs::remove_all(root + "/sys/fs/pstore");
    put("/var/lib/systemd/pstore/dmesg-ramoops-0", "Oops: TEST-SECRET\n");
    put("/var/lib/systemd/pstore/dmesg-ramoops-1.enc.z", "Kernel panic");
    auto saved = detail::summarize(root, h, 1, false, {}, {}, getuid());
    assert(saved.pstore.find("Kernel oops") != std::string::npos && saved.current == "—");
    assert(saved.report.find("SECRET") == std::string::npos &&
           saved.pstore.find("panic") == std::string::npos);
    fs::remove_all(root);
    std::cout << "Grafit health and diagnostics passed\n";
}
