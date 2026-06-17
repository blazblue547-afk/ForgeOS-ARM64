#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/common.sh"

require_cmd qemu-img parted mkfs.vfat mkfs.ext4 debugfs mcopy mmd dd awk truncate
ensure_dirs

ROOTFS_USER=${ROOTFS_USER:-forge}
ROOTFS_USER_UID=${ROOTFS_USER_UID:-1000}

normal_rootfs_matches() {
    [[ -d "$ROOTFS_STAGING_DIR" ]] || return 1
    [[ -f "$ROOTFS_STAGING_DIR/etc/forgeos-systemd-nix" ]] || return 1
}

[[ -f "$KERNEL_IMAGE" ]] || "$ROOT_DIR/scripts/build-kernel.sh"
normal_rootfs_matches || "$ROOT_DIR/scripts/build-rootfs.sh"
[[ -f "$OUT_DIR/rootfs.cpio.gz" ]] || "$ROOT_DIR/scripts/build-rootfs.sh"

EFI_INITRD="$OUT_DIR/rootfs.cpio.gz"
GRUB_CFG="$OUT_DIR/grub.cfg"
ESP_END_MIB=$((1 + ESP_SIZE_MIB))
ESP_IMAGE="$OUT_DIR/forgeos-esp.img"
ROOT_IMAGE="$OUT_DIR/forgeos-root.img"

partition_field() {
    local partition=$1
    local field=$2
    parted -sm "$IMAGE_PATH" unit B print | awk -F: -v part="$partition" -v idx="$field" '
        $1 == part {
            gsub(/B$/, "", $idx)
            print $idx
        }
    '
}

write_grub_config() {
    cat > "$GRUB_CFG" <<'EOF'
set timeout=10
set default=0

terminal_input console
terminal_output console
set gfxmode=1024x768,800x600,auto
set gfxpayload=keep
insmod all_video
insmod gfxterm
terminal_output gfxterm console
set linux_common="root=PARTLABEL=root rootfstype=ext4 rootwait rw console=tty0 console=ttyAMA0,115200 loglevel=7 ignore_loglevel"
set initrd_common="rdinit=/init"
set handoff_common="rdinit=/init forgeos.switch_root=1"

menuentry "ForgeOS ARM64 - default" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    linux ($esp)/EFI/BOOT/FORGEOS.EFI $linux_common
}

menuentry "ForgeOS ARM64 - firmware framebuffer safe mode" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    linux ($esp)/EFI/BOOT/FORGEOS.EFI $linux_common nomodeset
}
EOF

    cat >> "$GRUB_CFG" <<'EOF'

menuentry "ForgeOS ARM64 - initramfs-assisted root" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    linux ($esp)/EFI/BOOT/FORGEOS.EFI $linux_common $handoff_common
    initrd ($esp)/EFI/BOOT/rootfs.cpio.gz
}

menuentry "ForgeOS ARM64 - initramfs framebuffer safe mode" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    linux ($esp)/EFI/BOOT/FORGEOS.EFI $linux_common $handoff_common nomodeset
    initrd ($esp)/EFI/BOOT/rootfs.cpio.gz
}

menuentry "ForgeOS ARM64 - systemd initramfs" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    linux ($esp)/EFI/BOOT/FORGEOS.EFI $linux_common $initrd_common
    initrd ($esp)/EFI/BOOT/rootfs.cpio.gz
}

menuentry "ForgeOS ARM64 - EFI stub chainload" {
    search --no-floppy --file --set=esp /EFI/BOOT/FORGEOS.EFI
    chainloader ($esp)/EFI/BOOT/FORGEOS.EFI
}
EOF
}

prepare_efi_loader() {
    case "$BOOTLOADER" in
        stub)
            "$ROOT_DIR/scripts/sign-efi-loader.sh" "$KERNEL_IMAGE" "$EFI_LOADER"
            install -m 0644 "$KERNEL_IMAGE" "$EFI_KERNEL"
            ;;
        grub)
            if truthy "$SECURE_BOOT"; then
                die "BOOTLOADER=grub does not support SECURE_BOOT=1 yet; use BOOTLOADER=stub or disable Secure Boot"
            fi
            require_cmd grub-mkstandalone
            write_grub_config
            msg "building GRUB UEFI fallback loader"
            grub-mkstandalone \
                -O "$GRUB_PLATFORM" \
                -o "$EFI_LOADER" \
                --modules="part_gpt fat search search_fs_file linux chain all_video efi_gop efi_uga gfxterm font video video_fb" \
                "boot/grub/grub.cfg=$GRUB_CFG" >/dev/null
            install -m 0644 "$KERNEL_IMAGE" "$EFI_KERNEL"
            ;;
        *)
            die "unsupported BOOTLOADER=$BOOTLOADER"
            ;;
    esac
}

