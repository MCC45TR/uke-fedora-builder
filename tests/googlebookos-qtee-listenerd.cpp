// SPDX-License-Identifier: MIT

#include <MinkCom.h>
#include <assert.h>
#include <dlfcn.h>
#include <linux/capability.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

int uke_qtee_listener_main();

namespace {
enum Case { complete, refuse_last, no_endpoint, initialization_failed, short_mapping,
            missing_dispatch, refuse_reset, refuse_ready } scenario;

constexpr uint32_t ids[]{0x2000, 0x3000, 0x2001, 0x000b, 0x000a, 0x7000, 0x1100, 0xc000, 0xb000, 0x9000};
constexpr size_t lengths[]{0x6400, 0x5000, 0x5000, 0x5000, 0x5000, 0x7e000, 0x5000, 0x6400, 0x0400, 0x6400};
constexpr unsigned count = sizeof(ids) / sizeof(ids[0]);
unsigned initialized, credentials, opened, registered, resets, ready_calls;
Object root;
unsigned active;
unsigned char payload[count][0x7e000];
unsigned indexes[count];
int library_handle;

int initialize()
{
    assert(resets == 1 && credentials == 0);
    ++initialized;
    return scenario == initialization_failed ? -1 : 0;
}

int dispatch(void* ptr, size_t len)
{
    auto* input = static_cast<unsigned char*>(ptr);
    assert(credentials == 5 && len == lengths[active]);
    assert(input != payload[active] && input[0] == 0x42);
    input[0] = 0x19;
    return -1; // The protocol reply is in the buffer.
}

int32_t unused_object(ObjectCxt, ObjectOp, ObjectArg*, ObjectCounts)
{
    assert(false);
    return Object_ERROR;
}

int32_t registrar(ObjectCxt context, ObjectOp op, ObjectArg* args, ObjectCounts counts)
{
    const unsigned index = *static_cast<unsigned*>(context);
    assert(op == 0 && counts == ObjectCounts_pack(1, 0, 2, 0));
    assert(index == registered && args[0].bi.size == sizeof(uint32_t));
    assert(*static_cast<const uint32_t*>(args[0].bi.ptr) == ids[index]);
    assert(args[2].o.context == context && args[2].o.invoke == unused_object);
    if (scenario == refuse_last && index == count - 1)
        return Object_ERROR;

    const Object callback = args[1].o;
    unsigned char offsets[7];
    memset(offsets, 0xab, sizeof(offsets));
    uint32_t address_width = 1;
    ObjectArg cb[6]{};
    cb[0].b = {offsets, sizeof(offsets)};
    cb[1].b = {&address_width, sizeof(address_width)};
    for (size_t i = 2; i < 6; ++i)
        cb[i].o = root;
    payload[index][0] = 0x42;
    assert(Object_invoke(callback, 0, cb, 0) == Object_ERROR_INVALID);
    assert(payload[index][0] == 0x42);
    assert(Object_invoke(callback, 0, cb, ObjectCounts_pack(0, 2, 0, 4)) == Object_OK);
    assert(payload[index][0] == 0x19 && address_width == 0);
    assert(cb[0].b.size == 4 && offsets[0] == 0 && offsets[3] == 0 && offsets[4] == 0xab);
    for (size_t i = 2; i < 6; ++i)
        assert(Object_isNull(cb[i].o));
    assert(Object_invoke(callback, 1, nullptr, 0) == Object_OK);
    ++registered;
    return Object_OK;
}

int32_t client(ObjectCxt context, ObjectOp op, ObjectArg* args, ObjectCounts counts)
{
    if (op == Object_OP_release) {
        assert(counts == 0);
        return Object_OK;
    }
    assert(op == 0 && counts == ObjectCounts_pack(1, 0, 0, 1));
    assert(args[0].bi.size == sizeof(uint32_t) && *static_cast<const uint32_t*>(args[0].bi.ptr) == 87);
    args[1].o = {registrar, context};
    ++opened;
    return Object_OK;
}

void run(Case variant)
{
    scenario = variant;
    const int result = uke_qtee_listener_main();
    assert(result == 1 && resets == 1 && scenario != complete);
    if (scenario == refuse_reset)
        assert(initialized == 0 && credentials == 0 && registered == 0 && ready_calls == 0);
    else if (scenario == initialization_failed)
        assert(initialized == 1 && credentials == 0 && registered == 0 && ready_calls == 0);
    else if (scenario == no_endpoint || scenario == missing_dispatch)
        assert(registered == 0 && ready_calls == 0);
    else if (scenario == short_mapping)
        assert(registered == 4 && ready_calls == 0);
    else if (scenario == refuse_last)
        assert(registered == count - 1 && ready_calls == 0);
    else
        assert(registered == count && ready_calls == 1);
    _exit(0);
}
}

