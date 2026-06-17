#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DOWNLOAD_DIR=${DOWNLOAD_DIR:-"$ROOT_DIR/downloads"}
SOURCE_DIR=${SOURCE_DIR:-"$ROOT_DIR/sources"}
BUILD_DIR=${BUILD_DIR:-"$ROOT_DIR/build"}
STAGING_DIR=${STAGING_DIR:-"$ROOT_DIR/staging"}
OUT_DIR=${OUT_DIR:-"$ROOT_DIR/out"}
OVERLAY_DIR=${OVERLAY_DIR:-"$ROOT_DIR/overlay/rootfs"}

ARCH=${ARCH:-arm64}
KERNEL_VERSION=${KERNEL_VERSION:-7.1}
BUSYBOX_VERSION=${BUSYBOX_VERSION:-1.36.1}
SYSTEMD_VERSION=${SYSTEMD_VERSION:-256}
NIX_VERSION=${NIX_VERSION:-2.34.0}
NIX_SYSTEM=${NIX_SYSTEM:-aarch64-linux}
DESKTOP=${DESKTOP:-console}
ROOT_LABEL=${ROOT_LABEL:-FORGE_ROOT}
EFI_LABEL=${EFI_LABEL:-FORGE_EFI}
case "$ARCH" in
    arm64|aarch64)
        ARCH=arm64
        ;;
    *)
        printf 'error: ForgeOS ARM64 supports ARCH=arm64 only, got ARCH=%s\n' "$ARCH" >&2
        exit 1
        ;;
esac
case "$DESKTOP" in
    console) ;;
    *)
        printf 'error: unsupported DESKTOP=%s; ForgeOS ARM64 is source-built console only\n' "$DESKTOP" >&2
        exit 1
        ;;
esac
if [[ -z "${IMAGE_SIZE_MIB:-}" ]]; then
    IMAGE_SIZE_MIB=4096
fi
ESP_SIZE_MIB=${ESP_SIZE_MIB:-256}
BOOTLOADER=${BOOTLOADER:-grub}
SECURE_BOOT=${SECURE_BOOT:-0}
SECURE_BOOT_KEY=${SECURE_BOOT_KEY:-}
SECURE_BOOT_CERT=${SECURE_BOOT_CERT:-}
SECURE_BOOT_KEY_DIR=${SECURE_BOOT_KEY_DIR:-"$OUT_DIR/secure-boot"}
SECURE_BOOT_COMMON_NAME=${SECURE_BOOT_COMMON_NAME:-ForgeOS Secure Boot}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
CROSS_COMPILE=${CROSS_COMPILE:-}
if [[ -z "$CROSS_COMPILE" && "$(uname -m)" != "aarch64" ]]; then
    CROSS_COMPILE=aarch64-linux-gnu-
fi
CC=${CC:-${CROSS_COMPILE}gcc}

KERNEL_MAKE_ARCH=arm64
KERNEL_DEFCONFIG=${KERNEL_DEFCONFIG:-defconfig}
KERNEL_IMAGE_TARGET=${KERNEL_IMAGE_TARGET:-Image}
KERNEL_IMAGE_RELATIVE=${KERNEL_IMAGE_RELATIVE:-arch/arm64/boot/Image}
KERNEL_IMAGE_NAME=${KERNEL_IMAGE_NAME:-Image}
KERNEL_IMAGE="$OUT_DIR/$KERNEL_IMAGE_NAME"
IMAGE_NAME=${IMAGE_NAME:-"forgeos-arm64-${KERNEL_VERSION}.img"}
IMAGE_PATH="$OUT_DIR/$IMAGE_NAME"
EFI_BOOT_NAME=${EFI_BOOT_NAME:-BOOTAA64.EFI}
EFI_LOADER="$OUT_DIR/$EFI_BOOT_NAME"
EFI_KERNEL="$OUT_DIR/FORGEOS.EFI"
GRUB_PLATFORM=${GRUB_PLATFORM:-arm64-efi}
SERIAL_CONSOLE=${SERIAL_CONSOLE:-ttyAMA0,115200}
QEMU_SYSTEM=${QEMU_SYSTEM:-qemu-system-aarch64}
QEMU_MACHINE=${QEMU_MACHINE:-virt}
QEMU_CPU=${QEMU_CPU:-max}

