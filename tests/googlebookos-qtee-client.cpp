// SPDX-License-Identifier: MIT

#include <MinkCom.h>

#include <cassert>

extern "C" int TZCom_getClientEnvObject(Object *output);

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
}

} // namespace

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
    assert(TZCom_getClientEnvObject(nullptr) == Object_ERROR_INVALID);
    assert(root_calls == 0);

    reset();
    assert(TZCom_getClientEnvObject(&output) == Object_OK);
    assert(output.context == &client_endpoint);
    assert(root_calls == 1 && root_endpoint.releases == 1);
    assert(client_calls == 1 && client_endpoint.releases == 0);
    assert(Object_release(output) == Object_OK);
    assert(client_endpoint.releases == 1);

    reset();
    root_status = Object_ERROR;
    assert(TZCom_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && client_calls == 0);
    assert(root_endpoint.releases == 1);

    reset();
    provide_root = false;
    assert(TZCom_getClientEnvObject(&output) == -1);
    assert(Object_isNull(output) && client_calls == 0);

    reset();
    client_status = Object_ERROR_INVALID;
    assert(TZCom_getClientEnvObject(&output) == Object_ERROR_INVALID);
    assert(Object_isNull(output) && root_endpoint.releases == 1);
    assert(client_endpoint.releases == 1);

    reset();
    provide_client = false;
    assert(TZCom_getClientEnvObject(&output) == Object_ERROR_BADOBJ);
    assert(Object_isNull(output) && root_endpoint.releases == 1);
}
