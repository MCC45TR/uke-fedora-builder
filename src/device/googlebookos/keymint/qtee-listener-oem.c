// SPDX-License-Identifier: MIT

// The four legacy OEM entry points use a C function type without a prototype.
// Preserve that type at the indirect call so Android CFI checks the actual ABI.
int uke_qtee_call_legacy_initializer(void *entry)
{
    int (*initialize)() = (int (*)())entry;
    return initialize();
}
