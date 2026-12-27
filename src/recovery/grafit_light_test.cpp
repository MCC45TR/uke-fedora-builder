// SPDX-License-Identifier: MIT
#define GRAFIT_LIGHT_TEST
#include "grafit_light.hpp"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>

int main() {
    namespace fs = std::filesystem;
    using namespace std::string_literals;
    using grafit::health_detail::readFile;
    using grafit::light_detail::level;
    char path[] = "lights-XXXXXX";
    umask(0077);
    assert(mkdtemp(path));
    auto root = fs::absolute(path).string();
    auto put = [&](std::string p, std::string data) {
        fs::create_directories(fs::path(p).parent_path());
        assert(std::ofstream(p) << data);
    };
    auto link = [&](std::string to, std::string from) {
        fs::create_directories(fs::path(from).parent_path());
        fs::create_directories(to);
        fs::create_directory_symlink(to, from);
    };
    grafit::Lights light(root);
    assert(!light.automatic(true, true) && !light.torch(true, false));
    assert(!light.update() && light.fd() == -1);
    assert(level(0) == 21 && level(10500) == 2046 && level(100000) == 2047);
    for (int i = 1; i < 15000; ++i)
        assert(level(i) >= level(i - 1));
    put(root + "/proc/device-tree/model", "POCO Pad X1\0"s);
    put(root + "/proc/device-tree/compatible", "xiaomi,uke\0qcom,sm7675\0"s);
    auto panel = root + grafit::health_detail::panel;
    put(panel + "brightness", "100");
    put(panel + "actual_brightness", "100");
    put(panel + "max_brightness", "2047");
    auto id = "iio:device20"s;
    auto sensor = root + "/sys/devices/platform/firmware:ssc-sensors/" + id;
    link(sensor, root + "/sys/bus/iio/devices/" + id);
    put(sensor + "/name", "uke-ssc-dual-light");
    put(sensor + "/in_illuminance_scale", "0.000001");
    put(sensor + "/scan_elements/in_illuminance_index", "0");
    put(sensor + "/scan_elements/in_illuminance_type", "le:s64/64>>0");
    put(sensor + "/scan_elements/in_illuminance_en", "0");
    put(sensor + "/scan_elements/in_timestamp_en", "0");
    put(sensor + "/buffer/enable", "1");
    put(sensor + "/buffer/length", "2");
    put(sensor + "/buffer/watermark", "1");
    put(root + "/dev/" + id, "");
    assert(!light.automatic(true, false));
    assert(readFile(sensor + "/buffer/enable") == "1");
    put(sensor + "/buffer/enable", "0");
    assert(light.automatic(true, false));
    assert(readFile(sensor + "/buffer/enable") == "1");
    assert(readFile(sensor + "/scan_elements/in_illuminance_en") == "1");
    int64_t lux = 500000000;
    put(root + "/dev/" + id, std::string(reinterpret_cast<char *>(&lux), sizeof(lux)));
    assert(light.update() && readFile(panel + "brightness") == std::to_string(level(500)));
    assert(light.ambient()=="dual"s && light.lux()=="500");
    light.stop();
    assert(readFile(sensor + "/buffer/enable") == "0");
    assert(readFile(sensor + "/scan_elements/in_illuminance_en") == "0");
    put(root + "/dev/" + id, "");
    put(sensor + "/scan_elements/in_illuminance_en", "1");
    assert(light.automatic(true, false));
    assert(light.update(light.deadline()) && !light.automatic());
    assert(readFile(sensor + "/buffer/enable") == "0");
    assert(readFile(sensor + "/scan_elements/in_illuminance_en") == "1");
    put(sensor + "/in_illuminance_scale", "0.001");
    assert(!light.automatic(true, false));
    put(sensor + "/in_illuminance_scale", "0.000001");
    put(sensor + "/name","uke-ssc-rear-light");
    put(root + "/dev/" + id, std::string(reinterpret_cast<char *>(&lux), sizeof(lux)));
    assert(light.automatic(true,false) && light.ambient()=="rear"s);
    assert(light.update() && light.lux()=="500");
    auto add = [&](std::string other, std::string label) {
        auto path = root + "/sys/devices/platform/firmware:ssc-sensors/" + other;
        fs::copy(sensor,path,fs::copy_options::recursive);
        put(path + "/name",label);
        put(path + "/buffer/enable","0");
        put(root + "/dev/" + other,"");
        link(path,root + "/sys/bus/iio/devices/" + other);
        return path;
    };
    assert(!light.upgradeAvailable());
    add("iio:device21","uke-ssc-front-light");
    assert(light.upgradeAvailable());
    light.stop();
    assert(light.automatic(true,false) && light.ambient()=="front"s);
    auto dual = add("iio:device22","uke-ssc-dual-light");
    assert(light.upgradeAvailable());
    light.stop();
    put(dual + "/buffer/enable","1");
    assert(!light.automatic(true,false) && readFile(dual + "/buffer/enable")=="1");
    put(dual + "/buffer/enable","0");
    assert(light.automatic(true,false) && light.ambient()=="dual"s);
    light.stop();
    add("iio:device23","uke-ssc-dual-light");
    assert(!light.automatic(true,false) && light.lux()=="unknown");
    int fds[2];
    assert(!pipe2(fds, O_CLOEXEC | O_NONBLOCK));
    light.proxyFixture(fds[0]);
    auto send = [&](std::string text) {
        assert(write(fds[1], text.data(), text.size()) == ssize_t(text.size()));
        return light.update();
    };
    assert(!send("=== Has ambient light sensor (value: 0.000000, unit: lux)\n"));
    assert(!send("    Light changed: 5"));
    assert(send("0.500000 (lux)\n"));
    assert(readFile(panel + "brightness") == std::to_string(level(50.5)));
    assert(send("    Light changed: nan (lux)\n") && !light.automatic());
    close(fds[1]);

    auto dt =
        root +
        "/sys/firmware/devicetree/base/soc/qcom,spmi@c42d000/qcom,pmxr2230@1/led-controller@ee00";
    auto led = root + "/sys/devices/platform/soc/leds/uke:white:torch";
    link(led, root + "/sys/class/leds/uke:white:torch");
    link(dt, led + "/device/of_node");
    link(root + "/sys/bus/platform/drivers/leds-qcom-flash", led + "/device/driver");
    put(led + "/trigger", "[none] activity");
    put(led + "/max_brightness", "2");
    put(led + "/brightness", "0\n");
    put(dt + "/compatible", "qcom,spmi-flash-led\0"s);
    put(dt + "/reg", "\0\0\xee\0"s);
    put(dt + "/led-0/label", "uke:white:torch\0"s);
    put(dt + "/led-0/led-sources", "\0\0\0\1\0\0\0\4"s);
    put(dt + "/led-0/led-max-microamp", "\0\0\x4e\x21"s);
    assert(!light.torch(true, false));
    put(dt + "/led-0/led-max-microamp", "\0\0\x4e\x20"s);
    assert(!light.torch(true, true));
    assert(light.torch(true, false));
    assert(readFile(led + "/brightness") == "1" && light.torch());
    assert(light.update(light.deadline()) && !light.torch());
    assert(readFile(led + "/brightness") == "0");
    put(led + "/trigger", "none [activity]");
    assert(!light.torch(true, false));
    put(led + "/trigger", "[none]");
    put(led + "/brightness", "2\n");
    assert(!light.torch(true, false) && readFile(led + "/brightness") == "2");
    put(led + "/brightness", "0\n");
    put(led + "/flash_strobe", "0");
    assert(!light.torch(true, false));
    put(led + "/max_flash_brightness", "500000");
    put(led + "/max_flash_timeout", "300000");
    put(led + "/flash_brightness", "10000");
    put(led + "/flash_timeout", "10000");
    put(dt + "/led-0/flash-max-microamp", "\0\7\xa1\x20"s);
    put(dt + "/led-0/flash-max-timeout-us", "\0\4\x93\xe0"s);
    put(dt + "/compatible", "qcom,other\0qcom,spmi-flash-led\0"s);
    assert(!light.torch(true, false));
    put(dt + "/compatible", "qcom,pm8350c-flash-led\0qcom,spmi-flash-led\0"s);
    {
        grafit::Lights scoped(root);
        assert(scoped.torch(true, false));
    }
    assert(readFile(led + "/brightness") == "0");
    put(led + "/flash_strobe", "1");
    assert(!light.torch(true, false));
    put(led + "/flash_strobe", "0");
    // Simulate loss of the entire UI endpoint, without calling stop().
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sockets) == 0);
    int lamp = grafit::light_detail::openTorch(root);
    assert(lamp >= 0);
    pid_t child = fork();
    assert(child >= 0);
    if (!child)
        grafit::light_detail::guard(sockets[1], lamp);
    close(sockets[1]);
    close(lamp);
    char reply;
    assert(read(sockets[0], &reply, 1) == 1 && reply == '1');
    assert(readFile(led + "/brightness") == "1");
    close(sockets[0]);
    assert(grafit::light_detail::reap(child) == 0);
    assert(readFile(led + "/brightness") == "0");
    fs::remove_all(root);
    std::cout << "Grafit light controls passed\n";
}
