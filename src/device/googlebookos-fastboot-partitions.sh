# SPDX-License-Identifier: MIT

# Explicit slot destinations are independent of the bootloader's current slot.
readonly -a googlebookos_boot_destinations=(
    super vendor_boot_a vendor_boot_b init_boot_a init_boot_b
    dtbo_a dtbo_b boot_a boot_b vbmeta_a vbmeta_b
)
readonly -a googlebookos_data_destinations=(metadata userdata)