extern "C" int MinkCom_getRootEnvObject(Object* output)
{
    assert(credentials == 5 && initialized == 8 && ready_calls == 0);
    if (scenario == no_endpoint)
        return Object_ERROR;
    root = {unused_object, &root};
    *output = root;
    return Object_OK;
}

extern "C" int MinkCom_getClientEnvObject(Object source, Object* output)
{
    assert(source.invoke == root.invoke && source.context == root.context && opened < count);
    indexes[opened] = opened;
    *output = {client, &indexes[opened]};
    return Object_OK;
}

extern "C" int MinkCom_getMemoryObject(Object source, size_t length, Object* output)
{
    assert(source.invoke == root.invoke && source.context == root.context && opened == registered + 1);
    active = opened - 1;
    assert(length == lengths[active]);
    *output = {unused_object, &indexes[active]};
    return Object_OK;
}

extern "C" int MinkCom_getMemoryObjectInfo(Object memory, void** buffer, size_t* size)
{
    assert(memory.invoke == unused_object && memory.context == &indexes[active]);
    *buffer = payload[active];
    *size = scenario == short_mapping && active == 4 ? lengths[active] - 1 : lengths[active] + 4096;
    return Object_OK;
}

extern "C" void* __wrap_dlopen(const char*, int mode)
{
    assert(mode == (RTLD_NOW | RTLD_LOCAL));
    return &library_handle;
}

extern "C" void* __wrap_dlsym(void* library, const char* name)
{
    assert(library == &library_handle);
    if (strcmp(name, "smci_dispatch") == 0 || strcmp(name, "smci_gpdispatch") == 0)
        return scenario == missing_dispatch ? nullptr : reinterpret_cast<void*>(dispatch);
    return reinterpret_cast<void*>(initialize);
}

extern "C" int __wrap_prctl(int operation, ...)
{
    va_list args;
    va_start(args, operation);
    const auto value = va_arg(args, unsigned long);
    va_end(args);
    assert(operation == PR_SET_KEEPCAPS);
    assert((credentials == 0 && value == 1) || (credentials == 4 && value == 0));
    ++credentials;
    return 0;
}

extern "C" int __wrap_setgid(gid_t gid)
{
    assert(credentials++ == 1 && gid == 1000);
    return 0;
}

extern "C" int __wrap_setuid(uid_t uid)
{
    assert(credentials++ == 2 && uid == 1000);
    return 0;
}

extern "C" int __wrap_capset(const __user_cap_header_struct* header, const __user_cap_data_struct* caps)
{
    assert(credentials++ == 3 && header->version == _LINUX_CAPABILITY_VERSION_3 && header->pid == 0);
    assert(caps[0].effective == (1U << CAP_SYS_RAWIO) && caps[0].permitted == caps[0].effective);
    assert(caps[1].effective == (1U << (CAP_BLOCK_SUSPEND - 32)) && caps[1].permitted == caps[1].effective);
    assert(caps[0].inheritable == 0 && caps[1].inheritable == 0);
    return 0;
}

extern "C" int __system_property_set(const char* name, const char* value)
{
    assert(strcmp(name, "vendor.sys.listeners.registered") == 0);
    if (strcmp(value, "false") == 0) {
        assert(resets++ == 0 && credentials == 0);
        return scenario == refuse_reset ? -1 : 0;
    }
    assert(strcmp(value, "true") == 0 && registered == count && ready_calls++ == 0);
    return scenario == refuse_ready ? -1 : 0;
}

extern "C" int __android_log_print(int, const char*, const char*, ...)
{
    return 0;
}

extern "C" int __wrap_pause()
{
    assert(scenario == complete && resets == 1 && ready_calls == 1 && registered == count);
    _exit(0);
}

int main()
{
    const Case variants[]{complete, refuse_last, no_endpoint, initialization_failed, short_mapping,
                          missing_dispatch, refuse_reset, refuse_ready};
    for (Case variant : variants) {
        pid_t child = fork();
        assert(child >= 0);
        if (child == 0)
            run(variant);
        int status = 0;
        assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    puts("Uke QTEE listener registration and readiness passed");
}
