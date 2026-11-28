// SPDX-License-Identifier: MIT

#include <MinkCom.h>

// The stock client takes ownership of the returned object. The native Mink
// client holds its own reference to the QTEE context after registration.
extern "C" __attribute__((visibility("default")))
int UkeTz_getClientEnvObject(Object *output)
{
    if (!output)
        return Object_ERROR_INVALID;

    *output = Object_NULL;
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
