#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/common.sh"

require_cmd find install make "$CC" rsync cpio gzip openssl date yes grep sed meson ninja gperf awk seq readlink ln mkdir
ensure_dirs

ROOTFS_USER=${ROOTFS_USER:-forge}
ROOTFS_USER_UID=${ROOTFS_USER_UID:-1000}
ROOTFS_ROOT_PASSWORD=${ROOTFS_ROOT_PASSWORD:-forge}
ROOTFS_USER_PASSWORD=${ROOTFS_USER_PASSWORD:-forge}
ROOTFS_HOSTNAME=${ROOTFS_HOSTNAME:-forgeos-arm64}
NIX_BUILD_USERS=${NIX_BUILD_USERS:-32}

SYSTEMD_CROSS_FILE=${SYSTEMD_CROSS_FILE:-"$BUILD_DIR/systemd-arm64.cross"}
SYSTEMD_PKG_CONFIG_LIBDIR=${SYSTEMD_PKG_CONFIG_LIBDIR:-/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig:/usr/aarch64-linux-gnu/lib/pkgconfig}
SYSTEMD_PKG_CONFIG_SYSROOT_DIR=${SYSTEMD_PKG_CONFIG_SYSROOT_DIR:-}
SYSTEMD_RUNTIME_LIB_DIRS=${SYSTEMD_RUNTIME_LIB_DIRS:-/usr/aarch64-linux-gnu/lib:/lib/aarch64-linux-gnu:/usr/lib/aarch64-linux-gnu}
SYSTEMD_MESON_ARGS=${SYSTEMD_MESON_ARGS:-}

build_busybox() {
    [[ -d "$BUSYBOX_SRC_DIR" ]] || "$ROOT_DIR/scripts/fetch-sources.sh"

    msg "configuring BusyBox ${BUSYBOX_VERSION} rescue utilities"
    rm -rf "$BUSYBOX_BUILD_DIR" "$BUSYBOX_INSTALL_DIR"
    mkdir -p "$BUSYBOX_BUILD_DIR" "$BUSYBOX_INSTALL_DIR"

    make -C "$BUSYBOX_SRC_DIR" O="$BUSYBOX_BUILD_DIR" \
        ARCH="$KERNEL_MAKE_ARCH" CROSS_COMPILE="$CROSS_COMPILE" defconfig
    apply_kconfig_fragment "$BUSYBOX_BUILD_DIR/.config" "$ROOT_DIR/config/busybox.fragment"
    if ! make -C "$BUSYBOX_SRC_DIR" O="$BUSYBOX_BUILD_DIR" \
        ARCH="$KERNEL_MAKE_ARCH" CROSS_COMPILE="$CROSS_COMPILE" olddefconfig; then
        yes "" | make -C "$BUSYBOX_SRC_DIR" O="$BUSYBOX_BUILD_DIR" \
            ARCH="$KERNEL_MAKE_ARCH" CROSS_COMPILE="$CROSS_COMPILE" oldconfig
    fi

    msg "building static BusyBox ${BUSYBOX_VERSION}"
    make -C "$BUSYBOX_SRC_DIR" O="$BUSYBOX_BUILD_DIR" \
        ARCH="$KERNEL_MAKE_ARCH" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS"
    make -C "$BUSYBOX_SRC_DIR" O="$BUSYBOX_BUILD_DIR" \
        ARCH="$KERNEL_MAKE_ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
        CONFIG_PREFIX="$BUSYBOX_INSTALL_DIR" install
}

write_systemd_cross_file() {
    local ar_tool="${CROSS_COMPILE}ar"
    local strip_tool="${CROSS_COMPILE}strip"
    local pkg_config_tool="${PKG_CONFIG:-pkg-config}"

    command -v "$ar_tool" >/dev/null 2>&1 || ar_tool=ar
    command -v "$strip_tool" >/dev/null 2>&1 || strip_tool=strip

    cat > "$SYSTEMD_CROSS_FILE" <<EOF
[binaries]
c = '$CC'
ar = '$ar_tool'
strip = '$strip_tool'
pkgconfig = '$pkg_config_tool'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[properties]
needs_exe_wrapper = true
EOF
}

