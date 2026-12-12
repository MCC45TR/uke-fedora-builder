# SPDX-License-Identifier: MIT
# Join the independent module producer to the admitted kernel pair and
# the root AVB descriptor set. Never infer a matching build from a release.
def sha: type=="string" and test("^[0-9a-f]{64}$") and (test("^0+$")|not);
select(length==1 and ($pair|length)==1 and ($kernel|length)==1 and
       ($late|length)==1 and ($images|length)==1 and ($roots|length)==1) |
.[0] as $d | $pair[0] as $p | $kernel[0] as $m | $late[0] as $l |
$images[0] as $i | $roots[0] as $r | $m.android_bootstrap as $a |
$d.schema_version==1 and $d.activation=="staged" and
$d.profile_id==$l.profile_id and $d.fastboot_sha256==$l.fastboot_sha256 and
$d.profile_id==$p.pins.profile_id and $d.fastboot_sha256==$p.pins.fastboot_sha256 and
$d.profile_sha256==$profile_sha and
$d.release_id==$m.release_id and $d.boot_sha256==$m.boot.boot_sha256 and
$d.core_sha256==$p.pins.core_sha256 and $d.core_sha256==$p.image.core_sha256 and
$d.module_inventory_sha256==$p.image.module_inventory_sha256 and
$d.module_inventory_sha256==$m.module_inventory_sha256 and
$d.module_inventory_sha256==$a.module_inventory_sha256 and
$d.module_certificate_sha256==$m.module_certificate_sha256 and
$d.module_certificate_sha256==$a.module_certificate_sha256 and
all($d.core_sha256,$d.module_certificate_sha256,$d.module_inventory_sha256,
    $d.audit_sha256,$d.profile_sha256,$d.boot_sha256;sha) and
($d.images|keys)==["system_dlkm.img","vendor_dlkm.img"] and
($r|keys)==["system_dlkm","vendor_dlkm"] and
($a.first_stage_module_names as $early |
 ($early|type)=="array" and ($early|index("system_heap"))!=null and
 ([$l.system_dlkm.modules[],$l.vendor_dlkm.modules[]]|map(gsub("-";"_")) |
 all(.[]; . as $n | ($early|index($n))==null))) and
all("system_dlkm","vendor_dlkm";
  . as $part | ($part+".img") as $file | $d.images[$file] as $b |
  all($b.sha256,$b.modules_sha256,$b.modules_load_sha256,$b.verity_root_digest;sha) and
  $b.module_count==($l[$part].modules|length) and $b.sha256!=$l[$part].sha256 and
  $i[$file]=={sha256:$b.sha256,bytes:$l[$part].bytes} and
  $b.verity_root_digest==$r[$part])
