#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/common.sh"

require_cmd find openssl rsync cpio gzip grep sed date seq
ensure_dirs

ARM64_BOOTSTRAP_TOOL=${ARM64_BOOTSTRAP_TOOL:-auto}
ARM64_COMPONENTS=${ARM64_COMPONENTS:-main,contrib,non-free-firmware}
ARM64_USER=${ARM64_USER:-forge}
ARM64_USER_UID=${ARM64_USER_UID:-1000}
ARM64_USER_PASSWORD=${ARM64_USER_PASSWORD:-forge}
ARM64_PACKAGES=${ARM64_PACKAGES:-systemd-sysv dbus dbus-user-session sudo locales ca-certificates kmod iproute2 iputils-ping procps systemd-resolved systemd-timesyncd}

normalize_packages_csv() {
    local package_csv

    package_csv=${ARM64_PACKAGES//$'\n'/ }
    package_csv=${package_csv//$'\t'/ }
    package_csv=${package_csv// /,}
    while [[ "$package_csv" == *",,"* ]]; do
        package_csv=${package_csv//,,/,}
    done
    package_csv=${package_csv#,}
    package_csv=${package_csv%,}
    printf '%s\n' "$package_csv"
}

choose_bootstrap_tool() {
    case "$ARM64_BOOTSTRAP_TOOL" in
        auto)
            if command -v mmdebstrap >/dev/null 2>&1; then
                printf 'mmdebstrap\n'
            elif command -v debootstrap >/dev/null 2>&1; then
                printf 'debootstrap\n'
            else
                die "install mmdebstrap, or install debootstrap and run this target as root"
            fi
            ;;
        mmdebstrap|debootstrap)
            command -v "$ARM64_BOOTSTRAP_TOOL" >/dev/null 2>&1 || die "missing required command: $ARM64_BOOTSTRAP_TOOL"
            printf '%s\n' "$ARM64_BOOTSTRAP_TOOL"
            ;;
        *)
            die "unsupported ARM64_BOOTSTRAP_TOOL=$ARM64_BOOTSTRAP_TOOL"
            ;;
    esac
}

cleanup_chroot_mounts() {
    local mountpoint

    for mountpoint in \
        "$ROOTFS_STAGING_DIR/dev/pts" \
        "$ROOTFS_STAGING_DIR/dev" \
        "$ROOTFS_STAGING_DIR/proc" \
        "$ROOTFS_STAGING_DIR/sys"; do
        if mountpoint -q "$mountpoint"; then
            umount -R "$mountpoint"
        fi
    done
}

write_apt_sources() {
    cat > "$ROOTFS_STAGING_DIR/etc/apt/sources.list" <<EOF
deb $GNOME_MIRROR $GNOME_SUITE ${ARM64_COMPONENTS//,/ }
deb http://security.debian.org/debian-security ${GNOME_SUITE}-security ${ARM64_COMPONENTS//,/ }
deb $GNOME_MIRROR ${GNOME_SUITE}-updates ${ARM64_COMPONENTS//,/ }
EOF
}

bootstrap_with_mmdebstrap() {
    local package_csv

    require_cmd mmdebstrap
    package_csv=$(normalize_packages_csv)

    msg "bootstrapping Debian $GNOME_SUITE ARM64 console rootfs with mmdebstrap"
    DEBIAN_FRONTEND=noninteractive mmdebstrap \
        --mode=auto \
        --variant=apt \
        --architectures="$DEBIAN_ARCH" \
        --components="$ARM64_COMPONENTS" \
        --include="$package_csv" \
        "$GNOME_SUITE" \
        "$ROOTFS_STAGING_DIR" \
        "$GNOME_MIRROR"

    write_apt_sources
}

bootstrap_with_debootstrap() {
    require_cmd apt-get chroot debootstrap mount mountpoint umount
    [[ "$EUID" -eq 0 ]] || die "debootstrap mode must run as root; install mmdebstrap for rootless builds"

    msg "bootstrapping Debian $GNOME_SUITE ARM64 console rootfs with debootstrap"
    debootstrap \
        --arch="$DEBIAN_ARCH" \
        --components="$ARM64_COMPONENTS" \
        "$GNOME_SUITE" \
        "$ROOTFS_STAGING_DIR" \
        "$GNOME_MIRROR"

    write_apt_sources

    mount -t proc proc "$ROOTFS_STAGING_DIR/proc"
    mount -t sysfs sysfs "$ROOTFS_STAGING_DIR/sys"
    mount --rbind /dev "$ROOTFS_STAGING_DIR/dev"
    mount --make-rslave "$ROOTFS_STAGING_DIR/dev"
    trap cleanup_chroot_mounts EXIT

    msg "installing ARM64 console package set"
    chroot "$ROOTFS_STAGING_DIR" env DEBIAN_FRONTEND=noninteractive apt-get update
    chroot "$ROOTFS_STAGING_DIR" env DEBIAN_FRONTEND=noninteractive apt-get install -y $ARM64_PACKAGES
    chroot "$ROOTFS_STAGING_DIR" env DEBIAN_FRONTEND=noninteractive apt-get clean

    cleanup_chroot_mounts
    trap - EXIT
}

unit_path() {
    local unit=$1

    if [[ -e "$ROOTFS_STAGING_DIR/lib/systemd/system/$unit" ]]; then
        printf '/lib/systemd/system/%s\n' "$unit"
    else
        printf '/usr/lib/systemd/system/%s\n' "$unit"
    fi
}

enable_unit() {
    local unit=$1
    local target=$2
    local source

    source=$(unit_path "$unit")
    if [[ -e "$ROOTFS_STAGING_DIR$source" ]]; then
        mkdir -p "$ROOTFS_STAGING_DIR/etc/systemd/system/$target.wants"
        ln -sfn "$source" "$ROOTFS_STAGING_DIR/etc/systemd/system/$target.wants/$unit"
    fi
}

ensure_group() {
    local group=$1
    local gid=$2
    local group_file="$ROOTFS_STAGING_DIR/etc/group"

    grep -q "^${group}:" "$group_file" || printf '%s:x:%s:\n' "$group" "$gid" >> "$group_file"
}

add_group_member() {
    local group=$1
    local member=$2
    local group_file="$ROOTFS_STAGING_DIR/etc/group"
    local line
    local name
    local password
    local gid
    local members

    line=$(grep "^${group}:" "$group_file" || true)
    [[ -n "$line" ]] || return 0

    IFS=: read -r name password gid members <<< "$line"
    case ",$members," in
        *",$member,"*) return 0 ;;
    esac
    members=${members:+$members,}$member
    sed -i "s|^${group}:.*|${name}:${password}:${gid}:${members}|" "$group_file"
}

ensure_shadow_entry() {
    local user=$1
    local shadow_file="$ROOTFS_STAGING_DIR/etc/shadow"
    local today

    today=$(($(date +%s) / 86400))
    if ! grep -q "^${user}:" "$shadow_file"; then
        printf '%s:!:%s:0:99999:7:::\n' "$user" "$today" >> "$shadow_file"
    fi
}

ensure_gshadow_group() {
    local group=$1
    local members=$2
    local gshadow_file="$ROOTFS_STAGING_DIR/etc/gshadow"

    [[ -f "$gshadow_file" ]] || return 0
    if grep -q "^${group}:" "$gshadow_file"; then
        sed -i "s|^${group}:.*|${group}:*::${members}|" "$gshadow_file"
    else
        printf '%s:*::%s\n' "$group" "$members" >> "$gshadow_file"
    fi
}

configure_user() {
    local passwd_file="$ROOTFS_STAGING_DIR/etc/passwd"
    local shadow_file="$ROOTFS_STAGING_DIR/etc/shadow"
    local password_hash
    local today
    local home_dir="$ROOTFS_STAGING_DIR/home/$ARM64_USER"

    ensure_group "$ARM64_USER" "$ARM64_USER_UID"

    if ! grep -q "^${ARM64_USER}:" "$passwd_file"; then
        printf '%s:x:%s:%s:ForgeOS ARM64 User:/home/%s:/bin/bash\n' \
            "$ARM64_USER" "$ARM64_USER_UID" "$ARM64_USER_UID" "$ARM64_USER" >> "$passwd_file"
    fi

    password_hash=$(openssl passwd -6 -salt "$ARM64_USER" "$ARM64_USER_PASSWORD")
    today=$(($(date +%s) / 86400))
    if grep -q "^${ARM64_USER}:" "$shadow_file"; then
        sed -i "s|^${ARM64_USER}:.*|${ARM64_USER}:${password_hash}:${today}:0:99999:7:::|" "$shadow_file"
    else
        printf '%s:%s:%s:0:99999:7:::\n' "$ARM64_USER" "$password_hash" "$today" >> "$shadow_file"
    fi

    for group in sudo adm cdrom dip plugdev users video audio netdev; do
        add_group_member "$group" "$ARM64_USER"
    done

    mkdir -p "$home_dir"
    chmod 0700 "$home_dir"
    if [[ "$EUID" -eq 0 ]]; then
        chown -R "$ARM64_USER_UID:$ARM64_USER_UID" "$home_dir"
    fi

    mkdir -p "$ROOTFS_STAGING_DIR/etc/sudoers.d"
    printf '%s ALL=(ALL:ALL) ALL\n' "$ARM64_USER" > "$ROOTFS_STAGING_DIR/etc/sudoers.d/forgeos"
    chmod 0440 "$ROOTFS_STAGING_DIR/etc/sudoers.d/forgeos"
}

configure_nix_build_users() {
    local passwd_file="$ROOTFS_STAGING_DIR/etc/passwd"
    local group_file="$ROOTFS_STAGING_DIR/etc/group"
    local user
    local uid
    local members=

    ensure_group nixbld 30000

    for index in $(seq 1 32); do
        user="nixbld$index"
        uid=$((30000 + index))
        members=${members:+$members,}$user
        if ! grep -q "^${user}:" "$passwd_file"; then
            printf '%s:x:%s:30000:Nix build user %s:/var/empty:/sbin/nologin\n' \
                "$user" "$uid" "$index" >> "$passwd_file"
        fi
        ensure_shadow_entry "$user"
    done

    sed -i "s|^nixbld:.*|nixbld:x:30000:${members}|" "$group_file"
    ensure_gshadow_group nixbld "$members"
}

configure_identity() {
    mkdir -p "$ROOTFS_STAGING_DIR/etc/default"
    printf 'forgeos-arm64\n' > "$ROOTFS_STAGING_DIR/etc/hostname"
    cat > "$ROOTFS_STAGING_DIR/etc/os-release" <<EOF
NAME=ForgeOS ARM64
ID=forgeos-arm64
ID_LIKE=debian
PRETTY_NAME="ForgeOS ARM64 ($GNOME_SUITE userland)"
VERSION_CODENAME=$GNOME_SUITE
EOF
    printf 'LANG=en_US.UTF-8\n' > "$ROOTFS_STAGING_DIR/etc/default/locale"
    rm -f "$ROOTFS_STAGING_DIR/etc/machine-id"
    : > "$ROOTFS_STAGING_DIR/etc/machine-id"
}

configure_console_services() {
    local multi_user_target
    local getty_service
    local serial_getty_service

    multi_user_target=$(unit_path multi-user.target)
    getty_service=$(unit_path getty@.service)
    serial_getty_service=$(unit_path serial-getty@.service)

    mkdir -p \
        "$ROOTFS_STAGING_DIR/etc/systemd/network" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/getty.target.wants" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/multi-user.target.wants" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/sockets.target.wants" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/sysinit.target.wants"

    ln -sfn "$multi_user_target" "$ROOTFS_STAGING_DIR/etc/systemd/system/default.target"
    ln -sfn "$getty_service" "$ROOTFS_STAGING_DIR/etc/systemd/system/getty.target.wants/getty@tty1.service"
    ln -sfn "$serial_getty_service" "$ROOTFS_STAGING_DIR/etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service"

    enable_unit dbus.service multi-user.target
    enable_unit dbus.socket sockets.target
    enable_unit systemd-networkd.service multi-user.target
    enable_unit systemd-networkd.socket sockets.target
    enable_unit systemd-resolved.service sysinit.target
    enable_unit systemd-resolved-varlink.socket sockets.target
    enable_unit systemd-timesyncd.service sysinit.target

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/network/20-dhcp.network" <<'EOF'
[Match]
Name=en* eth*

[Network]
DHCP=yes
IPv6AcceptRA=yes
EOF

    rm -f "$ROOTFS_STAGING_DIR/etc/resolv.conf"
    ln -s ../run/systemd/resolve/resolv.conf "$ROOTFS_STAGING_DIR/etc/resolv.conf"

    if [[ -f "$OVERLAY_DIR/etc/systemd/system/forgeos-home-ownership.service" ]]; then
        install -Dm644 \
            "$OVERLAY_DIR/etc/systemd/system/forgeos-home-ownership.service" \
            "$ROOTFS_STAGING_DIR/etc/systemd/system/forgeos-home-ownership.service"
        ln -sfn /etc/systemd/system/forgeos-home-ownership.service \
            "$ROOTFS_STAGING_DIR/etc/systemd/system/multi-user.target.wants/forgeos-home-ownership.service"
    fi
}

enable_nix_services() {
    ln -sfn /etc/systemd/system/forgeos-nix-bootstrap.service \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/sysinit.target.wants/forgeos-nix-bootstrap.service"
    ln -sfn /etc/systemd/system/nix-daemon.service \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/multi-user.target.wants/nix-daemon.service"
    ln -sfn /etc/systemd/system/nix-daemon.socket \
        "$ROOTFS_STAGING_DIR/etc/systemd/system/sockets.target.wants/nix-daemon.socket"
}

msg "assembling ARM64 root filesystem"
BOOTSTRAP_TOOL=$(choose_bootstrap_tool)

[[ "$ARCH" == "arm64" ]] || die "ARM64 rootfs requires ARCH=arm64"
[[ -f "$KERNEL_IMAGE" ]] || "$ROOT_DIR/scripts/build-kernel.sh"
[[ -d "$MODULES_STAGING_DIR/lib/modules" ]] || "$ROOT_DIR/scripts/build-kernel.sh"

if [[ -d "$ROOTFS_STAGING_DIR" ]]; then
    chmod -R u+w "$ROOTFS_STAGING_DIR" 2>/dev/null || true
    rm -rf "$ROOTFS_STAGING_DIR" || die "could not remove $ROOTFS_STAGING_DIR; rerun with sufficient permissions"
fi
mkdir -p "$ROOTFS_STAGING_DIR"

case "$BOOTSTRAP_TOOL" in
    mmdebstrap)
        bootstrap_with_mmdebstrap
        ;;
    debootstrap)
        bootstrap_with_debootstrap
        ;;
esac

msg "configuring ForgeOS ARM64 defaults"
configure_identity
configure_user
configure_nix_build_users
configure_console_services
"$ROOT_DIR/scripts/stage-nix.sh"
enable_nix_services

mkdir -p "$ROOTFS_STAGING_DIR/lib" "$ROOTFS_STAGING_DIR/boot"
rsync -a "$MODULES_STAGING_DIR/lib/" "$ROOTFS_STAGING_DIR/lib/"
install -Dm644 "$KERNEL_IMAGE" "$ROOTFS_STAGING_DIR/boot/vmlinuz-${KERNEL_VERSION}-forge"

chmod 700 "$ROOTFS_STAGING_DIR/root" "$ROOTFS_STAGING_DIR/home/$ARM64_USER" 2>/dev/null || true
[[ ! -f "$ROOTFS_STAGING_DIR/etc/shadow" ]] || chmod 600 "$ROOTFS_STAGING_DIR/etc/shadow"
[[ ! -f "$ROOTFS_STAGING_DIR/etc/gshadow" ]] || chmod 600 "$ROOTFS_STAGING_DIR/etc/gshadow"

find "$ROOTFS_STAGING_DIR" -printf '%P\n' | LC_ALL=C sort > "$OUT_DIR/rootfs.manifest"
(
    cd "$ROOTFS_STAGING_DIR"
    find . -print0 | cpio --null -ov --format=newc --owner 0:0 2>/dev/null | gzip -9 > "$OUT_DIR/rootfs.cpio.gz"
)

msg "ARM64 rootfs tree: $ROOTFS_STAGING_DIR"
msg "initramfs: $OUT_DIR/rootfs.cpio.gz"