meson_has_option() {
    local option=$1

    grep -Eq "option\\(['\"]${option}['\"]" "$SYSTEMD_SRC_DIR/meson_options.txt" 2>/dev/null
}

add_meson_option() {
    local option=$1
    local value=$2

    if meson_has_option "$option"; then
        systemd_meson_args+=("-D${option}=${value}")
    fi
}

build_systemd() {
    local extra_args=()
    local systemd_binary="$SYSTEMD_INSTALL_DIR/usr/lib/systemd/systemd"

    if [[ -x "$systemd_binary" ]]; then
        msg "using cached systemd install tree"
        return
    fi

    [[ -d "$SYSTEMD_SRC_DIR" ]] || "$ROOT_DIR/scripts/fetch-sources.sh"

    msg "configuring systemd ${SYSTEMD_VERSION}"
    rm -rf "$SYSTEMD_BUILD_DIR" "$SYSTEMD_INSTALL_DIR"
    mkdir -p "$SYSTEMD_BUILD_DIR" "$SYSTEMD_INSTALL_DIR"
    write_systemd_cross_file

    systemd_meson_args=(
        setup "$SYSTEMD_BUILD_DIR" "$SYSTEMD_SRC_DIR"
        --cross-file "$SYSTEMD_CROSS_FILE"
        --prefix=/usr
        --sysconfdir=/etc
        --localstatedir=/var
        --libdir=lib
    )

    add_meson_option mode release
    add_meson_option man false
    add_meson_option html false
    add_meson_option tests false
    add_meson_option install-tests false
    add_meson_option translations false
    add_meson_option firstboot false
    add_meson_option homed false
    add_meson_option logind false
    add_meson_option machined false
    add_meson_option portabled false
    add_meson_option oomd false
    add_meson_option repart false
    add_meson_option sysupdate false
    add_meson_option userdb false
    add_meson_option networkd true
    add_meson_option resolved true
    add_meson_option timesyncd true
    add_meson_option tmpfiles true
    add_meson_option sysusers true
    add_meson_option randomseed true

    if [[ -n "$SYSTEMD_MESON_ARGS" ]]; then
        # shellcheck disable=SC2206
        extra_args=($SYSTEMD_MESON_ARGS)
        systemd_meson_args+=("${extra_args[@]}")
    fi

    PKG_CONFIG_LIBDIR="$SYSTEMD_PKG_CONFIG_LIBDIR" \
    PKG_CONFIG_SYSROOT_DIR="$SYSTEMD_PKG_CONFIG_SYSROOT_DIR" \
        meson "${systemd_meson_args[@]}"

    msg "building systemd ${SYSTEMD_VERSION}"
    ninja -C "$SYSTEMD_BUILD_DIR" -j"$JOBS"
    DESTDIR="$SYSTEMD_INSTALL_DIR" ninja -C "$SYSTEMD_BUILD_DIR" install

    [[ -x "$systemd_binary" ]] || die "systemd install did not produce $systemd_binary"
}

runtime_library_paths() {
    local path

    printf '%s\n' "$ROOTFS_STAGING_DIR/usr/lib"
    printf '%s\n' "$ROOTFS_STAGING_DIR/usr/lib/systemd"
    printf '%s\n' "$ROOTFS_STAGING_DIR/usr/lib/aarch64-linux-gnu"
    printf '%s\n' "$ROOTFS_STAGING_DIR/lib"
    printf '%s\n' "$ROOTFS_STAGING_DIR/lib/aarch64-linux-gnu"
    IFS=: read -ra paths <<< "$SYSTEMD_RUNTIME_LIB_DIRS"
    for path in "${paths[@]}"; do
        [[ -n "$path" ]] && printf '%s\n' "$path"
    done
}

