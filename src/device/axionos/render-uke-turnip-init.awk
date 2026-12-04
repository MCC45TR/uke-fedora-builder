# SPDX-License-Identifier: MIT
# Defer the immutable graphics selectors until the file bind has been checked.
$1 == "setprop" && $2 == "ro.hardware.vulkan" {
    if (NF != 3 || ($3 != "adreno" && $3 != "pastel") || vulkan[$3]++) exit 1
    next
}
$1 == "setprop" && $2 == "ro.hwui.use_vulkan" {
    if (NF != 3 || ($3 != "true" && $3 != "false") || hwui[$3]++) exit 1
    next
}
$1 == "setprop" && $2 == "ro.hardware.egl" {
    if (NF != 3 || ($3 != "adreno" && $3 != "angle") || egl[$3]++) exit 1
    next
}
{ print }
END {
    if (!vulkan["adreno"] || !vulkan["pastel"] || !hwui["true"] || !hwui["false"] ||
        !egl["adreno"] || !egl["angle"]) exit 1
    print ""
    print "on early-fs"
    print "    mount none /vendor_dlkm/lib64/vulkan.freedreno.so /vendor/lib64/hw/vulkan.freedreno.so bind"
    print "    exec_start vendor.senemos.turnip-check"
    print ""
    print "on fs && property:vendor.senemos.turnip.ready=1"
    print "    setprop ro.hardware.vulkan freedreno"
    print "    setprop ro.hardware.egl angle"
    print "    setprop ro.hardware.gralloc minigbm"
    print "    setprop ro.hwui.use_vulkan true"
    print ""
    print "on fs && property:vendor.senemos.turnip.ready=0 && property:vendor.display.gpu_rendering=true"
    print "    setprop ro.hardware.vulkan adreno"
    print "    setprop ro.hardware.egl adreno"
    print "    setprop ro.hwui.use_vulkan true"
    print ""
    print "on fs && property:vendor.senemos.turnip.ready=0 && property:vendor.display.gpu_rendering=false"
    print "    setprop ro.hardware.vulkan pastel"
    print "    setprop ro.hardware.egl angle"
    print "    setprop ro.hwui.use_vulkan false"
    print ""
    print "service vendor.senemos.turnip-check /vendor/bin/vendor_modprobe.sh --check-turnip-bind"
    print "    class main"
    print "    user root"
    print "    group root"
    print "    disabled"
    print "    stdio_to_kmsg"
    print "    seclabel u:r:vendor_modprobe:s0"
    print "    oneshot"
}
