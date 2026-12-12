# SPDX-License-Identifier: MIT
# Only consume the helper built for this RPM release, Android child and module set.
def digest: type=="string" and test("^[a-f0-9]{64}$");
select(length==1 and ($stock|length)==1) | .[0] |
.android_bootstrap as $a | $stock[0] as $s |
select(.schema_version==1 and .architecture=="aarch64" and .release_id==$release and
       $a.release_id==$release and (.boot.boot_sha256|digest) and ($a.boot_modules_helper_sha256|digest)) |
if $s.fastboot_sha256 then
    $a.first_stage_module_names as $m |
    select($s.profile_id=="axionos-2.9-20261208-gms-uke" and $a.profile_id==$s.profile_id and
           $s.fastboot_sha256==$rom and $a.fastboot_sha256==$rom and ($a|has("ota_sha256")|not) and
           .boot_profile=="systemd-shared-v1" and .proof_only==true and
           .boot.boot_bytes==100663296 and .boot.external_ramdisk_bytes==0 and
           .boot.signature_bytes==0 and $a.evidence_class=="prelink" and
           $a.native_hardware_loader=="firmware-readback-v1" and (.fedora_preflight_sha256|digest) and
           .payloads==[{target_os:"linux",profile_id:"linux"},{target_os:"android",profile_id:$s.profile_id}] and
           (.module_inventory_sha256|digest) and (.module_certificate_sha256|digest) and
           .module_inventory_sha256==$a.module_inventory_sha256 and
           .module_certificate_sha256==$a.module_certificate_sha256 and
           $a.reference_vbmeta_system_sha256==$s.stock_system.child_sha256 and
           ($a.vbmeta_system_sha256|digest) and $a.vbmeta_system_sha256!=$s.stock_system.child_sha256 and
           $a.donor_fstab_sha256==$s.stock_vendor_fstab_sha256 and $a.usb_udc==$s.usb_udc and
           $a.tee_driver=="qcomtee" and $a.metadata_encryption=="wrappedkey_v0" and
           $a.storage_admission=="uke-separate-fedora-v1" and $a.persist_block_readonly==true and
           ($m|type)=="array" and ($m|length)<=64 and ($m|length)==($m|unique|length) and
           (["dm_default_key","dm_verity","dm_snapshot","qcom_ice","qcomtee","ufs_qcom",
             "zram","tcp_bbr","erofs","fuse","system_heap","qcom_stats","libcomposite",
             "soundcore","snd","snd_seq_device","snd_rawmidi","usb_f_midi"] - $m)==[])
else
    select($s.ota_sha256==$rom and $a.ota_sha256==$rom and
           $a.profile_id=="axionos-2.9-20261123-uke" and ($a.first_stage_module_names|index("zram")))
end |
[.boot.boot_sha256, $a.boot_modules_helper_sha256] | @tsv
