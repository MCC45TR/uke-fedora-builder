#!/usr/bin/env bash
# Audit actual installed NEVRAs, distinguishing shared libraries from sessions.
public_desktop_isolation() {
    local inventory=$1 desktop=$2 channel=${3:-stable} package
    local required=() forbidden=()
    [[ -s $inventory ]] || return 1
    case $desktop in
        core)
            # shellcheck source=shared-core.sh
            # shellcheck disable=SC1091
            source /builder/src/public/shared-core.sh
            public_core_desktop_free "$inventory" || return;;
        plasma-mobile)
            required=(plasma-workspace plasma-login-manager plasma-mobile plasma-settings plasma-keyboard plasma-lookandfeel-fedora-mobile)
            forbidden=(gnome-shell gdm cutefish-desktop nextkde uke-kde-plasma-meta plasma-setup);;
        kde)
            required=(plasma-workspace plasma-setup)
            forbidden=(gnome-shell gdm cutefish-desktop nextkde);;
        gnome)
            required=(gnome-shell gdm gnome-initial-setup)
            forbidden=(plasma-workspace plasma-setup uke-kde-plasma-meta cutefish-desktop nextkde);;
        cutefish)
            # shellcheck source=cutefish-profile.sh
            # shellcheck disable=SC1091
            source "$(dirname -- "${BASH_SOURCE[0]}")/cutefish-profile.sh"
            local selected_cutefish
            selected_cutefish=$(public_cutefish_profile '.required_packages[]') || return
            mapfile -t required <<< "$selected_cutefish"
            # Inspect every transitive NEVRA, including libraries and portals.
            if LC_ALL=C grep -E '^(plasma-|plasma5support-|kwin|kde|kf[56]-|kio-|sddm|breeze|dolphin|konsole-|spectacle-|okular|gwenview-|ark-|bluedevil-|kinfocenter-|kdialog-|kscreen-|kcm-|powerdevil-|libplasma-|uke-kde-plasma-meta-|uke-plasma-controls-|gdm-|gnome-shell-|gnome-session|xdg-desktop-portal-(kde|gnome)-|nextkde-)' "$inventory"; then
                echo 'Forbidden desktop dependency in Cutefish root' >&2; return 1
            fi
            ;;
        nextkde)
            required=(plasma-workspace plasma-setup nextkde quickshell)
            forbidden=(gnome-shell gdm cutefish-desktop);;
        *) return 1;;
    esac
    case $channel in stable|dev) ;; *) return 1;; esac
    case $desktop in
        gnome) required+=(uke-control-gui-gtk); forbidden+=(uke-control-gui-qt uke-control-qt);;
        kde|plasma-mobile|nextkde) required+=(uke-control-gui-qt); forbidden+=(uke-control-gui-gtk uke-control-gtk);;
        cutefish) forbidden+=(uke-control-gui-qt uke-control-gui-gtk uke-control-qt uke-control-gtk);;
    esac
    for package in "${required[@]}"; do
        LC_ALL=C grep -qE "^$package-[0-9]" "$inventory" || { printf 'Missing selected desktop package: %s\n' "$package" >&2; return 1; }
    done
    for package in "${forbidden[@]}"; do
        if LC_ALL=C grep -E "^$package-[0-9]" "$inventory"; then
            printf 'Unrelated desktop package in %s image: %s\n' "$desktop" "$package" >&2
            return 1
        fi
    done
    printf 'Desktop isolation verified: %s; shared libraries permitted; installed transitive closure checked.\n' "$desktop"
}

# The serialized Mobile image must be usable before any account exists.
public_mobile_readback() {
    local image=$1 helper=$2 info path unit=uke-mobile-account.service
    local marker=/etc/uke-mobile-enrollment
    local LC_ALL=C
    for path in /usr/lib/systemd/system/plasma-setup.service /usr/libexec/plasma-setup /etc/uke-first-encryption \
                "$marker"/{request,creating,complete};do
        info=$(LC_ALL=C debugfs -R "stat $path" "$image" 2>&1) || return 1
        grep -Fq "File not found" <<<"$info" || return 1
    done
    LC_ALL=C debugfs -R "stat $marker" "$image" 2>/dev/null |
        grep -E 'Type: directory[[:space:]]+Mode:[[:space:]]+0700' >/dev/null || return 1
    LC_ALL=C debugfs -R "stat $marker/pending" "$image" 2>/dev/null |
        grep -E 'Type: regular[[:space:]]+Mode:[[:space:]]+0600' >/dev/null || return 1
    debugfs -R "cat $marker/pending" "$image" 2>/dev/null | cmp - <(printf 'uke-mobile-v1\n') || return 1
    debugfs -R "cat /usr/libexec/uke-mobile-account" "$image" 2>/dev/null | cmp - "$helper" || return 1
    debugfs -R "cat /etc/systemd/system/$unit" "$image" 2>/dev/null |
        grep -Fx 'ExecStart=/usr/libexec/uke-mobile-account' >/dev/null || return 1
    LC_ALL=C debugfs -R "stat /etc/systemd/system/multi-user.target.wants/$unit" "$image" 2>/dev/null |
        grep -E 'Fast link dest: "(\.\.|/etc/systemd/system)/uke-mobile-account[.]service"' >/dev/null
}
