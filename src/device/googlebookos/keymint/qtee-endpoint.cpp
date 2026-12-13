// SPDX-License-Identifier: MIT

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/tee.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {
constexpr char tee_class[] = "/sys/class/tee";
constexpr size_t max_node_name = sizeof("tee4294967295");

bool is_client_name(const char* name)
{
    if (strncmp(name, "tee", 3) != 0)
        return false;
    const size_t digits = strspn(name + 3, "0123456789");
    return digits > 0 && 3 + digits < max_node_name && !name[3 + digits];
}

bool advertises_qtee(int class_fd, const char* name)
{
    char attr[max_node_name + sizeof("/implementation_id")];
    snprintf(attr, sizeof(attr), "%s/implementation_id", name);
    const int fd = openat(class_fd, attr, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;

    char actual[16], expected[16];
    const ssize_t length = read(fd, actual, sizeof(actual));
    close(fd);
    const int expected_length = snprintf(expected, sizeof(expected), "%u\n",
                                         static_cast<unsigned>(TEE_IMPL_ID_QTEE));
    return length == expected_length && memcmp(actual, expected, expected_length) == 0;
}

int open_qtee_client(const char* path)
{
    const int fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0)
        return -1;

    struct stat node{};
    tee_ioctl_version_data version{};
    int error = ENODEV;
    if (fstat(fd, &node) < 0) {
        error = errno;
    } else if (S_ISCHR(node.st_mode) && node.st_uid == 0 && !(node.st_mode & S_IWOTH)) {
        if (ioctl(fd, TEE_IOC_VERSION, &version) < 0)
            error = errno;
        else if (version.impl_id == TEE_IMPL_ID_QTEE &&
                 (version.gen_caps & TEE_GEN_CAP_OBJREF) &&
                 !(version.gen_caps & TEE_GEN_CAP_PRIVILEGED))
            return fd;
    }

    close(fd);
    errno = error;
    return -1;
}
}

// The qcomtee object owns this descriptor and uses it for every subsequent ioctl.
extern "C" __attribute__((visibility("hidden"))) int uke_open_qtee_endpoint(const char* path)
{
    if (path)
        return open_qtee_client(path);

    DIR* directory = opendir(tee_class);
    if (!directory)
        return -1;

    char selected[max_node_name]{};
    int error = 0;
    for (;;) {
        errno = 0;
        const dirent* entry = readdir(directory);
        if (!entry) {
            error = errno;
            break;
        }
        if (!is_client_name(entry->d_name) || !advertises_qtee(dirfd(directory), entry->d_name))
            continue;
        if (selected[0]) {
            error = ENOTUNIQ;
            break;
        }
        strcpy(selected, entry->d_name);
    }
    closedir(directory);

    if (error || !selected[0]) {
        errno = error ? error : ENODEV;
        return -1;
    }
    char device[sizeof("/dev/") + max_node_name];
    snprintf(device, sizeof(device), "/dev/%s", selected);
    return open_qtee_client(device);
}