KERNEL_MAJOR=${KERNEL_VERSION%%.*}
KERNEL_TARBALL="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_MAJOR}.x/${KERNEL_TARBALL}"
BUSYBOX_TARBALL="busybox-${BUSYBOX_VERSION}.tar.bz2"
BUSYBOX_URL="https://busybox.net/downloads/${BUSYBOX_TARBALL}"
SYSTEMD_TARBALL="systemd-${SYSTEMD_VERSION}.tar.gz"
SYSTEMD_URL="https://github.com/systemd/systemd/archive/refs/tags/v${SYSTEMD_VERSION}.tar.gz"
NIX_TARBALL="nix-${NIX_VERSION}-${NIX_SYSTEM}.tar.xz"
NIX_URL="https://releases.nixos.org/nix/nix-${NIX_VERSION}/${NIX_TARBALL}"

KERNEL_SRC_DIR="$SOURCE_DIR/linux-${KERNEL_VERSION}"
BUSYBOX_SRC_DIR="$SOURCE_DIR/busybox-${BUSYBOX_VERSION}"
SYSTEMD_SRC_DIR="$SOURCE_DIR/systemd-${SYSTEMD_VERSION}"
NIX_SRC_DIR="$SOURCE_DIR/nix-${NIX_VERSION}-${NIX_SYSTEM}"
KERNEL_BUILD_DIR="$BUILD_DIR/linux-${KERNEL_VERSION}"
BUSYBOX_BUILD_DIR="$BUILD_DIR/busybox-${BUSYBOX_VERSION}"
BUSYBOX_INSTALL_DIR="$BUILD_DIR/busybox-rootfs"
SYSTEMD_BUILD_DIR="$BUILD_DIR/systemd-${SYSTEMD_VERSION}"
SYSTEMD_INSTALL_DIR="$BUILD_DIR/systemd-rootfs"
MODULES_STAGING_DIR="$STAGING_DIR/modules"
ROOTFS_STAGING_DIR="$STAGING_DIR/rootfs"

msg() {
    printf '==> %s\n' "$*"
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

require_cmd() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || die "missing required command: $tool"
    done
}

truthy() {
    case "${1:-0}" in
        1|true|TRUE|yes|YES|on|ON)
            return 0
            ;;
        0|false|FALSE|no|NO|off|OFF|"")
            return 1
            ;;
        *)
            die "invalid boolean value: $1"
            ;;
    esac
}

ensure_dirs() {
    mkdir -p "$DOWNLOAD_DIR" "$SOURCE_DIR" "$BUILD_DIR" "$STAGING_DIR" "$OUT_DIR"
}

download() {
    local url=$1
    local dest=$2

    if [[ -f "$dest" ]]; then
        msg "using cached $(basename "$dest")"
        return
    fi

    msg "downloading $(basename "$dest")"
    curl -L --fail --retry 3 --output "$dest" "$url"
}

extract_tarball() {
    local tarball=$1
    local target_dir=$2

    if [[ -d "$target_dir" ]]; then
        msg "using extracted source $(basename "$target_dir")"
        return
    fi

    msg "extracting $(basename "$tarball")"
    tar -C "$SOURCE_DIR" -xf "$tarball"
}

extract_tarball_into() {
    local tarball=$1
    local target_dir=$2

    if [[ -d "$target_dir" ]]; then
        msg "using extracted source $(basename "$target_dir")"
        return
    fi

    msg "extracting $(basename "$tarball")"
    mkdir -p "$target_dir"
    tar -C "$target_dir" --strip-components=1 -xf "$tarball"
}

apply_kconfig_fragment() {
    local target_config=$1
    local fragment=$2
    local line key value

    [[ -f "$target_config" ]] || die "missing config: $target_config"
    [[ -f "$fragment" ]] || die "missing fragment: $fragment"

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue

        case "$line" in
            \#\ CONFIG_*" is not set")
                key=${line#\# }
                key=${key% is not set}
                if grep -q "^${key}=" "$target_config"; then
                    sed -i "s|^${key}=.*|# ${key} is not set|" "$target_config"
                elif ! grep -q "^# ${key} is not set" "$target_config"; then
                    printf '# %s is not set\n' "$key" >> "$target_config"
                fi
                ;;
            CONFIG_*=*)
                key=${line%%=*}
                value=${line#*=}
                if grep -q "^${key}=" "$target_config"; then
                    sed -i "s|^${key}=.*|${key}=${value}|" "$target_config"
                elif grep -q "^# ${key} is not set" "$target_config"; then
                    sed -i "s|^# ${key} is not set|${key}=${value}|" "$target_config"
                else
                    printf '%s=%s\n' "$key" "$value" >> "$target_config"
                fi
                ;;
        esac
    done < "$fragment"
}

cleanup_path() {
    local path=$1
    [[ -e "$path" ]] && rm -rf "$path"
}
