#!/usr/bin/env bash
# Runs in the disposable assembly worker, targeting its new root only.
public_plasma_setup_keyboard() {
    local root=$1 directory rule file
    [[ -d $root && ! -L $root ]] || return 1
    root=$(realpath -e "$root") || return
    [[ $root != / && ! -e $root/etc/plasma-setup-done && ! -L $root/etc/plasma-setup-done ]] || return 1
    [[ -f $root/usr/lib/tmpfiles.d/plasma-setup-tmpfiles.conf &&
       -f $root/usr/share/applications/org.kde.plasma.keyboard.desktop &&
       -x $root/usr/bin/plasma-keyboard ]] || { echo 'First-setup keyboard: Fedora Plasma Setup or Plasma Keyboard is missing.' >&2; return 1; }

    for directory in etc etc/tmpfiles.d; do
        [[ ! -L $root/$directory && ( ! -e $root/$directory || -d $root/$directory ) ]] || return 1
    done
    file=$root/etc/tmpfiles.d/uke-plasma-setup-keyboard.conf
    # Fedora's earlier plasma-setup-tmpfiles.conf prepares this volatile home.
    # KWin's AnyInput (2) shows the keyboard on text focus, including pointer input.
    rule='f /run/plasma-setup/.config/kwinrc 0600 plasma-setup plasma-setup - [Wayland]\nInputMethod=/usr/share/applications/org.kde.plasma.keyboard.desktop\nVirtualKeyboardMode=2\n'
    if [[ ${2:-stable} == dev || ${3:-} =~ ^7[.]3[.]9-72-(unstable|senemos)$ ]]; then
        [[ -x $root/usr/bin/uke-plasma-keyboard-rs && -f $root/usr/share/applications/org.uke.PlasmaKeyboardRust.desktop ]] || return 1
        rule=${rule/org.kde.plasma.keyboard.desktop/org.uke.PlasmaKeyboardRust.desktop}
    fi
    if [[ -e $file || -L $file ]]; then
        [[ -f $file && ! -L $file ]] && printf '%s\n' "$rule" | cmp -s - "$file"
        return
    fi
    mkdir -p "$root/etc/tmpfiles.d" || return
    (umask 022; set -o noclobber; printf '%s\n' "$rule" > "$file")
}

# The Qt RPM supplies the setup page and adjusts its content for the keyboard.
public_plasma_setup_apps() {
    local root=$1 path
    [[ -d $root && ! -L $root && $(realpath -e "$root") != / ]] || return 1
    rpm --root "$root" -q plasma-discover uke-control-gui-qt >/dev/null || return 1
    for path in /usr/share/plasma/packages/org.uke.plasmasetup.apps/{metadata.json,contents/ui/main.qml} \
                /usr/libexec/uke-control-qt/first-setup-apps \
                /usr/lib64/qt6/qml/org/uke/FirstSetup/libuke_first_setup.so \
                /usr/lib/systemd/system/uke-first-apps{.socket,@.service}; do
        [[ -s $root$path && ! -L $root$path &&
           $(rpm --root "$root" -qf --qf '%{NAME}' "$path") == uke-control-gui-qt ]] ||
            { echo "Missing packaged Plasma Setup input: $path" >&2; return 1; }
    done
    [[ -x $root/usr/libexec/uke-control-qt/first-setup-apps &&
       ! -e $root/usr/share/uke-control-qt/first-setup/kwinrulesrc &&
       $(readlink "$root/usr/lib/systemd/system/plasma-setup.service.wants/uke-first-apps.socket") == ../uke-first-apps.socket ]]
}

