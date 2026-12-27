// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: The LineageOS Project
// OEM numerical data: Xiaomi sm8635-common Apache-2.0 overlay at
// 8bd8e52a0245178256b70d5f8f093a0620ca8ce7, config.xml blob
// 7d07f3da845e46211b1201aa1fa993aa2020e873.
// Monotone interpolation follows Android Spline.java (Android 16),
// Copyright 2013 The Android Open Source Project.
// Adapted from Uke Control's oss-brightness-curve.hpp for the recovery
// process. The sensor driver owns dual-ALS selection and lid hysteresis.
#pragma once
#include "grafit_health.hpp"
#include <cmath>
#include <cstring>
#include <limits.h>
#include <linux/magic.h>
#include <sys/socket.h>
#include <sys/statfs.h>
#include <sys/sysmacros.h>
#include <sys/timerfd.h>
#include <utility>

namespace grafit::light_detail {
using health_detail::readFile;
using std::string;
using std::string_view;
using namespace std::string_literals;
using Point = std::pair<double, double>;
inline constexpr std::array<Point, 108> oss_lux_nits{
    {{0, 3.5},       {1, 4.5},       {2, 6},         {4, 15},        {6, 21},
     {8, 27},        {10, 36},       {15, 52},       {20, 71},       {25, 87},
     {30, 97},       {35, 98},       {40, 98},       {45, 98},       {50, 99},
     {55, 99},       {60, 100},      {65, 100},      {70, 100},      {75, 101},
     {80, 101},      {85, 102},      {90, 103},      {95, 103},      {100, 103},
     {120, 106},     {140, 108},     {160, 110},     {180, 112},     {200, 114},
     {220, 116},     {240, 118},     {260, 119},     {280, 122},     {300, 123},
     {320, 125},     {340, 128},     {360, 130},     {380, 131},     {400, 134},
     {420, 136},     {440, 137},     {460, 140},     {480, 142},     {500, 144},
     {700, 169},     {900, 196},     {1100, 222},    {1300, 248},    {1500, 270},
     {1700, 300},    {1900, 320},    {2000, 335},    {2500, 400},    {3000, 412.5},
     {3500, 425},    {4000, 437.5},  {4500, 450},    {5000, 462.5},  {5500, 475},
     {6000, 487.5},  {6500, 500},    {7000, 512.5},  {7500, 525},    {8000, 537.5},
     {8500, 550},    {9000, 562.5},  {9500, 575},    {10000, 587.5}, {10500, 600},
     {11000, 612.5}, {11500, 625},   {12000, 637.5}, {12500, 650},   {13000, 662.5},
     {13500, 675},   {14000, 687.5}, {14500, 700},   {15000, 702.2}, {16000, 706.6},
     {17000, 711},   {18000, 715.4}, {19000, 719.8}, {20000, 724.2}, {21000, 728.6},
     {22000, 733},   {23000, 737.4}, {24000, 741.8}, {25000, 746.2}, {26000, 750.5},
     {27000, 755},   {28000, 759.3}, {29000, 763.7}, {30000, 768.1}, {35000, 790.1},
     {40000, 800},   {45000, 800},   {50000, 800},   {55000, 800},   {60000, 800},
     {65000, 800},   {70000, 800},   {75000, 800},   {80000, 800},   {85000, 800},
     {90000, 800},   {95000, 800},   {100000, 800}}};

inline int level(double lux) {
    const auto &p = oss_lux_nits;
    static const auto slopes = [] {
        constexpr auto &points = oss_lux_nits;
        std::array<double, points.size()> values{};
        std::array<double, points.size() - 1> delta{};
        for (size_t i = 0; i < delta.size(); ++i)
            delta[i] =
                (points[i + 1].second - points[i].second) / (points[i + 1].first - points[i].first);
        values.front() = delta.front();
        values.back() = delta.back();
        for (size_t i = 1; i < delta.size(); ++i)
            values[i] = (delta[i - 1] + delta[i]) / 2;
        for (size_t i = 0; i < delta.size(); ++i) {
            if (!delta[i])
                values[i] = values[i + 1] = 0;
            else {
                double norm = std::hypot(values[i] / delta[i], values[i + 1] / delta[i]);
                if (norm > 3) {
                    values[i] *= 3 / norm;
                    values[i + 1] *= 3 / norm;
                }
            }
        }
        return values;
    }();
    if (!std::isfinite(lux) || lux < 0 || lux > p.back().first)
        return -1;
    auto iter =
        std::upper_bound(p.begin(), p.end(), lux, [](double v, Point a) { return v < a.first; });
    if (iter == p.end())
        return 2047;
    size_t i = size_t(iter - p.begin() - 1);
    auto [x, y] = p[i];
    auto [nextX, nextY] = p[i + 1];
    double step = nextX - x, t = (lux - x) / step;
    double nits = (y * (1 + 2 * t) + step * slopes[i] * t) * (1 - t) * (1 - t) +
                  (nextY * (3 - 2 * t) + step * slopes[i + 1] * (t - 1)) * t * t;
    nits = std::clamp(nits, y, nextY);
    double mapped = nits > 600 ? std::lerp(0.49975574, 1.0, (nits - 600) / 200)
                               : std::lerp(0.001709819, 0.49975574, (nits - 2) / 598);
    return std::clamp(int(std::lround(mapped * 4095)), 21, 2047);
}

inline string canonical(const string &path) {
    char result[PATH_MAX];
    return realpath(path.c_str(), result) ? result : "";
}
inline bool exists(const string &path) {
    struct stat st{};
    return lstat(path.c_str(), &st) == 0 || errno != ENOENT;
}
inline int attribute(const string &path) {
    int fd = open(path.c_str(), O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        return -1;
    struct stat st{};
    bool ok = !fstat(fd, &st) && S_ISREG(st.st_mode);
#ifndef GRAFIT_LIGHT_TEST
    struct statfs fs{};
    ok = ok && st.st_uid == 0 && !fstatfs(fd, &fs) && fs.f_type == SYSFS_MAGIC;
#endif
    if (ok)
        return fd;
    close(fd);
    return -1;
}
inline bool set(int fd, string_view target) {
    if (fd < 0 || lseek(fd, 0, SEEK_SET) != 0)
        return false;
#ifdef GRAFIT_LIGHT_TEST
    if (ftruncate(fd, 0))
        return false;
#endif
    if (write(fd, target.data(), target.size()) != ssize_t(target.size()) ||
        lseek(fd, 0, SEEK_SET) != 0)
        return false;
    char buf[32];
    ssize_t n = read(fd, buf, sizeof(buf));
    if (n > 0 && buf[n - 1] == '\n')
        --n;
    return n == ssize_t(target.size()) && !std::memcmp(target.data(), buf, target.size());
}
inline void drop(int &fd) {
    if (fd >= 0)
        close(std::exchange(fd, -1));
}
inline int reap(pid_t &child) {
    if (child <= 0)
        return -1;
    int status;
    pid_t pid = std::exchange(child, -1);
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

// Match the Uke Control torch supplier and its dual-mode limits. Never
// change the trigger, strobe, flash timeout, current limit or SELinux label.
inline int openTorch(const string &root) {
    const auto sys = root + "/sys";
    const auto led = canonical(sys + "/class/leds/uke:white:torch");
    const auto dt =
        sys + "/firmware/devicetree/base/soc/qcom,spmi@c42d000/qcom,pmxr2230@1/led-controller@ee00";
    const auto node = dt + "/led-0";
    const auto compat = readFile(dt + "/compatible");
    if (!led.starts_with(sys + "/devices/") || !led.ends_with("/leds/uke:white:torch") ||
        canonical(led + "/device/of_node") != dt ||
        canonical(led + "/device/driver") != sys + "/bus/platform/drivers/leds-qcom-flash" ||
        (compat != "qcom,spmi-flash-led\0"s &&
         compat != "qcom,pm8350c-flash-led\0qcom,spmi-flash-led\0"s) ||
        readFile(dt + "/reg") != "\0\0\xee\0"s ||
        readFile(node + "/label") != "uke:white:torch\0"s ||
        readFile(node + "/led-sources") != "\0\0\0\1\0\0\0\4"s ||
        readFile(node + "/led-max-microamp") != "\0\0\x4e\x20"s ||
        readFile(led + "/max_brightness") != "2" || readFile(led + "/brightness") != "0" ||
        readFile(led + "/trigger", 4096).find("[none]") == string::npos)
        return -1;
    DIR *children = opendir(dt.c_str());
    if (!children)
        return -1;
    bool complete = false;
    for (unsigned i = 0; i < 64; ++i) {
        errno = 0;
        auto item = readdir(children);
        if (!item) {
            complete = errno == 0;
            break;
        }
        string_view name = item->d_name;
        if (name == "." || name == ".." || name == "led-0")
            continue;
        struct stat st{};
        if (fstatat(dirfd(children), item->d_name, &st, AT_SYMLINK_NOFOLLOW) ||
            !S_ISREG(st.st_mode))
            break;
    }
    closedir(children);
    if (!complete)
        return -1;
    if (exists(node + "/flash-max-microamp") || exists(node + "/flash-max-timeout-us") ||
        exists(led + "/flash_strobe") || exists(led + "/flash_brightness") ||
        exists(led + "/flash_timeout") || exists(led + "/max_flash_timeout") ||
        exists(led + "/max_flash_brightness")) {
        if (readFile(node + "/flash-max-microamp") != "\0\7\xa1\x20"s ||
            readFile(node + "/flash-max-timeout-us") != "\0\4\x93\xe0"s ||
            readFile(led + "/max_flash_brightness") != "500000" ||
            readFile(led + "/max_flash_timeout") != "300000" ||
            readFile(led + "/flash_strobe") != "0" ||
            canonical(led + "/flash_brightness").empty() ||
            canonical(led + "/flash_timeout").empty())
            return -1;
    }
    return attribute(led + "/brightness");
}

// Child has only the parent lifetime socket and the exclusive torch FD.
// The boottime timeout also expires over suspend. Loss of the parent or an
// interrupted wait drops the request. Never rely on the UI repaint loop.
[[noreturn]] inline void guard(int socket, int led) {
    int control = fcntl(socket, F_DUPFD_CLOEXEC, 3);
    int output = fcntl(led, F_DUPFD_CLOEXEC, 3);
    if (control < 0 || output < 0 || dup2(control, 0) < 0 || dup2(output, 1) < 0 ||
        syscall(SYS_close_range, 2u, ~0u, 0u))
        _exit(1);
    int timer = timerfd_create(CLOCK_BOOTTIME, TFD_CLOEXEC);
    itimerspec duration{{0, 0}, {60, 0}};
    if (timer < 0 || timerfd_settime(timer, 0, &duration, nullptr))
        _exit(1);
    if (set(1, "1") && send(0, "1", 1, MSG_NOSIGNAL) == 1) {
        pollfd fds[2]{{0, POLLIN, 0}, {timer, POLLIN, 0}};
        poll(fds, 2, 60000);
    }
    _exit(set(1, "0") ? 0 : 1);
}
} // namespace grafit::light_detail

namespace grafit {
class Lights {
    using Clock = std::chrono::steady_clock;
    using Time = Clock::time_point;
    using Seconds = std::chrono::seconds;
    std::string root, partial;
    int sensor = -1, buffer = -1, scan = -1, lamp = -1, control = -1;
    pid_t monitor = -1, watcher = -1;
    bool proxy = false;
    enum Source { Dual, Front, Rear, NoneAvailable };
    Source source = NoneAvailable;
    int64_t microLux = -1;
    int previous = -1;
    Time first = Time::max(), cutoff = Time::max();

    bool eligible(bool trial) const {
#ifndef GRAFIT_LIGHT_TEST
        if (geteuid() != 0 || (getpid() == 1) == trial)
            return false;
#else
        (void)trial;
        if (root.empty() || root == "/")
            return false;
#endif
        return health_detail::board(root);
    }
    bool stopSensor() {
        using namespace light_detail;
        if (monitor > 0) {
            kill(monitor, SIGKILL);
            reap(monitor);
        }
        bool ok = buffer < 0 || set(buffer, "0");
        if (scan >= 0 && ok)
            ok = set(scan, "0");
        drop(buffer);
        drop(scan);
        drop(sensor);
        proxy = false;
        source = NoneAvailable;
        microLux = -1;
        previous = -1;
        partial.clear();
        first = Time::max();
        return ok;
    }
    bool stopTorch() {
        using namespace light_detail;
        drop(control);
        cutoff = Time::max();
        if (watcher <= 0)
            return true;
        bool ok = reap(watcher) == 0 || set(lamp, "0");
        drop(lamp);
        return ok;
    }
    bool startProxy() {
#ifdef GRAFIT_LIGHT_TEST
        return false;
#else
        int fds[2];
        if (pipe2(fds, O_CLOEXEC))
            return false;
        monitor = fork();
        if (!monitor) {
            int null = open("/dev/null", O_RDWR);
            if (null < 0 || dup2(fds[1], 1) < 0 || dup2(null, 0) < 0 || dup2(null, 2) < 0 ||
                syscall(SYS_close_range, 3u, ~0u, 0u))
                _exit(1);
            const char *args[]{"/usr/bin/monitor-sensor", "--light", nullptr};
            const char *env[]{"LC_ALL=C", nullptr};
            execve(args[0], const_cast<char *const *>(args), const_cast<char *const *>(env));
            _exit(1);
        }
        close(fds[1]);
        sensor = fds[0];
        proxy = true;
        return monitor > 0 && fcntl(sensor, F_SETFL, O_NONBLOCK) == 0;
#endif
    }

    // In standalone recovery PID 1 is the only permitted buffer owner.
    // Never disable an inherited stream or change the shared timestamp layout.
    Source preferred(std::string &id) const {
        using namespace light_detail;
        const auto base = root + "/sys/bus/iio/devices/";
        DIR *dir = opendir(base.c_str());
        if (!dir)
            return NoneAvailable;
        const std::array<string_view,3> names{
            "uke-ssc-dual-light","uke-ssc-front-light","uke-ssc-rear-light"};
        Source best = NoneAvailable;
        bool duplicate = false;
        bool complete = false;
        for (unsigned count = 0; count < 256; ++count) {
            errno = 0;
            auto entry = readdir(dir);
            if (!entry) {
                complete = errno == 0;
                break;
            }
            string_view name = entry->d_name;
            if (!name.starts_with("iio:device") ||
                !health_detail::number<unsigned>(name.substr(10)))
                continue;
            auto label = readFile(base + entry->d_name + "/name");
            auto match = std::find(names.begin(),names.end(),label);
            if (match == names.end()) continue;
            auto kind = static_cast<Source>(match - names.begin());
            if (kind == best) duplicate = true;
            if (kind < best) {
                best = kind;
                duplicate = false;
                id = name;
            }
        }
        closedir(dir);
        return complete && !duplicate ? best : NoneAvailable;
    }
    bool startBuffer() {
        using namespace light_detail;
        const auto base = root + "/sys/bus/iio/devices/";
        string id;
        source = preferred(id);
        if (source == NoneAvailable)
            return false;
        const string path = canonical(base + id);
        const string elements = path + "/scan_elements/";
        if (path != root + "/sys/devices/platform/firmware:ssc-sensors/" + id ||
            readFile(path + "/in_illuminance_scale") != "0.000001" ||
            readFile(elements + "in_illuminance_type") != "le:s64/64>>0" ||
            readFile(elements + "in_illuminance_index") != "0" ||
            readFile(elements + "in_timestamp_en") != "0" ||
            readFile(path + "/buffer/enable") != "0" ||
            readFile(path + "/buffer/watermark") != "1" ||
            !health_detail::number<unsigned>(readFile(path + "/buffer/length")).value_or(0))
            return false;
        sensor =
            open((root + "/dev/" + id).c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
        if (sensor < 0)
            return false;
#ifndef GRAFIT_LIGHT_TEST
        struct stat st{};
        if (fstat(sensor, &st) || !S_ISCHR(st.st_mode) ||
            readFile(path + "/dev") !=
                std::to_string(major(st.st_rdev)) + ":" + std::to_string(minor(st.st_rdev)))
            return false;
#endif
        const auto name = elements + "in_illuminance_en";
        const auto active = readFile(name);
        if (active == "0") {
            scan = attribute(name);
            if (!set(scan, "1"))
                return false;
        } else if (active != "1")
            return false;
        buffer = attribute(path + "/buffer/enable");
        return set(buffer, "1");
    }

    bool line(std::string_view text, int &next) {
        using std::string_view;
        constexpr string_view changed = "    Light changed: ";
        constexpr string_view initial = "=== Has ambient light sensor (value: ";
        bool startup = text.starts_with(initial);
        if (!startup && !text.starts_with(changed))
            return text.find("disappeared") == text.npos && text.find("No ambient") == text.npos &&
                   text.find("Failed to claim") == text.npos;
        text.remove_prefix(startup ? initial.size() : changed.size());
        string_view suffix = startup ? ", unit: lux)" : " (lux)";
        if (!text.ends_with(suffix))
            return false;
        text.remove_suffix(suffix.size());
        auto lux = health_detail::number<double>(text);
        if (!lux || !std::isfinite(*lux))
            return false;
        // monitor-sensor may announce zero before the first actual sample.
        if (startup && *lux == 0)
            return true;
        next = light_detail::level(*lux);
        return next >= 0;
    }
    bool drain(int &next) {
        char bytes[1024];
        // Bounded drain with one panel update for a batch of changes.
        for (int pass = 0; pass < 4; ++pass) {
            auto n = read(sensor, bytes, sizeof(bytes));
            if (n < 0)
                return errno == EAGAIN || errno == EINTR;
            if (n == 0) {
#ifdef GRAFIT_LIGHT_TEST
                if (!proxy)
                    return true;
#endif
                return false;
            }
            if (proxy) {
                partial.append(bytes, size_t(n));
                for (;;) {
                    auto end = partial.find('\n');
                    if (end == std::string::npos)
                        break;
                    if (!line(std::string_view(partial).substr(0, end), next))
                        return false;
                    partial.erase(0, end + 1);
                }
                if (partial.size() > 512)
                    return false;
            } else {
                if (n % 8 != 0)
                    return false;
                int64_t raw;
                std::memcpy(&raw, bytes + n - 8, 8);
                next = light_detail::level(double(raw) / 1000000.0);
                if (next < 0)
                    return false;
                microLux = raw;
            }
        }
        return true;
    }

  public:
#ifdef GRAFIT_LIGHT_TEST
    explicit Lights(std::string fixture) : root(std::move(fixture)) {}
    void proxyFixture(int fd) {
        sensor = fd;
        proxy = true;
    }
#else
    Lights() = default;
#endif
    Lights(const Lights &) = delete;
    Lights &operator=(const Lights &) = delete;
    ~Lights() { stop(); }
    void stop() {
        stopTorch();
        stopSensor();
    }
    bool automatic() const { return sensor >= 0; }
    const char *ambient() const {
        return source == Dual ? "dual" : source == Front ? "front" :
               source == Rear ? "rear" : proxy ? "proxy" : "off";
    }
    std::string lux() const {
        return microLux < 0 ? "unknown" : std::to_string(microLux / 1000000);
    }
    bool upgradeAvailable() const {
        std::string id;
        return (source == Front || source == Rear) && preferred(id) < source;
    }
    bool torch() const { return control >= 0; }
    int fd() const { return sensor; }
    Time deadline() const { return std::min(first, cutoff); }

    bool automatic(bool enable, bool trial) {
        if (!enable)
            return stopSensor();
        if (automatic())
            return true;
        if (!eligible(trial) || health_detail::panelPercent(root) < 1)
            return false;
        if (!(trial ? startProxy() : startBuffer())) {
            stopSensor();
            return false;
        }
        first = Clock::now() + Seconds(6);
        return true;
    }
    bool torch(bool enable, bool trial) {
        using namespace light_detail;
        if (!enable)
            return stopTorch();
        // Fedora reserves the LED for Uke Control's active-session broker.
        if (trial || !eligible(false))
            return false;
        if (torch())
            return true;
        lamp = openTorch(root);
        if (lamp < 0)
            return false;
        int pair[2];
        if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair)) {
            drop(lamp);
            return false;
        }
        control = pair[0];
        cutoff = Clock::now() + Seconds(60);
        watcher = fork();
        if (!watcher)
            guard(pair[1], lamp);
        close(pair[1]);
        char response{};
        pollfd ready{control, POLLIN, 0};
        if (watcher < 0 || poll(&ready, 1, 1500) != 1 ||
            recv(control, &response, 1, MSG_DONTWAIT) != 1 || response != '1') {
            stopTorch();
            drop(lamp);
            return false;
        }
        return true;
    }

    bool update(Time now = Clock::now()) {
        bool changed = false;
        if (torch()) {
            pollfd fd{control, POLLIN, 0};
            if (now >= cutoff || poll(&fd, 1, 0) > 0) {
                stopTorch();
                changed = true;
            }
        }
        if (!automatic())
            return changed;
        int next = -1;
        pollfd ready{sensor, POLLIN, 0};
        if ((poll(&ready, 1, 0) > 0 && ((ready.revents & ~POLLIN) || !drain(next))) ||
            (now >= first && next < 0)) {
            stopSensor();
            return true;
        }
        if (next < 0 || next == previous)
            return changed;
        // A rear-only sensor can be covered by the stand. Retain the same
        // readability floor as the manual slider while using this fallback.
        if (source == Rear) next = std::max(next, (2047*5+50)/100);
        if (next == previous) return changed;
        first = Time::max();
        int fd = light_detail::attribute(root + health_detail::panel + "brightness");
        bool ok = health_detail::panelPercent(root) > 0 &&
                  light_detail::set(fd, std::to_string(next)) &&
                  health_detail::panelPercent(root) > 0;
        light_detail::drop(fd);
        if (ok)
            previous = next;
        else
            stopSensor();
        return true;
    }
};
} // namespace grafit
