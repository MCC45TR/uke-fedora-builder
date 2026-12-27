#!/usr/bin/env bash
# One package policy for actual root installation and COPR input resolution.
public_root_packages() {
    local -n selection=$1
    local release=$2 channel=$3 desktop=$4 login_shell=$5 package
    case $release in 44|45|rawhide) ;; *) return 1;; esac
    case $channel in stable|dev) ;; *) return 1;; esac
    case $desktop in core|kde|plasma-mobile|gnome|cutefish|nextkde) ;; *) return 1;; esac
    case $login_shell in bash|fish|zsh) ;; *) return 1;; esac
    [[ $desktop != cutefish || ( $release == rawhide && $channel == dev ) ]] || return 1
    selection=(fedora-release fedora-repos bash "$login_shell" coreutils dnf5 dnf5-plugins glibc-all-langpacks
        systemd systemd-udev systemd-pam NetworkManager NetworkManager-wifi bluez chrony
        firewalld openssh-server sudo shadow-utils cracklib-dicts selinux-policy-targeted policycoreutils
        e2fsprogs f2fs-tools btrfs-progs xfsprogs util-linux kbd ncurses less nano fastfetch
        procps-ng iproute iputils psmisc usbutils file findutils which curl tar gzip unzip jq bash-completion
        google-noto-sans-vf-fonts google-noto-sans-cjk-vf-fonts google-noto-color-emoji-fonts
        uke-control
        pipewire pipewire-pulseaudio wireplumber
        uke-core uke-hw uke-power uke-sensors uke-additional uke-firmware
        uke-touchscreen uke-ssc-fileservice uke-adaptive-display uke-battery-observer
        uke-charge-control uke-offline-charge)
    # The shared root carries ukectl. Select the frontend and input engines
    # only when installing a desktop, including on a reused core.
    if [[ $desktop != core ]]; then
        selection+=(ibus ibus-gtk3 ibus-gtk4 ibus-libpinyin ibus-hangul ibus-anthy ibus-chewing ibus-m17n)
    fi
    case $desktop in
        gnome) selection+=(uke-control-gui-gtk);;
        kde|plasma-mobile|nextkde) selection+=(uke-control-gui-qt qt6-qttranslations);;
        cutefish) selection+=(qt6-qttranslations);;
    esac
    [[ $release != rawhide ]] || selection+=(fedora-repos-rawhide)
    if [[ $channel == dev || $release == rawhide ]]; then
        local individual=()
        for package in "${selection[@]}"; do
            case $package in
                uke-core|uke-hw|uke-power|uke-sensors|uke-additional) ;;
                uke-firmware)
                    if [[ $channel == dev || ${6:-} =~ ^7[.]3[.]9-72-(unstable|senemos)$ ]]; then individual+=(uke-firmware-303040); else individual+=("$package"); fi;;
                *) individual+=("$package");;
            esac
        done
        selection=("${individual[@]}" uke-core-meta)
    fi
    if [[ $channel == dev || ${6:-} =~ ^7[.]3[.]9-72-(unstable|senemos)$ ]]; then
        selection+=(uke-fidelityfx)
        case $desktop in
            kde|plasma-mobile|nextkde|gnome)
                selection+=(uke-plasma-camera cryptsetup dracut device-mapper)
                if [[ $desktop == gnome ]]; then
                    selection+=(uke-gnome-meta)
                else
                    selection+=(plasma-keyboard uke-plasma-keyboard-rs)
                fi;;
        esac
        [[ $desktop != kde ]] || selection+=(uke-kstage)
        # The published mobile meta depends on plasma-setup. Use the explicit
        # mobile profile until the meta can be selected without a second wizard.
        [[ $desktop != plasma-mobile ]] || selection+=(plasma-login-manager)
    fi
    if [[ $desktop == plasma-mobile ]]; then
        local mobile_profile mobile_selection
        mobile_profile=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../configs/images" && pwd)/plasma-mobile-rawhide.json
        mobile_selection=$(jq -er '.packages[]' "$mobile_profile") || return
        while IFS= read -r package; do selection+=("$package"); done <<< "$mobile_selection"
    elif [[ $desktop == kde || $desktop == nextkde ]]; then
        selection+=(uke-kde-plasma-meta plasma-setup kde-settings-plasmalogin kio-admin plasma-discover)
        [[ $desktop != nextkde ]] || selection+=(nextkde quickshell)
    elif [[ $desktop == gnome ]]; then
        selection+=(gnome-shell gnome-session-wayland-session gdm gnome-initial-setup
            gnome-control-center gnome-software ptyxis nautilus firefox
            gnome-text-editor gnome-calculator loupe papers showtime decibels
            gnome-calendar gnome-contacts gnome-clocks gnome-weather gnome-maps
            gnome-system-monitor gnome-disk-utility baobab gnome-logs gnome-font-viewer gnome-characters
            file-roller gnome-backgrounds xdg-desktop-portal-gnome xdg-desktop-portal-gtk xdg-user-dirs-gtk
            gvfs-mtp gvfs-smb gvfs-afc gvfs-fuse gvfs-goa gvfs-gphoto2 sushi glib-networking
            gnome-keyring PackageKit PackageKit-gtk3-module yelp orca)
    elif [[ $desktop == cutefish ]]; then
        [[ $release == rawhide && $channel == dev ]] || return 1
        # shellcheck source=cutefish-profile.sh
        # shellcheck disable=SC1091
        source "$(dirname -- "${BASH_SOURCE[0]}")/cutefish-profile.sh"
        local selected_cutefish
        selected_cutefish=$(public_cutefish_profile '.packages[]') || return
        while IFS= read -r package; do selection+=("$package"); done <<< "$selected_cutefish"
    fi
}

