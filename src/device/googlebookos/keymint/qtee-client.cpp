// SPDX-License-Identifier: MIT

#include <MinkCom.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct prop_info;
extern "C" const prop_info* __system_property_find(const char*);
extern "C" uint32_t __system_property_serial(const prop_info*);
extern "C" uint32_t __system_property_area_serial();
extern "C" void __system_property_read_callback(
    const prop_info*, void (*)(void*, const char*, const char*, uint32_t), void*);
extern "C" bool __system_property_wait(const prop_info*, uint32_t, uint32_t*, const timespec*);

namespace {
constexpr char readiness_property[] = "vendor.sys.listeners.registered";
constexpr char readiness_environment[] = "UKE_QTEE_REQUIRE_LISTENERS";
constexpr time_t readiness_timeout_seconds = 12;
constexpr long nanoseconds_per_second = 1000000000;

bool listeners_ready()
{
    const char* required = getenv(readiness_environment);
    if (!required)
        return true;
    if (strcmp(required, "1") != 0)
        return false;

    timespec deadline{};
    if (clock_gettime(CLOCK_MONOTONIC, &deadline) != 0)
        return false;
    deadline.tv_sec += readiness_timeout_seconds;

    for (const prop_info* property = __system_property_find(readiness_property);;) {
        const uint32_t serial = property ? __system_property_serial(property)
                                         : __system_property_area_serial();
        if (property) {
            bool ready = false;
            __system_property_read_callback(
                property,
                [](void* result, const char*, const char* value, uint32_t) {
                    *static_cast<bool*>(result) = strcmp(value, "true") == 0;
                },
                &ready);
            if (ready)
                return true;
        } else if ((property = __system_property_find(readiness_property))) {
            continue;
        }

        timespec now{};
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0)
            return false;
        timespec remaining{deadline.tv_sec - now.tv_sec, deadline.tv_nsec - now.tv_nsec};
        if (remaining.tv_nsec < 0) {
            --remaining.tv_sec;
            remaining.tv_nsec += nanoseconds_per_second;
        }
        if (remaining.tv_sec < 0 || (remaining.tv_sec == 0 && remaining.tv_nsec == 0))
            return false;

        uint32_t new_serial = 0;
        if (!__system_property_wait(property, serial, &new_serial, &remaining))
            return false;
        if (!property)
            property = __system_property_find(readiness_property);
    }
}
} // namespace

// The stock client takes ownership of the returned object. The native Mink
// client holds its own reference to the QTEE context after registration.
extern "C" __attribute__((visibility("default")))
int UkeTz_getClientEnvObject(Object *output)
{
    if (!output)
        return Object_ERROR_INVALID;

    *output = Object_NULL;
    if (!listeners_ready())
        return -1;

    Object root = Object_NULL;
    int status = MinkCom_getRootEnvObject(&root);
    if (status != Object_OK || Object_isNull(root)) {
        Object_RELEASE_IF(root);
        return -1;
    }

    Object client = Object_NULL;
    status = MinkCom_getClientEnvObject(root, &client);
    Object_release(root);
    if (status != Object_OK) {
        Object_RELEASE_IF(client);
        return status;
    }
    if (Object_isNull(client))
        return Object_ERROR_BADOBJ;

    *output = client;
    return Object_OK;
}
