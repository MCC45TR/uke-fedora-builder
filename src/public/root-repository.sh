#!/usr/bin/env bash
# The assembly repository may be frozen; the delivered root uses its public channel.
public_root_repository() {
    local output=$1 project=$2 release=$3 mode=${4:-public} desktop=${5:-core} baseurl
    local allowed='uke-*,senemos-uke-linux-kernel-*' cutefish_packages
    case $project in uke-linux|uke-linux-dev) ;; *) return 1;; esac
    case $release in 44|45|rawhide) ;; *) return 1;; esac
    if [[ $project == uke-linux-dev || ${6:-} == 7.3.9-72.fc46 ]]; then
        [[ $release == rawhide ]] || return 1
        allowed+=',thirparty-repos,thirparty-repos-*,solidcraft,gstreamer1-plugins-good,gstreamer1-plugins-good-qt6,gstreamer1-plugins-bad-free,gstreamer1-plugins-bad-free-libs'
        if [[ $project == uke-linux ]]; then allowed+=,upower,upower-libs; fi
    fi
    if [[ $desktop == cutefish ]]; then
        [[ $project == uke-linux-dev && $release == rawhide ]] || return 1
        # shellcheck source=cutefish-profile.sh
        # shellcheck disable=SC1091
        source "$(dirname -- "${BASH_SOURCE[0]}")/cutefish-profile.sh"
        cutefish_packages=$(public_cutefish_profile '.repository_packages | join(",")') || return
        allowed+=,$cutefish_packages
    fi
    case $mode in
        public) baseurl=https://download.copr.fedorainfracloud.org/results/mcc45tr/$project/fedora-$release-\$basearch/;;
        copr-frozen)
            [[ $project == uke-linux-dev && $release == rawhide ]] || return 1
            baseurl=file:///inputs/target/rpms/uke;;
        *) return 1;;
    esac
    cat > "$output" <<REPO
[uke-selected]
name=Uke $project
baseurl=$baseurl
enabled=1
gpgcheck=1
repo_gpgcheck=0
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-uke-selected
skip_if_unavailable=False
priority=40
includepkgs=$allowed
REPO
}
