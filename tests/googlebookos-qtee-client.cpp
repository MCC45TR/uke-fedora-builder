// SPDX-License-Identifier: MIT

#include <MinkCom.h>

#include <cassert>
#include <cstdlib>
#include <cstring>
#include <ctime>

extern "C" int UkeTz_getClientEnvObject(Object *output);

struct prop_info {};

static_assert(sizeof(Object) == 16);
static_assert(offsetof(Object, context) == 8);
static_assert(sizeof(ObjectArg) == 16);

namespace {

struct Endpoint {
    int releases;
};

Endpoint root_endpoint{};
Endpoint client_endpoint{};
int root_status;
int client_status;
int root_calls;
int client_calls;
bool provide_root;
bool provide_client;
prop_info listener_property;
const char* listener_value;
const char* value_after_wait;
int wait_calls;

int32_t invoke(ObjectCxt context, ObjectOp operation, ObjectArg *, ObjectCounts)
{
    assert(operation == Object_OP_release);
    ++static_cast<Endpoint *>(context)->releases;
    return Object_OK;
}

void reset()
{
    root_endpoint = {};
    client_endpoint = {};
    root_status = Object_OK;
    client_status = Object_OK;
    root_calls = 0;
    client_calls = 0;
    provide_root = true;
    provide_client = true;
    listener_value = nullptr;
    value_after_wait = nullptr;
    wait_calls = 0;
    assert(unsetenv("UKE_QTEE_REQUIRE_LISTENERS") == 0);
}

} // namespace

extern "C" const prop_info* __system_property_find(const char* name)
{
    assert(strcmp(name, "vendor.sys.listeners.registered") == 0);
    return listener_value ? &listener_property : nullptr;
}

extern "C" uint32_t __system_property_serial(const prop_info* property)
{
    assert(property == &listener_property);
    return 21;
}

extern "C" uint32_t __system_property_area_serial()
{
    return 31;
}

extern "C" void __system_property_read_callback(
    const prop_info* property, void (*callback)(void*, const char*, const char*, uint32_t), void* cookie)
{
    assert(property == &listener_property && listener_value);
    callback(cookie, "vendor.sys.listeners.registered", listener_value, 21);
}

extern "C" bool __system_property_wait(
    const prop_info* property, uint32_t serial, uint32_t* new_serial, const timespec* timeout)
{
    ++wait_calls;
    assert(property == (listener_value ? &listener_property : nullptr));
    assert(serial == (listener_value ? 21u : 31u));
    assert(timeout && timeout->tv_sec >= 0 && timeout->tv_sec <= 12);
    assert(timeout->tv_nsec >= 0 && timeout->tv_nsec < 1000000000);
    if (!value_after_wait)
        return false;

    listener_value = value_after_wait;
    value_after_wait = nullptr;
    *new_serial = serial + 1;
    return true;
}

extern "C" int MinkCom_getRootEnvObject(Object *root)
{
    ++root_calls;
    if (provide_root)
        *root = {invoke, &root_endpoint};
    return root_status;
}

extern "C" int MinkCom_getClientEnvObject(Object root, Object *client)
{
    ++client_calls;
    assert(root.context == &root_endpoint);
    assert(root_endpoint.releases == 0);
    if (provide_client)
        *client = {invoke, &client_endpoint};
    return client_status;
}

int main()
{
    Object output = Object_NULL;
    reset();
    assert(UkeTz_getClientEnvObject(nullptr) == Object_ERROR_INVALID);
    assert(root_calls == 0);

    reset();
    assert(UkeTz_getClientEnvObject(&output) == Object_OK);
    assert(output.context == &client_endpoint);
    assert(root_calls == 1 && root_endpoint.releases == 1);
    assert(client_calls == 1 && client_endpoint.releases == 0);
    assert(Object_release(output) == Object_OK);
    assert(client_endpoint.releases == 1);

    reset();
    root_status = Object_ERROR;
    assert(UkeTz_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && client_calls == 0);
    assert(root_endpoint.releases == 1);

    reset();
    provide_root = false;
    assert(UkeTz_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && client_calls == 0);

    reset();
    client_status = Object_ERROR_INVALID;
    assert(UkeTz_getClientEnvObject(&output) == Object_ERROR_INVALID);
    assert(Object_isNull(output) && root_endpoint.releases == 1);
    assert(client_endpoint.releases == 1);

    reset();
    provide_client = false;
    assert(UkeTz_getClientEnvObject(&output) == Object_ERROR_BADOBJ);
    assert(Object_isNull(output) && root_endpoint.releases == 1);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "typo", 1) == 0);
    assert(UkeTz_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && wait_calls == 0 && root_calls == 0);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "1", 1) == 0);
    assert(UkeTz_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && wait_calls == 1 && root_calls == 0);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "1", 1) == 0);
    listener_value = "true\n";
    assert(UkeTz_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && wait_calls == 1 && root_calls == 0);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "1", 1) == 0);
    value_after_wait = "true";
    assert(UkeTz_getClientEnvObject(&output) == Object_OK);
    assert(wait_calls == 1 && root_calls == 1);
    assert(Object_release(output) == Object_OK);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "1", 1) == 0);
    listener_value = "false";
    value_after_wait = "true";
    assert(UkeTz_getClientEnvObject(&output) == Object_OK);
    assert(wait_calls == 1 && root_calls == 1);
    assert(Object_release(output) == Object_OK);

    reset();
    assert(setenv("UKE_QTEE_REQUIRE_LISTENERS", "1", 1) == 0);
    listener_value = "true";
    assert(UkeTz_getClientEnvObject(&output) == Object_OK);
    assert(wait_calls == 0 && root_calls == 1);
    assert(Object_release(output) == Object_OK);
    reset();
}
