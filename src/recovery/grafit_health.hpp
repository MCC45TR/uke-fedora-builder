// SPDX-License-Identifier: MIT
#pragma once

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <functional>
#include <initializer_list>
#include <linux/memfd.h>
#include <linux/openat2.h>
#include <optional>
#include <poll.h>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/timex.h>
#include <sys/wait.h>
#include <unistd.h>

namespace grafit {
// Pass the selected catalog into summaries. Never translate raw sensor
// values before matching kernel identifiers, or touch raw journal text.
struct HealthLanguage {
    bool turkish;
    std::function<std::string_view(std::string_view)> lookup;
    HealthLanguage(bool tr, decltype(lookup) fn = {}) : turkish(tr), lookup(fn) {}
    std::string operator()(std::string_view tur, std::string_view en) const {
        return std::string(turkish ? tur : lookup ? lookup(en) : en);
    }
};
struct Health {
    std::string electrical = "—", wearA = "—", wearB = "—";
    int minutes = -1, eol = 0;
    std::string cpu = "—", gpu = "—", batteryTemp = "—", charge = "—", batteryHealth = "—";
    std::string kernel = "—", channel = "—", slotA = "—", slotB = "—";
    std::string latestStable = "—", latestDev = "—";
    std::string installDate = "—", installAge = "—", uptime = "—", os = "—";
    int brightness = -1;
    bool fedoraSession = false, cpuHot = false;
    int present = -1, capacity = -1;
    std::string powerState, powerPhase, powerHealth;
};
struct Diagnostics {
    std::string current, previous, pstore, errors, report;
};

namespace health_detail {
using std::string;
using std::string_view;
using std::to_string;

template <class T = int> inline std::optional<T> number(string_view v) {
    if (v.empty())
        return {};
    T n{};
    const auto end = v.data() + v.size();
    auto parsed = std::from_chars(v.data(), end, n);
    if (parsed.ec != std::errc{} || parsed.ptr != end)
        return {};
    return n;
}
inline string_view take(string_view &s, char sep) {
    auto pos = s.find(sep);
    auto v = s.substr(0, pos);
    s = pos == string_view::npos ? string_view{} : s.substr(pos + 1);
    return v;
}

// sysfs class entries and /proc/device-tree are kernel-owned symlinks.
// Files in the mounted OS must not follow even intermediate symlinks.
inline string readFile(const string &path, size_t limit = 256, std::optional<uid_t> owner = {},
                       bool prefix = false) {
    constexpr int flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY;
    open_how how{flags, 0, RESOLVE_NO_SYMLINKS};
    int fd = owner ? int(syscall(SYS_openat2, AT_FDCWD, path.c_str(), &how, sizeof(how)))
                   : open(path.c_str(), flags);
    if (fd < 0)
        return {};
    struct stat s{};
    string bytes;
    if (fstat(fd, &s) == 0 && S_ISREG(s.st_mode) &&
        (!owner || (s.st_uid == *owner && !(s.st_mode & 0022) && s.st_nlink == 1))) {
        bytes.resize(limit + 1);
        size_t used = 0;
        while (used < bytes.size()) {
            ssize_t n = read(fd, bytes.data() + used, bytes.size() - used);
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0)
                used = 0;
            if (n <= 0)
                break;
            used += size_t(n);
        }
        bytes.resize(used > limit && !prefix ? 0 : std::min(used, limit));
        if (bytes.ends_with('\n'))
            bytes.pop_back();
    }
    close(fd);
    return bytes;
}

inline bool board(const string &root) {
    auto model = readFile(root + "/proc/device-tree/model");
    if (model.ends_with('\0'))
        model.pop_back();
    if (model != "POCO Pad X1" && model != "Xiaomi Pad 7")
        return false;
    auto value = readFile(root + "/proc/device-tree/compatible");
    bool uke = false, sm = false;
    string_view items = value;
    while (!items.empty()) {
        auto item = take(items, '\0');
        uke |= item == "xiaomi,uke";
        sm |= item == "qcom,sm7675";
    }
    return uke && sm;
}

inline constexpr auto panel = "/sys/class/backlight/uke-backlight/";
inline int panelPercent(const string &root) {
    const auto dir = root + panel;
    auto maximum = number(readFile(dir + "max_brightness"));
    auto value = number(readFile(dir + "actual_brightness"));
    if (maximum != 2047 || !value || *value < 0 || *value > *maximum)
        return -1;
    return (*value * 100 + *maximum / 2) / *maximum;
}

inline bool setPanel(const string &root, int percent) {
    // The paired KTZ8866 normal range is 0..2047. Leave blanking, boost,
    // panel power and the remap to the kernel. Never blank the recovery UI.
    if (percent < 1 || percent > 100 || !board(root) || panelPercent(root) < 1)
        return false;
    const string path = root + panel + "brightness";
    const string value = to_string((percent * 2047 + 50) / 100);
    int fd = open(path.c_str(), O_WRONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
        return false;
    auto n = write(fd, value.data(), value.size());
    close(fd);
    return n == ssize_t(value.size()) && readFile(path) == value && panelPercent(root) > 0;
}

inline string temperature(int tenths) {
    int mag = tenths < 0 ? -tenths : tenths;
    return (tenths < 0 ? "-" : "") + to_string(mag / 10) + "." + to_string(mag % 10) + " °C";
}
inline void thermal(Health &h, const string &root) {
    const auto base = root + "/sys/class/thermal/";
    DIR *dir = opendir(base.c_str());
    if (!dir)
        return;
    std::optional<int> cpu, gpu;
    for (int count = 0; count < 512; ++count) {
        auto entry = readdir(dir);
        if (!entry)
            break;
        string_view id = entry->d_name;
        if (!id.starts_with("thermal_zone") || !number<unsigned>(id.substr(12)))
            continue;
        const auto path = base + entry->d_name;
        const auto name = readFile(path + "/type");
        auto indexed = [&](string_view prefix, int fields) {
            if (!name.starts_with(prefix))
                return false;
            string_view rest(name);
            rest.remove_prefix(prefix.size());
            for (int i = 1; i < fields; ++i)
                if (!number<unsigned>(take(rest, '-')))
                    return false;
            return number<unsigned>(rest).has_value();
        };
        bool processor = indexed("cpuss-", 1) || indexed("cpu-", 3);
        if (!processor && !indexed("gpuss-", 1))
            continue;
        auto sample = number(readFile(path + "/temp"));
        if (!sample || *sample < -40000 || *sample > 150000)
            continue;
        // Indicate the kernel's own thermal trip, never program a threshold.
        if (processor && !h.cpuHot) {
            for (int i = 0; i < 16; ++i) {
                auto trip = path + "/trip_point_" + to_string(i);
                auto type = readFile(trip + "_type");
                if (type.empty())
                    break;
                if (type != "hot" && type != "critical" && type != "passive")
                    continue;
                auto limit = number(readFile(trip + "_temp"));
                if (limit && *limit > 0 && *sample >= *limit) {
                    h.cpuHot = true;
                    break;
                }
            }
        }
        auto &peak = processor ? cpu : gpu;
        if (!peak || *peak < *sample)
            peak = *sample;
    }
    closedir(dir);
    auto label = [](int m) { return temperature((m + (m < 0 ? -50 : 50)) / 100); };
    if (cpu)
        h.cpu = label(*cpu);
    if (gpu)
        h.gpu = label(*gpu);
}

// Match the v1 Uke Control source epoch. The receipt timestamp changes
// during a sample. Firmware restart, suspend or source change invalidates it.
using Epoch = std::array<uint64_t, 5>;
inline std::optional<Epoch> epoch(string_view fields) {
    std::array<uint64_t, 12> f{};
    for (auto &part : f) {
        auto parsed = number<uint64_t>(take(fields, ' '));
        if (!parsed)
            return {};
        part = *parsed;
    }
    if (!fields.empty() || f[0] != 1 || f[4] != 1 || f[5] || f[6] || f[7] || f[8] || !f[11])
        return {};
    return Epoch{f[0], f[1], f[2], f[3], f[11]};
}
inline void battery(Health &h, const string &root, const HealthLanguage &tr) {
    const auto dir = root + "/sys/class/power_supply/qcom-battmgr-bat/";
    auto state = [&] { return epoch(readFile(dir + "device/uke_battmgr_state")); };
    const auto start = state();
    if (!start)
        return;
    const auto present = readFile(dir + "present");
    if (present == "0") {
        if (state() == start)
            h.present = 0;
        return;
    }
    auto temp = number(readFile(dir + "temp"));
    auto health = readFile(dir + "health");
    auto status = readFile(dir + "status");
    auto stage = status == "Charging" ? readFile(dir + "charge_type") : "";
    auto sample = [&](const char *key, int maximum, bool magnitude = false) {
        auto value = number<long long>(readFile(dir + key));
        if (!value || *value > maximum || *value < (magnitude ? -maximum : 0))
            return -1;
        return int(*value < 0 ? -*value : *value);
    };
    int current = sample("current_now", 30000000, true), volts = sample("voltage_now", 20000000);
    int power = sample("power_now", 300000000, true), capacity = sample("capacity", 100);
    int full = sample("charge_full", 50000000), eta = sample("time_to_full_now", 604800);
    if (state() != start)
        return;
    h.present = present == "1" ? 1 : -1;
    h.capacity = capacity;
    h.powerState = status;
    h.powerPhase = stage;
    h.powerHealth = health;
    if (current >= 0 && volts > 0) {
        long long watts = power >= 0 ? power : 1LL * current * volts / 1000000;
        char buf[96];
        snprintf(buf, sizeof(buf), "%.2f W · %.2f V · %.2f A", watts / 1e6, volts / 1e6,
                 current / 1e6);
        h.electrical = buf;
    }
    if (status == "Charging") {
        if (eta > 0)
            h.minutes = (eta + 59) / 60;
        else if (current >= 50000 && full > 0 && capacity >= 0 && capacity < 100)
            h.minutes = std::max(1, int(60LL * full * (100 - capacity) / (100LL * current)));
    }
    if (temp && *temp >= -400 && *temp <= 1200)
        h.batteryTemp = temperature(*temp);
    if (status == "Discharging")
        h.charge = tr("Pilde", "Discharging");
    if (status == "Full")
        h.charge = tr("Dolu", "Full");
    if (status == "Not charging")
        h.charge = tr("Şarj olmuyor", "Not charging");
    if (status == "Charging") {
        h.charge = tr("Şarj oluyor", "Charging");
        // charge_type is a battery phase, never evidence of an adapter tier.
        if (stage == "Fast")
            h.charge += tr(" · Hızlı", " · Fast");
        if (stage == "Trickle")
            h.charge += tr(" · Düşük akım", " · Trickle");
        if (stage == "Standard")
            h.charge += tr(" · Standart", " · Standard");
    }
    static constexpr struct {
        const char *en, *turkish;
    } labels[] = {{"Good", "İyi"},
                  {"Overheat", "Aşırı sıcak"},
                  {"Dead", "Ölü"},
                  {"Poor", "Zayıf"},
                  {"Bad", "Kötü"},
                  {"No battery", "Pil yok"},
                  {"Over voltage", "Aşırı gerilim"},
                  {"Unspecified failure", "Arıza"},
                  {"Cold", "Soğuk"},
                  {"Warm", "Ilık"},
                  {"Cool", "Serin"},
                  {"Hot", "Sıcak"},
                  {"Safety timer expire", "Güvenlik süresi doldu"},
                  {"Watchdog timer expire", "Gözetim süresi doldu"},
                  {"Calibration required", "Kalibrasyon gerekli"}};
    for (auto &l : labels)
        if (health == l.en)
            h.batteryHealth = tr(l.turkish, l.en);
}

using ReleaseOrder = std::array<unsigned, 4>;
inline string channel(string_view text, ReleaseOrder *order = nullptr) {
    // Match Uke Control's source-versioned release ordering. Retired
    // -senemos publications predate the current numbering scheme.
    auto part = [](string_view value) -> std::optional<unsigned> {
        if (value.size() > 1 && value.front() == '0')
            return {};
        return number<unsigned>(value);
    };
    const auto major = part(take(text, '.'));
    const auto minor = part(take(text, '.'));
    const auto patch = part(take(text, '-'));
    if (!major || !minor || !patch || *major != 7)
        return {};
    if (text == "uke-local")
        return "Local";
    // Display aliases used by the channel selector. This metadata is
    // never used to admit a boot target or to select an update.
    if (text == "dev" && *minor >= 3) {
        if (order)
            *order = {*major, *minor, *patch, 0};
        return "Dev";
    }
    if (text == "senemos" && *minor >= 3) {
        if (order)
            *order = {0, *minor, *patch, 0};
        return "Stable";
    }
    bool dev = false;
    for (string_view suffix : {"-senemos-development", "-unstable", "-dev"}) {
        if (text.ends_with(suffix)) {
            text.remove_suffix(suffix.size());
            dev = true;
            break;
        }
    }
    const auto revision = part(text).value_or(0);
    if (!revision)
        return {};
    if (*minor < 3 || (*minor == 3 && *patch < (dev ? 1u : 5u)))
        return {};
    if (order)
        *order = {*major, *minor, *patch, revision};
    return dev ? "Dev" : "Stable";
}
inline bool manifest(string_view text, string_view release) {
    constexpr string_view keys[] = {"format",
                                    "kernel_release",
                                    "linux_image_sha256",
                                    "userdata_image_sha256",
                                    "linux_kernel_sha256",
                                    "userdata_kernel_sha256",
                                    "modules_sha256",
                                    "touch_client_sha256",
                                    "o82_private_color",
                                    "root_selector_capability"};
    unsigned seen = 0;
    while (!text.empty()) {
        auto row = take(text, '\n');
        auto key = take(row, '=');
        auto i = std::find(std::begin(keys), std::end(keys), key) - std::begin(keys);
        if (i == std::ssize(keys) || (seen & (1u << i)))
            return false;
        seen |= 1u << i;
        if (i == 0 && row != "1")
            return false;
        if (i == 1 && row != release)
            return false;
        if (i >= 2 && i <= 7 &&
            (row.size() != 64 || row.find_first_not_of("0123456789abcdef") != string_view::npos))
            return false;
        if (i == 8 && row != "5")
            return false;
        if (i == 9 && row != "uke-elfnote-v1" && row != "uke-elfnote-v2")
            return false;
    }
    constexpr unsigned required = (1u << 7) - 1;
    return (seen & required) == required;
}

inline DIR *directory(const string &path, uid_t owner) {
    open_how how{O_RDONLY | O_CLOEXEC | O_DIRECTORY, 0, RESOLVE_NO_SYMLINKS};
    int fd = int(syscall(SYS_openat2, AT_FDCWD, path.c_str(), &how, sizeof(how)));
    if (fd < 0)
        return nullptr;
    struct stat st{};
    DIR *dir = nullptr;
    if (!fstat(fd, &st) && st.st_uid == owner && !(st.st_mode & 0022))
        dir = fdopendir(fd);
    if (!dir)
        close(fd);
    return dir;
}
inline bool hasImage(const string &path, uid_t owner) {
    open_how how{O_PATH | O_CLOEXEC, 0, RESOLVE_NO_SYMLINKS};
    int fd = int(syscall(SYS_openat2, AT_FDCWD, path.c_str(), &how, sizeof(how)));
    if (fd < 0)
        return false;
    struct stat st{};
    bool trusted = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == owner &&
                   !(st.st_mode & 0022) && st.st_size > 0;
    close(fd);
    return trusted;
}

// Local display metadata only. The deployment service owns RPM signature,
// digest and slot checks. No network queries or reads of boot partitions.
inline void installedKernels(Health &h, const string &root, uid_t owner) {
    const string base = root + "/usr/lib/senemos/kernel-updates/";
    DIR *dir = directory(base, owner);
    if (!dir)
        return;
    std::array<ReleaseOrder, 2> newest{};
    std::array<string, 2> names;
    bool complete = false;
    for (unsigned count = 0; count <= 130; ++count) {
        errno = 0;
        auto entry = readdir(dir);
        if (!entry) {
            complete = !errno;
            break;
        }
        ReleaseOrder order{};
        auto family = channel(entry->d_name, &order);
        if (family != "Dev" && family != "Stable")
            continue;
        auto i = family == "Dev" ? 1 : 0;
        if (order > newest[i]) {
            newest[i] = order;
            names[i] = entry->d_name;
        }
    }
    closedir(dir);
    if (!complete)
        return;
    for (const string &name : names) {
        if (name.empty() || !manifest(readFile(base + name + "/manifest", 8191, owner), name) ||
            !hasImage(root + "/usr/lib/modules/" + name + "/vmlinuz", owner))
            continue;
        (channel(name) == "Dev" ? h.latestDev : h.latestStable) = name;
    }
}
inline string operatingSystem(string_view data) {
    bool fedora = false, seen = false;
    string os = "—";
    while (!data.empty()) {
        auto row = take(data, '\n');
        if (row.starts_with("ID=")) {
            if (fedora || (row != "ID=fedora" && row != "ID=\"fedora\""))
                return "—";
            fedora = true;
        }
        if (!row.starts_with("VERSION_ID="))
            continue;
        if (seen)
            return "—";
        seen = true;
        auto value = row.substr(11);
        if (value.size() >= 2 && value.front() == '"' && value.back() == '"')
            value = value.substr(1, value.size() - 2);
        if (value == "rawhide")
            os = "Fedora Rawhide";
        else if (value.size() <= 3 && number<unsigned>(value))
            os = "Fedora " + string(value);
    }
    return fedora ? os : "—";
}
inline std::optional<time_t> setupTime(string_view text) {
    constexpr string_view prefix = "Plasma Setup completed at ";
    if (!text.starts_with(prefix))
        return {};
    text.remove_prefix(prefix.size());
    if (text.size() != 20 && text.size() != 21)
        return {};
    if (text.substr(19) != "Z" && text.substr(19) != "ZZ")
        return {};
    std::tm value{};
    std::string iso(text.substr(0, 19));
    const char *end = strptime(iso.c_str(), "%Y-%m-%dT%H:%M:%S", &value);
    if (!end || *end)
        return {};
    time_t epoch = timegm(&value);
    char canonical[32]{};
    if (!strftime(canonical, sizeof canonical, "%Y-%m-%dT%H:%M:%S", &value) || iso != canonical)
        return {};
    return epoch;
}
inline Health snapshot(const string &root, bool trial, int slot, const HealthLanguage &tr, time_t now, uid_t owner) {
    Health h;
    h.fedoraSession = trial;
    const auto system = root + (trial ? "" : "/system");
    auto release = readFile(root + "/proc/sys/kernel/osrelease", 64);
    if (auto family = channel(release); !family.empty()) {
        h.kernel = release;
        h.channel = family;
        // The independent recovery kernel does not identify installed Fedora.
        if (trial && slot == 1)
            h.slotA = release;
        if (trial && slot == 2)
            h.slotB = release;
    }
    h.os = operatingSystem(readFile(system + "/usr/lib/os-release", 8192, owner));
    installedKernels(h, system, owner);
    // Never substitute a reset time, package date, clock floor or inode time.
    auto start =
        number<time_t>(readFile(system + "/var/lib/uke-recovery/first-install.utc", 32, owner));
    if (!start)
        start = setupTime(readFile(system + "/etc/plasma-setup-done", 96, owner));
    if (start && *start >= 1793577600 && *start <= now && now < 4102444800LL) {
        std::tm utc{};
        char date[16];
        if (gmtime_r(&*start, &utc) && std::strftime(date, sizeof(date), "%Y-%m-%d", &utc)) {
            h.installDate = date;
            auto days = (now - *start) / 86400;
            h.installAge = to_string(days) + tr(" gün", days == 1 ? " day" : " days");
        }
    }
    auto uptime = readFile(root + "/proc/uptime");
    if (auto dot = uptime.find('.'); dot != string::npos) {
        auto seconds = number<unsigned>(string_view(uptime).substr(0, dot));
        if (seconds)
            h.uptime = to_string(*seconds / 60) + tr(" dk", " min");
    }
    thermal(h, root);
    battery(h, root, tr);
    auto descriptor = [&](const char *key) {
        auto s =
            readFile(root + "/sys/devices/platform/soc/1d84000.ufshc/health_descriptor/" + key);
        unsigned value = 0;
        if (!s.starts_with("0x"))
            return 0u;
        auto r = std::from_chars(s.data() + 2, s.data() + s.size(), value, 16);
        return r.ec == std::errc{} && r.ptr == s.data() + s.size() ? value : 0u;
    };
    auto wear = [](unsigned n) -> string {
        if (n == 11)
            return ">100%";
        if (!n || n > 10)
            return "—";
        return std::to_string(10 * n - 10) + "–" + std::to_string(10 * n) + "%";
    };
    h.wearA = wear(descriptor("life_time_estimation_a"));
    h.wearB = wear(descriptor("life_time_estimation_b"));
    auto eol = descriptor("eol_info");
    if (eol <= 3)
        h.eol = eol;
    h.brightness = panelPercent(root);
    return h;
}

// These fixed Fedora readers run only on an explicit request in the pre-login
// service. No shell, inherited environment, terminal or UI descriptors.
inline std::optional<string> capture(std::initializer_list<const char *> args,
                                     string_view input = {}) {
    if (args.size() == 0 || args.size() > 15 || input.size() > 65536)
        return {};
    const char *argv[16]{};
    std::copy(args.begin(), args.end(), argv);
    const char *env[] = {"PATH=/usr/bin:/usr/sbin", "LC_ALL=C", nullptr};
    int src = input.empty() ? open("/dev/null", O_RDONLY | O_CLOEXEC)
                            : int(syscall(SYS_memfd_create, "status", MFD_CLOEXEC));
    if (src < 0)
        return {};
    int fds[2];
    if ((!input.empty() && (write(src, input.data(), input.size()) != ssize_t(input.size()) ||
                            lseek(src, 0, SEEK_SET) != 0)) ||
        pipe2(fds, O_CLOEXEC) < 0) {
        close(src);
        return {};
    }
    auto pid = fork();
    if (!pid) {
        int err = open("/dev/null", O_WRONLY);
        if (dup2(src, 0) < 0 || dup2(fds[1], 1) < 0 || dup2(err, 2) < 0 ||
            syscall(SYS_close_range, 3u, ~0u, 0u) != 0)
            _exit(126);
        execve(argv[0], const_cast<char *const *>(argv), const_cast<char *const *>(env));
        _exit(127);
    }
    close(src);
    close(fds[1]);
    int child = pid > 0 ? int(syscall(SYS_pidfd_open, pid, 0)) : -1;
    using namespace std::chrono;
    const auto deadline = steady_clock::now() + seconds(2);
    string result;
    bool eof = false, finished = false;
    while (child >= 0 && result.size() <= 65536) {
        int ms = int(duration_cast<milliseconds>(deadline - steady_clock::now()).count());
        if (ms <= 0)
            break;
        pollfd fd{eof ? child : fds[0], POLLIN, 0};
        int rc = poll(&fd, 1, ms);
        if (rc < 0 && errno == EINTR)
            continue;
        if (rc <= 0)
            break;
        if (eof) {
            finished = true;
            break;
        }
        char buf[4096];
        auto n = read(fds[0], buf, sizeof(buf));
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0)
            break;
        if (n == 0)
            eof = true;
        else
            result.append(buf, size_t(n));
    }
    close(fds[0]);
    if (child >= 0)
        close(child);
    if (pid <= 0)
        return {};
    if (!finished)
        kill(pid, SIGKILL);
    int status{};
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return {};
    if (!finished || !WIFEXITED(status) || WEXITSTATUS(status) != 0)
        return {};
    return result;
}

inline void applySlots(Health &h, int slot, string_view proof) {
    auto row = capture({"/usr/bin/jq", "-ers", R"jq(
        select(length == 1) | .[0]
        | select(.schema == "org.uke.control.update-status.v1" and .read_only == true and .available == true)
        | select(.current_slot_source == "bootloader_and_kernel_hash" or .current_slot_source == "unique_running_kernel_hash")
        | . as $s | (.slots | sort_by(.slot)) as $p
        | select(($p | map(.slot)) == ["a","b"])
        | select(all($p[]; .kernel_source == "boot_image_linux_banner"))
        | select(any($p[]; .slot == $s.current_slot and .matches_running_kernel == true and .kernel_release == $s.running_kernel))
        | select(.current_slot_source != "unique_running_kernel_hash" or any($p[]; .slot != $s.current_slot and .matches_running_kernel == false))
        | [.current_slot, $p[0].kernel_release, $p[1].kernel_release] | @tsv
    )jq"},
                       proof);
    if (!row || !row->ends_with('\n'))
        return;
    row->pop_back();
    string_view fields = *row;
    auto current = take(fields, '\t');
    auto a = take(fields, '\t');
    if ((current != "a" && current != "b") || (slot && slot != (current == "a" ? 1 : 2)) ||
        (current == "a" ? a : fields) != h.kernel || channel(a).empty() || channel(fields).empty())
        return;
    h.slotA = a;
    h.slotB = fields;
}

// Classify locally. No raw line, path, unit, pstore filename or identifier
// reaches the display or the removable-media report.
struct Events {
    static constexpr struct Kind {
        const char *needle, *en, *turkish;
    } kinds[] = {
        {"Kernel panic", "Kernel panic", "Çekirdek paniği"},
        {"Oops:", "Kernel oops", "Çekirdek hatası"},
        {"watchdog", "Watchdog", "Gözetim zamanlayıcısı"},
        {"Out of memory", "Out of memory", "Bellek yetersiz"},
        {"I/O error", "I/O error", "G/Ç hatası"},
        {"EXT4-fs error", "ext4 error", "ext4 hatası"},
        {"Failed to mount", "Mount failure", "Bağlama hatası"},
        {"Failed to start", "Failed service start", "Hizmet başlatılamadı"},
        {"timed out", "Timeout", "Zaman aşımı"},
    };
    std::array<unsigned, std::size(kinds)> counts{};
    unsigned lines = 0;
    void parse(string_view data) {
        while (!data.empty()) {
            auto line = take(data, '\n');
            if (line.empty())
                continue;
            ++lines;
            for (size_t i = 0; i < counts.size(); ++i)
                if (line.find(kinds[i].needle) != string_view::npos)
                    ++counts[i];
        }
    }
    string text(const HealthLanguage &tr) const {
        if (!lines)
            return "—";
        string out = tr("İncelenen satır · ", "Lines examined · ") + to_string(lines);
        for (size_t i = 0; i < counts.size(); ++i)
            if (counts[i])
                out += "\n" + tr(kinds[i].turkish, kinds[i].en) + " · " +
                       to_string(counts[i]);
        return out;
    }
};

inline string pstore(const string &base, const HealthLanguage &tr, uid_t owner) {
    DIR *dir = directory(base, owner);
    if (!dir)
        return "—";
    Events events;
    int files = 0;
    for (int count = 0; count < 128 && files < 8; ++count) {
        auto entry = readdir(dir);
        if (!entry)
            break;
        string_view name = entry->d_name;
        if (name.ends_with(".enc.z") ||
            !(name.starts_with("dmesg-") || name.starts_with("console-") || name == "dmesg.txt"))
            continue;
        ++files;
        events.parse(readFile(base + entry->d_name, 32768, owner, true));
    }
    closedir(dir);
    return events.text(tr);
}

inline Diagnostics summarize(const string &root, const Health &h, int slot, const HealthLanguage &tr,
                             const std::optional<string> &current,
                             const std::optional<string> &previous, uid_t owner) {
    auto summary = [&tr](auto &bytes) -> string {
        if (!bytes)
            return "—";
        if (bytes->empty())
            return tr("Görünen hata kaydı yok", "No visible error entries");
        Events events;
        events.parse(*bytes);
        return events.text(tr);
    };
    Diagnostics d;
    d.current = summary(current);
    d.previous = summary(previous);
    d.pstore = pstore(root + "/sys/fs/pstore/", tr, owner);
    // systemd-pstore may already have archived records and unlinked the
    // firmware originals. An archive cannot identify the previous boot.
    if (d.pstore == "—") {
        auto saved = pstore(root + (h.fedoraSession ? "" : "/system") + "/var/lib/systemd/pstore/",
                            tr, owner);
        if (saved != "—")
            d.pstore = tr("Arşiv", "Archive") + "\n" + saved;
    }
    d.errors = tr("Bu açılış", "Current boot") + "\n" + d.current +
               "\n" + tr("Önceki açılış", "Previous boot") + "\n" + d.previous + "\npstore\n" +
               d.pstore;
    d.report = tr("Çekirdek", "Kernel") + " · " + h.kernel + "\n" + tr("Yuva", "Slot") + " · " +
               (slot == 1   ? "A"
                : slot == 2 ? "B"
                            : "—") +
               "\n" + tr("Çalışma süresi", "Uptime") + " · " + h.uptime + "\n" + d.errors + "\n";
    return d;
}
} // namespace health_detail

