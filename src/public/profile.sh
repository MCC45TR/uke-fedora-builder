#!/usr/bin/env bash
# One resolver for menu, CLI, workflow jobs, packagers and acceptance tests.
# The caller can still use the short RPM desktop IDs inside the worker.
# shellcheck disable=SC2034
image_profile() {
    local release=$1 desktop=$2 shell=$3 fs=$4 mode=$5 channel=$6
    case $release in rawhide) PROFILE_DISTRO=fedora-rawhide;; 45) PROFILE_DISTRO=fedora45;; *) return 1;; esac
    case $desktop in
        kde|kde-plasma) PROFILE_DESKTOP=kde-plasma PROFILE_SESSION=kde;;
        plasma-mobile|kde-mobile) PROFILE_DESKTOP=kde-mobile PROFILE_SESSION=plasma-mobile;;
        gnome) PROFILE_DESKTOP=gnome PROFILE_SESSION=gnome;;
        *) return 1;;
    esac
    case $shell in bash|fish|zsh) PROFILE_SHELL=$shell;; *) return 1;; esac
    case $fs in ext4|btrfs|xfs|f2fs|zfs) PROFILE_FS=$fs;; *) return 1;; esac
    case $mode in
        singleboot|singb|LinuxOnly) PROFILE_MODE=singleboot PROFILE_BOOT=singb PROFILE_PARTITIONS='userdata super boot_a boot_b dtbo';;
        multiboot|multib|Linux+Android) PROFILE_MODE=multiboot PROFILE_BOOT=multib PROFILE_PARTITIONS='esp linux';;
        singleboot-ab|sbab|LinuxOnlyAB) PROFILE_MODE=singleboot-ab PROFILE_BOOT=sbab PROFILE_PARTITIONS='super userdata boot_a boot_b';;
        *) return 1;;
    esac
    case $channel in stable) PROFILE_CHANNEL=stable;; dev|unstable) PROFILE_CHANNEL=dev;; *) return 1;; esac
    PROFILE_BLOCK=''
    if [[ $release == 45 && $PROFILE_CHANNEL == dev ]]; then
        PROFILE_BLOCK='Dev has no Fedora 45 AArch64 COPR target. Rawhide packages cannot be substituted.'
    elif [[ $PROFILE_BOOT == sbab ]]; then
        PROFILE_BLOCK='LinuxOnlyAB requires independent recovery, two measured root slots and rollback qualification.'
    elif [[ $fs == zfs ]]; then
        PROFILE_BLOCK='ZFS requires signed OpenZFS modules for the selected kernel, an initramfs and root pool recovery.'
    elif [[ $release == 45 ]]; then
        PROFILE_BLOCK='Fedora 45 requires a complete native signed kernel and image tool cohort.'
    fi
}
image_archive_name() {
    local stamp
    if (($#)); then
        [[ $1 =~ ^[0-9]+$ ]] || return 1
        stamp=$(TZ=Europe/Istanbul date -d "@$1" +%d%m%y-%H%M) || return
    else
        stamp=$(TZ=Europe/Istanbul date +%d%m%y-%H%M) || return
    fi
    printf '%s-%s-%s-%s-%s-%s.zip\n' "$PROFILE_DISTRO" "$PROFILE_DESKTOP" "$PROFILE_SHELL" "$PROFILE_FS" "$PROFILE_BOOT" "$stamp"
}
image_profile_json() {
    jq -n --arg desktop "$PROFILE_DESKTOP" --arg boot "$PROFILE_BOOT" --arg distro "$PROFILE_DISTRO" \
       --arg mode "$PROFILE_MODE" --arg shell "$PROFILE_SHELL" --arg fs "$PROFILE_FS" --arg channel "$PROFILE_CHANNEL" \
       --arg partitions "$PROFILE_PARTITIONS" --arg blocked "$PROFILE_BLOCK" \
       '{distro:$distro,desktop:$desktop,shell:$shell,filesystem:$fs,mode:$mode,boot:$boot,channel:$channel,
         required_partitions:($partitions|split(" ")),blocked_reason:$blocked,secure_boot_verified:false,physical_tested:false}'
}