normalize_root_image_ownership() {
    local command_file="$OUT_DIR/rootfs-ownership.debugfs"
    local path

    : > "$command_file"
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        printf 'set_inode_field /%s uid 0\n' "$path" >> "$command_file"
        printf 'set_inode_field /%s gid 0\n' "$path" >> "$command_file"
    done < "$OUT_DIR/rootfs.manifest"

    if [[ -d "$ROOTFS_STAGING_DIR/home/$ROOTFS_USER" ]]; then
        while IFS= read -r path; do
            case "$path" in
                "home/$ROOTFS_USER"|"home/$ROOTFS_USER"/*)
                    printf 'set_inode_field /%s uid %s\n' "$path" "$ROOTFS_USER_UID" >> "$command_file"
                    printf 'set_inode_field /%s gid %s\n' "$path" "$ROOTFS_USER_UID" >> "$command_file"
                    ;;
            esac
        done < "$OUT_DIR/rootfs.manifest"
    fi

    debugfs -w -f "$command_file" "$ROOT_IMAGE" >/dev/null 2>&1
}

msg "preparing EFI loader"
prepare_efi_loader

msg "creating raw image $IMAGE_PATH"
rm -f "$IMAGE_PATH" "$ESP_IMAGE" "$ROOT_IMAGE"
qemu-img create -f raw "$IMAGE_PATH" "${IMAGE_SIZE_MIB}M" >/dev/null
parted -s "$IMAGE_PATH" mklabel gpt
parted -s "$IMAGE_PATH" mkpart ESP fat32 1MiB "${ESP_END_MIB}MiB"
parted -s "$IMAGE_PATH" set 1 esp on
parted -s "$IMAGE_PATH" mkpart root ext4 "${ESP_END_MIB}MiB" 100%

ESP_OFFSET=$(partition_field 1 2)
ESP_SIZE=$(partition_field 1 4)
ROOT_OFFSET=$(partition_field 2 2)
ROOT_SIZE=$(partition_field 2 4)

[[ -n "$ESP_OFFSET" && -n "$ESP_SIZE" && -n "$ROOT_OFFSET" && -n "$ROOT_SIZE" ]] || die "failed to parse partition layout"

msg "building EFI partition image"
truncate -s "$ESP_SIZE" "$ESP_IMAGE"
mkfs.vfat -F 32 -n "$EFI_LABEL" "$ESP_IMAGE" >/dev/null
mmd -i "$ESP_IMAGE" ::/EFI
mmd -i "$ESP_IMAGE" ::/EFI/BOOT
mcopy -i "$ESP_IMAGE" "$EFI_LOADER" "::/EFI/BOOT/$EFI_BOOT_NAME"
mcopy -i "$ESP_IMAGE" "$EFI_KERNEL" ::/EFI/BOOT/FORGEOS.EFI
mcopy -i "$ESP_IMAGE" "$EFI_INITRD" ::/EFI/BOOT/rootfs.cpio.gz

msg "building ext4 root partition image"
truncate -s "$ROOT_SIZE" "$ROOT_IMAGE"
mkfs.ext4 -F -L "$ROOT_LABEL" -E root_owner=0:0 -d "$ROOTFS_STAGING_DIR" "$ROOT_IMAGE" >/dev/null
normalize_root_image_ownership

msg "embedding partitions into raw disk image"
dd if="$ESP_IMAGE" of="$IMAGE_PATH" bs=4M seek="$ESP_OFFSET" oflag=seek_bytes conv=notrunc status=none
dd if="$ROOT_IMAGE" of="$IMAGE_PATH" bs=4M seek="$ROOT_OFFSET" oflag=seek_bytes conv=notrunc status=none

sync
msg "disk image ready: $IMAGE_PATH"
