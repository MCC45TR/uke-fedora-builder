// SPDX-License-Identifier: MIT

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/tee.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>

extern "C" int uke_open_qtee_endpoint(const char* path);
extern "C" DIR* __real_opendir(const char* path);
extern "C" int __real_open(const char* path, int flags, ...);
extern "C" int __real_close(int fd);

namespace {
enum class Fault { None, OpenDenied, NotCharacter, BadOwner, WorldWritable,
                   WrongProvider, MissingObjects, Privileged, VersionIoctl };
std::filesystem::path fixture;
Fault fault = Fault::None;
int opened = 0, verified = 0, current_fd = -1;

void require(bool value, const char* description)
{
    if (!value) {
        std::fprintf(stderr, "QTEE endpoint: %s\n", description);
        std::abort();
    }
}

void provider(const char* name, const char* id)
{
    const auto directory = fixture / name;
    std::filesystem::create_directory(directory);
    std::ofstream(directory / "implementation_id") << id;
}
}

extern "C" DIR* __wrap_opendir(const char* path)
{
    require(std::string(path) == "/sys/class/tee", "unexpected class path");
    return __real_opendir(fixture.c_str());
}

extern "C" int __wrap_open(const char* path, int flags, ...)
{
    require(std::string(path) == "/dev/tee7", "opened an unrelated provider");
    require(flags == (O_RDWR | O_CLOEXEC | O_NOFOLLOW), "unexpected descriptor flags");
    require(current_fd == -1, "previous descriptor leaked");
    ++opened;
    if (fault == Fault::OpenDenied) {
        errno = EACCES;
        return -1;
    }
    current_fd = __real_open("/dev/null", O_RDWR | O_CLOEXEC);
    require(current_fd >= 0, "test descriptor missing");
    return current_fd;
}

extern "C" int __wrap_fstat(int fd, struct stat* output)
{
    require(fd == current_fd, "node inspection changed descriptor");
    output->st_mode = (fault == Fault::NotCharacter ? S_IFREG : S_IFCHR) |
                      (fault == Fault::WorldWritable ? 0666 : 0660);
    output->st_uid = fault == Fault::BadOwner ? 1000 : 0;
    return 0;
}

extern "C" int __wrap_ioctl(int fd, unsigned long request, ...)
{
    require(fd == current_fd && request == TEE_IOC_VERSION, "unexpected TEE request");
    ++verified;
    if (fault == Fault::VersionIoctl) {
        errno = EIO;
        return -1;
    }
    va_list args;
    va_start(args, request);
    auto* version = va_arg(args, tee_ioctl_version_data*);
    va_end(args);
    version->impl_id = fault == Fault::WrongProvider ? TEE_IMPL_ID_OPTEE : TEE_IMPL_ID_QTEE;
    version->gen_caps = fault == Fault::MissingObjects ? 0 : TEE_GEN_CAP_OBJREF;
    if (fault == Fault::Privileged)
        version->gen_caps |= TEE_GEN_CAP_PRIVILEGED;
    return 0;
}

extern "C" int __wrap_close(int fd)
{
    if (fd == current_fd)
        current_fd = -1;
    return __real_close(fd);
}

int main()
{
    char directory[] = "/tmp/uke-qtee-endpoint.XXXXXX";
    require(mkdtemp(directory), "could not create test directory");
    fixture = directory;
    provider("tee0", "1\n");
    provider("teepriv0", "4\n");
    provider("tee123", "4\ninvalid");
    provider("tee2suffix", "4\n");
    require(uke_open_qtee_endpoint(nullptr) == -1 && errno == ENODEV && opened == 0,
            "absence or invalid class entries attempted an open");

    provider("tee7", "4\n");
    const int fd = uke_open_qtee_endpoint(nullptr);
    require(fd >= 0 && fd == current_fd && opened == 1 && verified == 1,
            "QTEE at nonzero index was not returned as the verified descriptor");
    close(fd);

    provider("tee8", "4\n");
    require(uke_open_qtee_endpoint(nullptr) == -1 && errno == ENOTUNIQ && opened == 1,
            "ambiguous QTEE selection attempted an open");
    std::filesystem::remove_all(fixture / "tee8");

    for (const auto refused : {Fault::OpenDenied, Fault::NotCharacter, Fault::BadOwner,
                               Fault::WorldWritable, Fault::WrongProvider, Fault::MissingObjects,
                               Fault::Privileged, Fault::VersionIoctl}) {
        fault = refused;
        const int expected = fault == Fault::OpenDenied ? EACCES :
                             fault == Fault::VersionIoctl ? EIO : ENODEV;
        require(uke_open_qtee_endpoint(nullptr) == -1 && errno == expected && current_fd == -1,
                "invalid endpoint was accepted or left open");
    }
    fault = Fault::WrongProvider;
    require(uke_open_qtee_endpoint("/dev/tee7") == -1 && errno == ENODEV && current_fd == -1,
            "explicit path bypassed the driver check");

    std::filesystem::remove_all(fixture);
    std::puts("QTEE endpoint selection passed");
}
