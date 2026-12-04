# SPDX-License-Identifier: MIT
# Add the late loader after readiness in the existing normal post-fs action.
/^[^[:space:]#]/ { post_fs = ($0 == "on post-fs") }
$2 == "vendor.senemos.native-hardware" ||
$2 == "/sys/module/firmware_class/parameters/path" { exit 1 }
{
    print
    if ($0 == "    wait_for_prop vendor.senemos.boot_modules.ready 1") {
        if (!post_fs || ++ready != 1) exit 1
        if (wireless) {
            paths = split("ath11k qca6750 regulatory.db regulatory.db.p7s", firmware, " ")
            for (i = 1; i <= paths; ++i)
                print "    mount none /vendor_dlkm/firmware/" firmware[i] " /vendor/firmware/uke-native/" firmware[i] " bind"
        }
        print "    write /sys/module/firmware_class/parameters/path /vendor/firmware/uke-native"
        print "    exec_start vendor.senemos.native-hardware"
    }
}
END {
    if (ready != 1) exit 1
    print ""
    print "service vendor.senemos.native-hardware /vendor/bin/vendor_modprobe.sh " \
          (wireless ? "--load-native-wireless" : "--load-native-hardware")
    print "    class main"
    print "    user root"
    print "    group root"
    print "    disabled"
    print "    stdio_to_kmsg"
    print "    seclabel u:r:vendor_modprobe:s0"
    print "    oneshot"
}
