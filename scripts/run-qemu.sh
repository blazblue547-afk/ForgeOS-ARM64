#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/common.sh"

require_cmd "$QEMU_SYSTEM"
ensure_dirs

MODE=${1:-direct}
MEMORY_MB=${MEMORY_MB:-2048}
SMP_CPUS=${SMP_CPUS:-2}
QEMU_DISPLAY=${QEMU_DISPLAY:-gtk}

find_uefi_mode() {
    if [[ -n "${UEFI_FIRMWARE:-}" && -f "${UEFI_FIRMWARE}" ]]; then
        printf 'bios:%s\n' "$UEFI_FIRMWARE"
        return
    fi

    if [[ -f "/usr/share/AAVMF/AAVMF_CODE.fd" && -f "/usr/share/AAVMF/AAVMF_VARS.fd" ]]; then
        printf 'pflash:/usr/share/AAVMF/AAVMF_CODE.fd:/usr/share/AAVMF/AAVMF_VARS.fd\n'
        return
    fi

    if [[ -f "/usr/share/qemu-efi-aarch64/QEMU_EFI.fd" ]]; then
        printf 'bios:/usr/share/qemu-efi-aarch64/QEMU_EFI.fd\n'
        return
    fi

    return 1
}

case "$MODE" in
    direct)
        [[ -f "$KERNEL_IMAGE" ]] || die "missing $KERNEL_IMAGE"
        [[ -f "$OUT_DIR/rootfs.cpio.gz" ]] || die "missing $OUT_DIR/rootfs.cpio.gz"
        exec "$QEMU_SYSTEM" \
            -machine "$QEMU_MACHINE" \
            -m "$MEMORY_MB" \
            -smp "$SMP_CPUS" \
            -cpu "$QEMU_CPU" \
            -display none \
            -serial mon:stdio \
            -kernel "$KERNEL_IMAGE" \
            -initrd "$OUT_DIR/rootfs.cpio.gz" \
            -append "console=$SERIAL_CONSOLE rdinit=/sbin/init loglevel=4" \
            -device virtio-rng-pci
        ;;
    image)
        UEFI_MODE=$(find_uefi_mode) || die "no usable UEFI firmware found"
        [[ -f "$IMAGE_PATH" ]] || die "missing $IMAGE_PATH"

        case "$UEFI_MODE" in
            bios:*)
                FIRMWARE=${UEFI_MODE#bios:}
                exec "$QEMU_SYSTEM" \
                    -machine "$QEMU_MACHINE" \
                    -m "$MEMORY_MB" \
                    -smp "$SMP_CPUS" \
                    -cpu "$QEMU_CPU" \
                    -serial mon:stdio \
                    -display none \
                    -boot order=c \
                    -bios "$FIRMWARE" \
                    -drive file="$IMAGE_PATH",format=raw,if=virtio \
                    -netdev user,id=net0 \
                    -device virtio-net-pci,netdev=net0 \
                    -device virtio-rng-pci
                ;;
            pflash:*)
                CODE_FD=${UEFI_MODE#pflash:}
                CODE_FD=${CODE_FD%%:*}
                VARS_FD=${UEFI_MODE##*:}
                VARS_COPY=$(mktemp /tmp/forgeos-aavmf-vars.XXXXXX.fd)
                cp "$VARS_FD" "$VARS_COPY"
                "$QEMU_SYSTEM" \
                    -machine "$QEMU_MACHINE" \
                    -m "$MEMORY_MB" \
                    -smp "$SMP_CPUS" \
                    -cpu "$QEMU_CPU" \
                    -serial mon:stdio \
                    -display none \
                    -boot order=c \
                    -drive if=pflash,format=raw,readonly=on,file="$CODE_FD" \
                    -drive if=pflash,format=raw,file="$VARS_COPY" \
                    -drive file="$IMAGE_PATH",format=raw,if=virtio \
                    -netdev user,id=net0 \
                    -device virtio-net-pci,netdev=net0 \
                    -device virtio-rng-pci
                rm -f "$VARS_COPY"
                ;;
            *)
                die "unsupported UEFI mode: $UEFI_MODE"
                ;;
        esac
        ;;
    image-gui)
        UEFI_MODE=$(find_uefi_mode) || die "no usable UEFI firmware found"
        [[ -f "$IMAGE_PATH" ]] || "$ROOT_DIR/scripts/build-image.sh"

        case "$UEFI_MODE" in
            bios:*)
                FIRMWARE=${UEFI_MODE#bios:}
                exec "$QEMU_SYSTEM" \
                    -machine "$QEMU_MACHINE" \
                    -m "$MEMORY_MB" \
                    -smp "$SMP_CPUS" \
                    -cpu "$QEMU_CPU" \
                    -serial mon:stdio \
                    -display "$QEMU_DISPLAY" \
                    -boot order=c \
                    -bios "$FIRMWARE" \
                    -drive file="$IMAGE_PATH",format=raw,if=virtio \
                    -device virtio-gpu-pci \
                    -device qemu-xhci \
                    -device usb-tablet \
                    -device usb-kbd \
                    -device virtio-rng-pci \
                    -netdev user,id=net0 \
                    -device virtio-net-pci,netdev=net0
                ;;
            pflash:*)
                CODE_FD=${UEFI_MODE#pflash:}
                CODE_FD=${CODE_FD%%:*}
                VARS_FD=${UEFI_MODE##*:}
                VARS_COPY=$(mktemp /tmp/forgeos-aavmf-vars.XXXXXX.fd)
                cp "$VARS_FD" "$VARS_COPY"
                "$QEMU_SYSTEM" \
                    -machine "$QEMU_MACHINE" \
                    -m "$MEMORY_MB" \
                    -smp "$SMP_CPUS" \
                    -cpu "$QEMU_CPU" \
                    -serial mon:stdio \
                    -display "$QEMU_DISPLAY" \
                    -boot order=c \
                    -drive if=pflash,format=raw,readonly=on,file="$CODE_FD" \
                    -drive if=pflash,format=raw,file="$VARS_COPY" \
                    -drive file="$IMAGE_PATH",format=raw,if=virtio \
                    -device virtio-gpu-pci \
                    -device qemu-xhci \
                    -device usb-tablet \
                    -device usb-kbd \
                    -device virtio-rng-pci \
                    -netdev user,id=net0 \
                    -device virtio-net-pci,netdev=net0
                rm -f "$VARS_COPY"
                ;;
            *)
                die "unsupported UEFI mode: $UEFI_MODE"
                ;;
        esac
        ;;
    *)
        die "usage: $0 {direct|image|image-gui}"
        ;;
esac
