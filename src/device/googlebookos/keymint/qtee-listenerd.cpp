// SPDX-License-Identifier: MIT

#include <MinkCom.h>
#include <dlfcn.h>
#include <errno.h>
#include <linux/capability.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

extern "C" int capset(struct __user_cap_header_struct*, const struct __user_cap_data_struct*);
extern "C" int __system_property_set(const char*, const char*);
extern "C" int __android_log_print(int, const char*, const char*, ...);
extern "C" int uke_qtee_call_legacy_initializer(void*);

namespace {
constexpr char ready_property[] = "vendor.sys.listeners.registered";
constexpr int android_system_id = 1000;
constexpr int android_log_error = 6;
constexpr uint32_t register_listener_uid = 87;

enum class InitializerAbi { prototype, legacy_c };

struct Service {
    uint32_t id;
    size_t length;
    const char* library;
    const char* dispatch;
    const char* initialize = nullptr;
    InitializerAbi initializer_abi = InitializerAbi::prototype;
};

// Listener order and unrounded callback lengths match the Uke vendor cohort.
constexpr Service services[] = {
    {0x2000, 0x6400, "librpmb.so", "smci_dispatch", "rpmb_init_service", InitializerAbi::legacy_c},
    {0x3000, 0x5000, "libssd.so", "smci_dispatch", "ssd_init_service", InitializerAbi::legacy_c},
    {0x2001, 0x5000, "libgpt.so", "smci_dispatch", "gpt_init_service", InitializerAbi::legacy_c},
    {0x000b, 0x5000, "libdrmtime.so", "smci_dispatch"},
    {0x000a, 0x5000, "libdrmfs.so", "smci_dispatch"},
    {0x7000, 0x7e000, "libdrmfs.so", "smci_gpdispatch", "config_path_init", InitializerAbi::legacy_c},
    {0x1100, 0x5000, "libGPreqcancel.so", "smci_dispatch", "smci_listener_init"},
    {0xc000, 0x6400, "libops.so", "smci_dispatch", "smci_listener_init"},
    {0xb000, 0x0400, "libspl.so", "smci_dispatch", "smci_listener_init"},
    {0x9000, 0x6400, "libqisl.so", "smci_dispatch", "smci_listener_init"},
};

struct Listener {
    void* library = nullptr;
    int (*dispatch)(void*, size_t) = nullptr;
    void* buffer = nullptr;
    size_t length = 0;
    Object registrar{};
    Object memory{};
    pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t available = PTHREAD_COND_INITIALIZER;
    bool busy = false;
};

constexpr size_t listener_count = sizeof(services) / sizeof(services[0]);
// QTEE may invoke a callback at any time after handing back its acknowledgement.
Listener listeners[listener_count];

int fail(const char* operation, int result, const Service* service = nullptr)
{
    __android_log_print(android_log_error, "UkeQteeListener", "%s for listener %#x failed (%d)",
                        operation, service ? service->id : 0, result);
    return EXIT_FAILURE;
}

bool use_service_credentials()
{
    __user_cap_header_struct header{_LINUX_CAPABILITY_VERSION_3, 0};
    __user_cap_data_struct capabilities[_LINUX_CAPABILITY_U32S_3]{};
    constexpr unsigned int retained[] = {CAP_SYS_RAWIO, CAP_BLOCK_SUSPEND};
    for (const unsigned int capability : retained) {
        auto& word = capabilities[capability / 32];
        word.effective |= uint32_t{1} << (capability % 32);
        word.permitted = word.effective;
    }
    return prctl(PR_SET_KEEPCAPS, 1UL, 0UL, 0UL, 0UL) == 0 &&
           setgid(android_system_id) == 0 && setuid(android_system_id) == 0 &&
           capset(&header, capabilities) == 0 &&
           prctl(PR_SET_KEEPCAPS, 0UL, 0UL, 0UL, 0UL) == 0;
}

int32_t dispatch_request(Listener& listener, ObjectArg* args)
{
    pthread_mutex_lock(&listener.mutex);
    if (listener.busy) {
        pthread_mutex_unlock(&listener.mutex);
        return Object_ERROR_BUSY;
    }
    listener.busy = true;
    pthread_mutex_unlock(&listener.mutex);

    int32_t result = Object_ERROR_MEM;
    if (void* request = malloc(listener.length)) {
        memcpy(request, listener.buffer, listener.length);
        // The OEM providers write their protocol status into the buffer.
        listener.dispatch(request, listener.length);
        memcpy(listener.buffer, request, listener.length);
        free(request);

        // These OEM callbacks return no embedded memory objects.
        args[0].b.size &= ~(sizeof(uint32_t) - 1);
        if (args[0].b.size)
            memset(args[0].b.ptr, 0, args[0].b.size);
        memset(args[1].b.ptr, 0, sizeof(uint32_t));
        for (size_t i = 2; i < 6; ++i)
            args[i].o = Object_NULL;
        result = Object_OK;
    }

    pthread_mutex_lock(&listener.mutex);
    listener.busy = false;
    pthread_cond_broadcast(&listener.available);
    pthread_mutex_unlock(&listener.mutex);
    return result;
}

int32_t wait_for_request(Listener& listener)
{
    timespec limit{};
    if (clock_gettime(CLOCK_MONOTONIC, &limit) < 0)
        return Object_ERROR;
    limit.tv_sec += 4;
    limit.tv_nsec += 500000000;
    if (limit.tv_nsec >= 1000000000) {
        ++limit.tv_sec;
        limit.tv_nsec -= 1000000000;
    }

    pthread_mutex_lock(&listener.mutex);
    int result = 0;
    while (listener.busy && result == 0)
        result = pthread_cond_clockwait(&listener.available, &listener.mutex, CLOCK_MONOTONIC, &limit);
    pthread_mutex_unlock(&listener.mutex);
    // The caller may issue its request again after a bounded wait.
    return result == 0 || result == ETIMEDOUT ? Object_OK : Object_ERROR;
}

int32_t invoke_listener(ObjectCxt context, ObjectOp operation, ObjectArg* args, ObjectCounts counts)
{
    auto& listener = *static_cast<Listener*>(context);
    switch (ObjectOp_methodID(operation)) {
    case 0: // IListenerCBO.request
        if (counts != ObjectCounts_pack(0, 2, 0, 4) || !args ||
            (args[0].b.size >= sizeof(uint32_t) && !args[0].b.ptr) ||
            args[1].b.size != sizeof(uint32_t) || !args[1].b.ptr)
            return Object_ERROR_INVALID;
        return dispatch_request(listener, args);
    case 1: // IListenerCBO.wait
        return counts == 0 ? wait_for_request(listener) : Object_ERROR_INVALID;
    case Object_OP_retain:
    case Object_OP_release:
        return counts == 0 ? Object_OK : Object_ERROR_INVALID;
    default:
        return Object_ERROR_INVALID;
    }
}

int32_t register_service(Object root, const Service& service, Listener& listener)
{
    Object client = Object_NULL;
    int32_t result = MinkCom_getClientEnvObject(root, &client);
    if (result != Object_OK || Object_isNull(client))
        return result != Object_OK ? result : Object_ERROR_BADOBJ;

    ObjectArg open_args[2]{};
    open_args[0].bi = {&register_listener_uid, sizeof(register_listener_uid)};
    result = Object_invoke(client, 0, open_args, ObjectCounts_pack(1, 0, 0, 1));
    Object_release(client);
    listener.registrar = open_args[1].o;
    if (result != Object_OK || Object_isNull(listener.registrar))
        return result != Object_OK ? result : Object_ERROR_BADOBJ;

    result = MinkCom_getMemoryObject(root, service.length, &listener.memory);
    if (result != Object_OK || Object_isNull(listener.memory))
        return result != Object_OK ? result : Object_ERROR_BADOBJ;

    size_t mapped_size = 0;
    result = MinkCom_getMemoryObjectInfo(listener.memory, &listener.buffer, &mapped_size);
    if (result != Object_OK || !listener.buffer || mapped_size < service.length)
        return result != Object_OK ? result : Object_ERROR_INVALID;
    listener.length = service.length;

    ObjectArg register_args[3]{};
    register_args[0].bi = {&service.id, sizeof(service.id)};
    register_args[1].o = {invoke_listener, &listener};
    register_args[2].o = listener.memory;
    return Object_invoke(listener.registrar, 0, register_args, ObjectCounts_pack(1, 0, 2, 0));
}
}