find_runtime_library() {
    local name=$1
    local dir

    while IFS= read -r dir; do
        [[ -f "$dir/$name" ]] || continue
        printf '%s\n' "$dir/$name"
        return 0
    done < <(runtime_library_paths)

    return 1
}

copy_runtime_library() {
    local source=$1
    local name=${source##*/}

    mkdir -p "$ROOTFS_STAGING_DIR/usr/lib/aarch64-linux-gnu" "$ROOTFS_STAGING_DIR/lib/aarch64-linux-gnu"
    install -m 0644 "$source" "$ROOTFS_STAGING_DIR/usr/lib/aarch64-linux-gnu/$name"
    ln -sfn "../../usr/lib/aarch64-linux-gnu/$name" "$ROOTFS_STAGING_DIR/lib/aarch64-linux-gnu/$name"
}

copy_dynamic_interpreter() {
    local readelf_tool=$1
    local binary=$2
    local interpreter
    local name
    local found

    interpreter=$("$readelf_tool" -l "$binary" 2>/dev/null | awk -F': ' '/Requesting program interpreter/ { gsub(/]/, "", $2); print $2; exit }')
    [[ -n "$interpreter" ]] || return 0

    name=${interpreter##*/}
    if [[ -f "$ROOTFS_STAGING_DIR$interpreter" ]]; then
        return 0
    fi

    found=$(find_runtime_library "$name" || true)
    [[ -n "$found" ]] || die "could not locate dynamic interpreter $name; set SYSTEMD_RUNTIME_LIB_DIRS"

    install -Dm755 "$found" "$ROOTFS_STAGING_DIR$interpreter"
}

copy_systemd_runtime_libraries() {
    local readelf_tool="${READELF:-${CROSS_COMPILE}readelf}"
    local item
    local needed
    local lib
    local queue=()
    local next=()
    local seen_key
    declare -A seen=()

    command -v "$readelf_tool" >/dev/null 2>&1 || die "missing required command: $readelf_tool"

    while IFS= read -r item; do
        queue+=("$item")
    done < <(
        find "$ROOTFS_STAGING_DIR/usr/lib/systemd" "$ROOTFS_STAGING_DIR/usr/bin" \
            -type f -perm /111 -print 2>/dev/null
    )

    while [[ "${#queue[@]}" -gt 0 ]]; do
        next=()
        for item in "${queue[@]}"; do
            [[ -f "$item" ]] || continue
            seen_key=$(readlink -f "$item")
            [[ -n "${seen[$seen_key]:-}" ]] && continue
            seen[$seen_key]=1

            copy_dynamic_interpreter "$readelf_tool" "$item"

            while IFS= read -r needed; do
                [[ -n "$needed" ]] || continue
                lib=$(find_runtime_library "$needed" || true)
                [[ -n "$lib" ]] || die "could not locate runtime library $needed; set SYSTEMD_RUNTIME_LIB_DIRS"
                copy_runtime_library "$lib"
                next+=("$lib")
            done < <("$readelf_tool" -d "$item" 2>/dev/null | awk -F'[][]' '/NEEDED/ { print $2 }')
        done
        queue=("${next[@]}")
    done
}

write_identity_files() {
    local today
    local root_hash
    local user_hash
    local user
    local uid
    local members=
    local index

    today=$(($(date +%s) / 86400))
    root_hash=$(openssl passwd -6 -salt root "$ROOTFS_ROOT_PASSWORD")
    user_hash=$(openssl passwd -6 -salt "$ROOTFS_USER" "$ROOTFS_USER_PASSWORD")

    cat > "$ROOTFS_STAGING_DIR/etc/passwd" <<EOF
root:x:0:0:root:/root:/bin/sh
systemd-journal:x:190:190:systemd Journal:/var/log/journal:/bin/false
systemd-network:x:192:192:systemd Network Management:/:/bin/false
systemd-resolve:x:193:193:systemd Resolver:/:/bin/false
systemd-timesync:x:194:194:systemd Time Synchronization:/:/bin/false
$ROOTFS_USER:x:$ROOTFS_USER_UID:$ROOTFS_USER_UID:ForgeOS User:/home/$ROOTFS_USER:/bin/sh
nobody:x:65534:65534:nobody:/var/empty:/bin/false
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/group" <<EOF
root:x:0:
tty:x:5:
disk:x:6:
kmem:x:9:
audio:x:29:$ROOTFS_USER
video:x:44:$ROOTFS_USER
utmp:x:43:
users:x:100:$ROOTFS_USER
input:x:104:$ROOTFS_USER
netdev:x:108:$ROOTFS_USER
systemd-journal:x:190:
systemd-network:x:192:
systemd-resolve:x:193:
systemd-timesync:x:194:
$ROOTFS_USER:x:$ROOTFS_USER_UID:
nobody:x:65534:
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/shadow" <<EOF
root:$root_hash:$today:0:99999:7:::
systemd-journal:!:$today:0:99999:7:::
systemd-network:!:$today:0:99999:7:::
systemd-resolve:!:$today:0:99999:7:::
systemd-timesync:!:$today:0:99999:7:::
$ROOTFS_USER:$user_hash:$today:0:99999:7:::
nobody:!:$today:0:99999:7:::
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/gshadow" <<EOF
root:*::
tty:*::
disk:*::
kmem:*::
audio:*::$ROOTFS_USER
video:*::$ROOTFS_USER
utmp:*::
users:*::$ROOTFS_USER
input:*::$ROOTFS_USER
netdev:*::$ROOTFS_USER
systemd-journal:*::
systemd-network:*::
systemd-resolve:*::
systemd-timesync:*::
$ROOTFS_USER:*::
nobody:*::
EOF

    for index in $(seq 1 "$NIX_BUILD_USERS"); do
        user="nixbld$index"
        uid=$((30000 + index))
        members=${members:+$members,}$user
        printf '%s:x:%s:30000:Nix build user %s:/var/empty:/bin/false\n' "$user" "$uid" "$index" >> "$ROOTFS_STAGING_DIR/etc/passwd"
        printf '%s:!:%s:0:99999:7:::\n' "$user" "$today" >> "$ROOTFS_STAGING_DIR/etc/shadow"
    done
    printf 'nixbld:x:30000:%s\n' "$members" >> "$ROOTFS_STAGING_DIR/etc/group"
    printf 'nixbld:*::%s\n' "$members" >> "$ROOTFS_STAGING_DIR/etc/gshadow"

    chmod 0644 "$ROOTFS_STAGING_DIR/etc/passwd" "$ROOTFS_STAGING_DIR/etc/group"
    chmod 0600 "$ROOTFS_STAGING_DIR/etc/shadow" "$ROOTFS_STAGING_DIR/etc/gshadow"

    printf '%s\n' "$ROOTFS_HOSTNAME" > "$ROOTFS_STAGING_DIR/etc/hostname"
    cat > "$ROOTFS_STAGING_DIR/etc/os-release" <<EOF
NAME=ForgeOS ARM64
ID=forgeos-arm64
PRETTY_NAME="ForgeOS ARM64 systemd + Nix"
VERSION="${KERNEL_VERSION}"
BUILD_ID="systemd-${SYSTEMD_VERSION}-nix-${NIX_VERSION}"
EOF
    cat > "$ROOTFS_STAGING_DIR/etc/issue" <<'EOF'
ForgeOS ARM64 systemd + Nix \r on \m

EOF
    cat > "$ROOTFS_STAGING_DIR/etc/profile" <<'EOF'
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
for profile in /etc/profile.d/*.sh; do
    [ -r "$profile" ] && . "$profile"
done
unset profile
export PS1='\u@\h:\w\$ '
umask 022
EOF
    cat > "$ROOTFS_STAGING_DIR/etc/shells" <<'EOF'
/bin/sh
/bin/ash
EOF
    cat > "$ROOTFS_STAGING_DIR/etc/securetty" <<'EOF'
console
tty1
ttyAMA0
EOF
    cat > "$ROOTFS_STAGING_DIR/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
shadow: files
hosts: files dns
networks: files
protocols: files
services: files
EOF
    cat > "$ROOTFS_STAGING_DIR/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 $ROOTFS_HOSTNAME
::1 localhost ip6-localhost ip6-loopback
EOF
    printf 'LANG=C.UTF-8\n' > "$ROOTFS_STAGING_DIR/etc/locale.conf"
    : > "$ROOTFS_STAGING_DIR/etc/machine-id"
    printf 'ForgeOS rootfs: Linux %s + systemd %s + Nix %s\n' \
        "$KERNEL_VERSION" "$SYSTEMD_VERSION" "$NIX_VERSION" > "$ROOTFS_STAGING_DIR/etc/forgeos-systemd-nix"
}

write_fstab() {
    cat > "$ROOTFS_STAGING_DIR/etc/fstab" <<'EOF'
proc     /proc proc     defaults        0 0
sysfs    /sys  sysfs    defaults        0 0
devtmpfs /dev  devtmpfs mode=0755,nosuid 0 0
tmpfs    /run  tmpfs    mode=0755,nosuid,nodev 0 0
tmpfs    /tmp  tmpfs    mode=1777,nosuid,nodev 0 0
EOF
}

write_systemd_units() {
    mkdir -p \
        "$ROOTFS_STAGING_DIR/etc/systemd/network" \
        "$ROOTFS_STAGING_DIR/etc/systemd/system" \
        "$ROOTFS_STAGING_DIR/usr/lib/tmpfiles.d"

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/network/20-dhcp.network" <<'EOF'
[Match]
Name=en* eth*

[Network]
DHCP=yes
IPv6AcceptRA=yes
EOF

    rm -f "$ROOTFS_STAGING_DIR/etc/resolv.conf"
    ln -s ../run/systemd/resolve/resolv.conf "$ROOTFS_STAGING_DIR/etc/resolv.conf"

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/system/forgeos-getty@.service" <<'EOF'
[Unit]
Description=ForgeOS console login on %I
After=systemd-user-sessions.service
Before=getty.target
IgnoreOnIsolate=yes
ConditionPathExists=/dev/%I

[Service]
ExecStart=-/sbin/getty 38400 %I linux
Restart=always
RestartSec=0
Type=idle
TTYPath=/dev/%I
TTYReset=yes
TTYVHangup=yes
KillMode=process

[Install]
WantedBy=getty.target
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/system/forgeos-serial-getty@.service" <<'EOF'
[Unit]
Description=ForgeOS serial login on %I
After=systemd-user-sessions.service
Before=getty.target
IgnoreOnIsolate=yes
ConditionPathExists=/dev/%I

[Service]
ExecStart=-/sbin/getty -L 115200 %I vt100
Restart=always
RestartSec=0
Type=idle
TTYPath=/dev/%I
TTYReset=yes
TTYVHangup=yes
KillMode=process

[Install]
WantedBy=getty.target
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/system/forgeos-console-banner.service" <<'EOF'
[Unit]
Description=Print ForgeOS console banner
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/sbin/forgeos-console-banner

[Install]
WantedBy=multi-user.target
EOF

    cat > "$ROOTFS_STAGING_DIR/etc/systemd/system/forgeos-bootdiag.service" <<'EOF'
[Unit]
Description=Record ForgeOS boot diagnostics
DefaultDependencies=no
After=local-fs.target systemd-udev-settle.service
Before=multi-user.target

[Service]
Type=oneshot
ExecStart=/sbin/forgeos-bootdiag userspace-start

[Install]
WantedBy=multi-user.target
EOF

    cat > "$ROOTFS_STAGING_DIR/usr/lib/tmpfiles.d/forgeos.conf" <<'EOF'
d /run/lock 0755 root root - -
d /var/log/journal 2755 root systemd-journal - -
d /var/lib/systemd 0755 root root - -
d /var/lib/systemd/timesync 0755 systemd-timesync systemd-timesync - -
d /var/empty 0755 root root - -
EOF
}

unit_path() {
    local unit=$1
    local template=

    if [[ "$unit" == *@*.service && "$unit" != *@.service ]]; then
        template="${unit%@*}@.service"
    fi

    if [[ -e "$ROOTFS_STAGING_DIR/usr/lib/systemd/system/$unit" ]]; then
        printf '/usr/lib/systemd/system/%s\n' "$unit"
    elif [[ -e "$ROOTFS_STAGING_DIR/lib/systemd/system/$unit" ]]; then
        printf '/lib/systemd/system/%s\n' "$unit"
    elif [[ -e "$ROOTFS_STAGING_DIR/etc/systemd/system/$unit" ]]; then
        printf '/etc/systemd/system/%s\n' "$unit"
    elif [[ -n "$template" && -e "$ROOTFS_STAGING_DIR/usr/lib/systemd/system/$template" ]]; then
        printf '/usr/lib/systemd/system/%s\n' "$template"
    elif [[ -n "$template" && -e "$ROOTFS_STAGING_DIR/lib/systemd/system/$template" ]]; then
        printf '/lib/systemd/system/%s\n' "$template"
    elif [[ -n "$template" && -e "$ROOTFS_STAGING_DIR/etc/systemd/system/$template" ]]; then
        printf '/etc/systemd/system/%s\n' "$template"
    else
        return 1
    fi
}

enable_unit() {
    local unit=$1
    local target=$2
    local source

    source=$(unit_path "$unit") || return 0
    mkdir -p "$ROOTFS_STAGING_DIR/etc/systemd/system/$target.wants"
    ln -sfn "$source" "$ROOTFS_STAGING_DIR/etc/systemd/system/$target.wants/$unit"
}

configure_systemd_boot() {
    local multi_user_target
    local systemd_binary=/usr/lib/systemd/systemd

    [[ -x "$ROOTFS_STAGING_DIR$systemd_binary" ]] || die "missing systemd binary at $systemd_binary"
    ln -sfn ../usr/lib/systemd/systemd "$ROOTFS_STAGING_DIR/sbin/init"

    multi_user_target=$(unit_path multi-user.target) || die "systemd did not install multi-user.target"
    ln -sfn "$multi_user_target" "$ROOTFS_STAGING_DIR/etc/systemd/system/default.target"

    enable_unit forgeos-getty@tty1.service getty.target
    enable_unit forgeos-serial-getty@ttyAMA0.service getty.target
    enable_unit forgeos-console-banner.service multi-user.target
    enable_unit forgeos-bootdiag.service multi-user.target

    enable_unit systemd-journald.socket sockets.target
    enable_unit systemd-journald-dev-log.socket sockets.target
    enable_unit systemd-udevd-control.socket sockets.target
    enable_unit systemd-udevd-kernel.socket sockets.target
    enable_unit systemd-udevd.service sysinit.target
    enable_unit systemd-networkd.service multi-user.target
    enable_unit systemd-networkd.socket sockets.target
    enable_unit systemd-resolved.service sysinit.target
    enable_unit systemd-resolved-varlink.socket sockets.target
    enable_unit systemd-timesyncd.service sysinit.target

    enable_unit forgeos-nix-bootstrap.service sysinit.target
    enable_unit nix-daemon.service multi-user.target
    enable_unit nix-daemon.socket sockets.target
}

install_forgeos_helpers() {
    install -Dm755 "$OVERLAY_DIR/init" "$ROOTFS_STAGING_DIR/init"
    install -Dm755 "$OVERLAY_DIR/sbin/forgeos-switch-root" "$ROOTFS_STAGING_DIR/sbin/forgeos-switch-root"
    install -Dm755 "$OVERLAY_DIR/sbin/forgeos-bootdiag" "$ROOTFS_STAGING_DIR/sbin/forgeos-bootdiag"
    install -Dm755 "$OVERLAY_DIR/sbin/forgeos-console-banner" "$ROOTFS_STAGING_DIR/sbin/forgeos-console-banner"
    install -Dm755 "$OVERLAY_DIR/usr/share/udhcpc/default.script" \
        "$ROOTFS_STAGING_DIR/usr/share/udhcpc/default.script"
}

assemble_rootfs() {
    msg "assembling systemd + Nix ARM64 root filesystem"

    [[ "$ARCH" == "arm64" ]] || die "ARM64 rootfs requires ARCH=arm64"
    [[ -f "$KERNEL_IMAGE" ]] || "$ROOT_DIR/scripts/build-kernel.sh"
    [[ -d "$MODULES_STAGING_DIR/lib/modules" ]] || "$ROOT_DIR/scripts/build-kernel.sh"

    if [[ -d "$ROOTFS_STAGING_DIR" ]]; then
        chmod -R u+w "$ROOTFS_STAGING_DIR" 2>/dev/null || true
        rm -rf "$ROOTFS_STAGING_DIR" || die "could not remove $ROOTFS_STAGING_DIR; rerun with sufficient permissions"
    fi

    mkdir -p "$ROOTFS_STAGING_DIR"
    rsync -a "$BUSYBOX_INSTALL_DIR/" "$ROOTFS_STAGING_DIR/"
    rsync -a "$SYSTEMD_INSTALL_DIR/" "$ROOTFS_STAGING_DIR/"

    mkdir -p \
        "$ROOTFS_STAGING_DIR"/{boot,dev,etc/profile.d,home,lib,mnt,media,proc,root,run,sbin,sys,tmp,usr/bin,usr/sbin,var} \
        "$ROOTFS_STAGING_DIR/home/$ROOTFS_USER" \
        "$ROOTFS_STAGING_DIR/var"/{empty,lib/systemd,log/journal,run,tmp}

    copy_systemd_runtime_libraries
    write_identity_files
    write_fstab
    write_systemd_units
    install_forgeos_helpers
    "$ROOT_DIR/scripts/stage-nix.sh"
    configure_systemd_boot

    rsync -a "$MODULES_STAGING_DIR/lib/" "$ROOTFS_STAGING_DIR/lib/"
    install -Dm644 "$KERNEL_IMAGE" "$ROOTFS_STAGING_DIR/boot/vmlinuz-${KERNEL_VERSION}-forge"

    chmod 0700 "$ROOTFS_STAGING_DIR/root" "$ROOTFS_STAGING_DIR/home/$ROOTFS_USER"
    chmod 1777 "$ROOTFS_STAGING_DIR/tmp" "$ROOTFS_STAGING_DIR/var/tmp"
}

build_busybox
build_systemd
assemble_rootfs

find "$ROOTFS_STAGING_DIR" -printf '%P\n' | LC_ALL=C sort > "$OUT_DIR/rootfs.manifest"
(
    cd "$ROOTFS_STAGING_DIR"
    find . -print0 | cpio --null -ov --format=newc --owner 0:0 2>/dev/null | gzip -9 > "$OUT_DIR/rootfs.cpio.gz"
)

msg "systemd + Nix ARM64 rootfs tree: $ROOTFS_STAGING_DIR"
msg "initramfs: $OUT_DIR/rootfs.cpio.gz"