public_desktop_setup() {
    local root=$1 desktop=$2 receipt=$3 unit
    [[ $(id -u) == 0 && -d $root && ! -L $root && $root != / ]] || return 1
    case $desktop in
        core)
            systemctl --root="$root" set-default multi-user.target
            printf '{"account_setup":"deferred-to-desktop","credentials_included":false}\n' > "$receipt"
            return;;
        kde|plasma-mobile|nextkde)
            rpm --root "$root" -q plasma-keyboard plasma-login-manager kde-settings-plasmalogin kio-admin >/dev/null
            rpm --root "$root" -ql kio-admin > /job/artifacts/kio-admin-files.txt
            grep -E '/kio/.*admin.*\.so$' /job/artifacts/kio-admin-files.txt
            grep -E '/polkit-1/actions/.*kio.*admin.*\.policy$' /job/artifacts/kio-admin-files.txt
            grep -E '/libexec/.*kio.*admin' /job/artifacts/kio-admin-files.txt
            rpm --root "$root" -q polkit >/dev/null
            [[ ! -e $root/etc/plasma-setup-done ]]
            if [[ $desktop != plasma-mobile ]]; then
                rpm --root "$root" -q plasma-setup >/dev/null || return 1
                chroot "$root" /usr/bin/kwriteconfig6 --file /etc/xdg/plasmasetuprc --group Accounts --key UserGroups wheel
                chroot "$root" /usr/bin/systemd-sysusers /usr/lib/sysusers.d/plasma-setup-sysuser.conf
            fi
            if [[ ${4:-stable} == dev || ${5:-} =~ ^7[.]3[.]9-72-(unstable|senemos)$ ]]; then
                if [[ $desktop == plasma-mobile ]];then
                    rpm --root "$root" -q --whatprovides "uke-control-gui-qt >= 1.82.0" >/dev/null || return 1
                    rpm --root "$root" -q --whatprovides "uke-plasma-keyboard-rs >= 6.32.1" >/dev/null || return 1
                fi
                local provider=/usr/share/applications/org.uke.PlasmaKeyboardRust.desktop
                rpm --root "$root" -q uke-plasma-keyboard-rs >/dev/null || return
                [[ -x $root/usr/bin/uke-plasma-keyboard-rs &&
                   $(rpm --root "$root" -qf --qf "%{NAME}" "$provider") == uke-plasma-keyboard-rs &&
                   $(chroot "$root" /usr/bin/kreadconfig6 --file /etc/xdg/kwinrc --group Wayland --key InputMethod) == "$provider" ]] || return 1
                if [[ $desktop != plasma-mobile ]]; then public_plasma_setup_apps "$root" || return; fi
            fi

            systemctl --root="$root" enable plasmalogin.service
            if [[ $desktop != plasma-mobile ]]; then
                public_plasma_setup_keyboard "$root" "${4:-stable}" "${5:-}" || return
                systemctl --root="$root" enable plasma-setup.service || return 1
            fi
            if [[ $desktop == plasma-mobile ]]; then
                rpm --root "$root" -q plasma-mobile plasma-settings plasma-keyboard plasma-lookandfeel-fedora-mobile >/dev/null
                [[ -f $root/usr/share/wayland-sessions/plasma-mobile.desktop ]]
                [[ -f $root/usr/share/plasma/look-and-feel/org.fedoraproject.fedora.mobile/metadata.json ]]
                chroot "$root" /usr/bin/kwriteconfig6 --file /etc/xdg/kdeglobals --group KDE --key LookAndFeelPackage org.fedoraproject.fedora.mobile
                chroot "$root" /usr/bin/kwriteconfig6 --file /etc/plasmalogin.conf --group Greeter --key PreselectedSession /usr/share/wayland-sessions/plasma-mobile.desktop
                [[ ! -e $root/usr/lib/systemd/system/plasma-setup.service ]] || return 1
                install -d "$root/etc/systemd/system"
                [[ ! -e $root/etc/uke-mobile-enrollment && ! -L $root/etc/uke-mobile-enrollment ]] || return 1
                install -d -m0700 "$root/etc/uke-mobile-enrollment"
                printf 'uke-mobile-v1\n' > "$root/etc/uke-mobile-enrollment/pending"
                chmod 0600 "$root/etc/uke-mobile-enrollment/pending"
                install -Dm0755 /builder/src/public/mobile-account.sh "$root/usr/libexec/uke-mobile-account"
                cat >"$root/etc/systemd/system/uke-mobile-account.service" <<'UNIT'
[Unit]
Description=Create the first Plasma Mobile account from Recovery
ConditionPathExists=/etc/uke-mobile-enrollment/pending
ConditionPathExists=/etc/uke-mobile-enrollment/request
After=local-fs.target systemd-sysusers.service uke-root-capacity.service uke-swap-ready.service
Before=systemd-user-sessions.service display-manager.service plasmalogin.service
RequiresMountsFor=/home