public_root_exclusions() {
    local profile=$1 component
    case $profile in normal|unstable|el2-require) ;; *) return 1;; esac
    local excluded='kernel,kernel-core,kernel-modules*,*-debuginfo,*-debugsource,uke-local-touch-data,uke-video-firmware-local'
    excluded+=',uke-libaccounts-glib,uke-libaccounts-glib-*'
    [[ $profile == unstable ]] || excluded+=',senemos-uke-linux-kernel-mainline-dev*'
    if [[ $profile != el2-require ]]; then
        excluded+=',senemos-uke-linux-kernel-mainline-kvm*'
    fi
    if [[ $profile != normal ]]; then
        for component in '' -core -modules -dtbs -boot -singleboot; do
            excluded+=",senemos-uke-linux-kernel-mainline$component"
        done
    fi
    printf '%s\n' "$excluded"
}

# Only this Dev snapshot published the dim-light UI before its Control provider.
# Keep best-candidate and signature checks for the entire transaction.
public_plasma_control_pair() {
    local -n selected_packages=$1 resolver=$2
    local versions index
    versions=$("${resolver[@]}" repoquery --latest-limit=1 --arch=aarch64 \
        --qf '%{name}-%{version}-%{release}.%{arch}\n' uke-control uke-control-gui-qt) || return 1
    grep -Fxq 'uke-control-3.116.0-1.fc46.aarch64' <<<"$versions" || return 0
    grep -Fxq 'uke-control-gui-qt-1.104.2-1.fc46.aarch64' <<<"$versions" || return 0
    for index in "${!selected_packages[@]}"; do
        if [[ ${selected_packages[index]} == uke-control-gui-qt ]]; then
            echo 'Dev Control 3.116.0 lacks face-unlock-fill-v1. Using Qt 1.103.1 with Plasma Setup encryption and standard face unlock.' >&2
            selected_packages[index]=uke-control-gui-qt-1.103.1-1.fc46.aarch64
            return 0
        fi
    done
    return 1
}
