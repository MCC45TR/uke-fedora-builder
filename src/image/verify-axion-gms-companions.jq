# SPDX-License-Identifier: MIT
# The December producer changes the system, vendor, ODM and module partitions.
# A separate reviewed profile is required to change any of these five inputs.
def digest: type=="string" and test("^[0-9a-f]{64}$") and (test("^0+$")|not);
select(length==1 and ($kernel|length)==1 and ($stock|length)==1) |
.[0] as $c | $kernel[0] as $m | $m.android_bootstrap as $a | $stock[0] as $s |
if $a.profile_id==$s.profile_id or $c.profile_id==$s.profile_id or
   $a.fastboot_sha256==$s.fastboot_sha256 or $c.fastboot_sha256==$s.fastboot_sha256 then
    $s.profile_id=="axionos-2.9-20261208-gms-uke" and
    $s.fastboot_sha256=="2a521ffc838593889fc4eaa46e4e8a13a17d99402d60461dd308b06006cc116a" and
    ($s.images|keys)==["dtbo.img","init_boot.img","product.img","system_ext.img","vendor_boot.img"] and
    $a.profile_id==$s.profile_id and $c.profile_id==$s.profile_id and
    $a.fastboot_sha256==$s.fastboot_sha256 and $c.fastboot_sha256==$s.fastboot_sha256 and
    ($a|has("ota_sha256")|not) and ($c|has("ota_sha256")|not) and
    all($c.module_inventory_sha256,$c.module_certificate_sha256,$c.common_image_sha256,$c.dlkm_sha256;digest) and
    $c.module_inventory_sha256==$m.module_inventory_sha256 and $c.module_inventory_sha256==$a.module_inventory_sha256 and
    $c.module_certificate_sha256==$m.module_certificate_sha256 and $c.module_certificate_sha256==$a.module_certificate_sha256 and
    $c.images["boot.img"]==$m.boot.boot_sha256 and $c.common_image_sha256==$m.boot.kernel_sha256 and
    $c.common_image_sha256==$image and
    all($s.images|keys[]; . as $f | $s.images[$f]=={sha256:$c.images[$f],bytes:$c.image_bytes[$f]})
else
    true
end