int main()
{
    if (const int result = __system_property_set(ready_property, "false"); result != 0)
        return fail("clear readiness", result);

    for (size_t i = 0; i < listener_count; ++i) {
        const Service& service = services[i];
        if (!service.initialize)
            continue;
        void* library = dlopen(service.library, RTLD_NOW | RTLD_LOCAL);
        if (!library)
            return fail("load initializer library", -1, &service);
        listeners[i].library = library;
        void* initialize = dlsym(library, service.initialize);
        if (!initialize)
            return fail("resolve initializer", -1, &service);
        const int result = service.initializer_abi == InitializerAbi::legacy_c
            ? uke_qtee_call_legacy_initializer(initialize)
            : reinterpret_cast<int (*)()>(initialize)();
        if (result < 0)
            return fail("initialize provider", result, &service);
    }

    if (!use_service_credentials())
        return fail("apply OEM credentials", errno);

    Object root = Object_NULL;
    const int result = MinkCom_getRootEnvObject(&root);
    if (result != Object_OK || Object_isNull(root))
        return fail("open QTEE", result != Object_OK ? result : Object_ERROR_BADOBJ);

    for (size_t i = 0; i < listener_count; ++i) {
        const Service& service = services[i];
        Listener& listener = listeners[i];
        if (!listener.library)
            listener.library = dlopen(service.library, RTLD_NOW | RTLD_LOCAL);
        if (!listener.library)
            return fail("load provider library", -1, &service);
        listener.dispatch = reinterpret_cast<int (*)(void*, size_t)>(dlsym(listener.library, service.dispatch));
        if (!listener.dispatch)
            return fail("resolve provider callback", -1, &service);
        if (const int status = register_service(root, service, listener); status != Object_OK)
            return fail("register with QTEE", status, &service);
    }

    if (const int status = __system_property_set(ready_property, "true"); status != 0)
        return fail("publish readiness", status);
    // The service and the registered memory objects live until Android init stops the process.
    for (;;)
        pause();
}