[Service]
Type=oneshot
UMask=0077
ExecStart=/usr/libexec/uke-mobile-account
PrivateTmp=yes
LimitCORE=0

[Install]
WantedBy=multi-user.target
UNIT
                systemctl --root="$root" enable uke-mobile-account.service || return 1
                printf '{"account_setup":"recovery","credentials_included":false,"autologin_enabled":false}\n' > "$receipt"
            fi
            if [[ $desktop == nextkde ]]; then
                rpm --root "$root" -q nextkde quickshell >/dev/null
                for unit in kos-platform kos-data kos-shell; do
                    [[ -f $root/usr/lib/systemd/user/$unit.service ]]
                done
                mkdir -p "$root/etc/xdg/autostart" "$root/usr/local/libexec"
                install -m755 /builder/src/public/nextkde-session.sh "$root/usr/local/libexec/uke-nextkde-session"
                cat > "$root/etc/xdg/autostart/uke-nextkde.desktop" <<'AUTOSTART'
[Desktop Entry]
Type=Application
Name=NextKDE session services
Exec=/usr/local/libexec/uke-nextkde-session
OnlyShowIn=KDE;
X-KDE-autostart-phase=2
AUTOSTART
            fi
            [[ $desktop == plasma-mobile ]] || printf '{"account_setup":"plasma-setup","credentials_included":false}\n' > "$receipt";;
        gnome)
            rpm --root "$root" -q gdm gnome-initial-setup gnome-shell >/dev/null
            mkdir -p "$root/etc/gdm"
            printf '[daemon]\nInitialSetupEnable=true\n' > "$root/etc/gdm/custom.conf"
            systemctl --root="$root" enable gdm.service
            printf '{"account_setup":"gnome-initial-setup","credentials_included":false}\n' > "$receipt";;
        cutefish)
            rpm --root "$root" -q cutefish-desktop cutefish-dm uke-cutefish-firstboot uke-cutefish-session-config >/dev/null
            [[ -f $root/usr/share/wayland-sessions/cutefish-wayland.desktop && -x $root/usr/bin/cutefish-wayland-session ]]
            [[ ! -e $root/var/lib/uke-cutefish-firstboot/done && ! -e $root/var/lib/uke-cutefish-firstboot/pending ]]
            chroot "$root" /usr/bin/systemd-sysusers /usr/lib/sysusers.d/cutefish-greeter.conf /usr/lib/sysusers.d/uke-cutefish-firstboot.conf
            chroot "$root" /usr/bin/systemd-tmpfiles --create /usr/lib/tmpfiles.d/uke-cutefish-firstboot.conf
            systemctl --root="$root" enable cutefish-dm.service
            [[ $(readlink "$root/etc/systemd/system/display-manager.service") == /usr/lib/systemd/system/cutefish-dm.service ]]
            [[ -x $root/usr/libexec/uke-cutefish-firstboot && -x $root/usr/libexec/uke-cutefish-firstboot-backend ]]
            # Execute the packaged production validator on the native ARM64 worker.
            chroot "$root" /usr/libexec/uke-cutefish-firstboot-backend --self-test
            systemd-analyze --root="$root" verify cutefish-dm.service uke-cutefish-firstboot.service uke-cutefish-firstboot.socket uke-cutefish-firstboot@audit.service
            awk -F: '$1=="root" {if ($2!~/^[!*]/) exit 1; found=1} END {if(!found)exit 1}' "$root/etc/shadow"
            printf '{"account_setup":"uke-cutefish-firstboot","credentials_included":false,"firstboot_backend_input_tests":true,"systemd_units_verified":true,"root_password_locked":true,"graphical_login_hardware_tested":false,"firstboot_hardware_tested":false,"autologin_enabled":false,"remote_password_login":false,"passwordless_sudo":false,"validation_status":"build-verified-hardware-untested"}\n' > "$receipt";;
        *) return 1;;
    esac
    # Setup and greeter users are system accounts. Every image starts without a human account.
    awk -F: '$3>=1000 && $3<65534 {exit 1}' "$root/etc/passwd"
    systemctl --root="$root" set-default graphical.target
}