inline Health health(bool trial, int slot, const HealthLanguage &tr) {
    timex state{};
    const int rc = adjtimex(&state);
    const auto now =
        rc < 0 || rc == TIME_ERROR || (state.status & STA_UNSYNC) ? 0 : std::time(nullptr);
    return health_detail::snapshot("", trial, slot, tr, now, 0);
}
inline bool setBrightness(int percent) { return health_detail::setPanel("", percent); }
inline void refreshSlots(Health &h, int slot) {
    h.slotA = h.fedoraSession && slot == 1 ? h.kernel : "—";
    h.slotB = h.fedoraSession && slot == 2 ? h.kernel : "—";
    if (!h.fedoraSession || !health_detail::board("") ||
        access("/dev/disk/by-partlabel/boot_a", R_OK) ||
        access("/dev/disk/by-partlabel/boot_b", R_OK))
        return;
    if (auto proof = health_detail::capture({"/usr/bin/ukectl", "update", "status", "--json"}))
        health_detail::applySlots(h, slot, *proof);
}
inline Diagnostics diagnostics(const Health &h, int slot, const HealthLanguage &tr) {
    auto journal = [&](const char *boot) -> std::optional<std::string> {
        if (!h.fedoraSession || !health_detail::board(""))
            return {};
        return health_detail::capture({"/usr/bin/journalctl", "--no-pager", "--quiet", boot,
                                       "--priority=err", "--lines=80", "--output=cat"});
    };
    return health_detail::summarize("", h, slot, tr, journal("--boot=0"), journal("--boot=-1"), 0);
}
} // namespace grafit
