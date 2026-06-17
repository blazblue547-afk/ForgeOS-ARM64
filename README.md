# ForgeOS ARM64

ForgeOS ARM64 is a 64-bit ARM/AArch64 OS image assembled by this repository.
The target now boots systemd as PID 1 and uses Nix as the core package manager.
BusyBox is retained as a static early-boot and rescue utility layer, not as the
init system.

As of `2026-06-17`, this flavor defaults to:

- Linux kernel `7.1`
- systemd `256`
- Nix `2.34.0` using the official `aarch64-linux` binary tarball
- BusyBox `1.36.1` as static rescue utilities
- ARM64 / AArch64 only
- 64-bit only
- UEFI boot through `EFI/BOOT/BOOTAA64.EFI`
- GPT disk image with an EFI system partition and ext4 root partition
- serial console on `ttyAMA0`

## What This Repository Produces

- a ForgeOS ARM64 build pipeline
- a systemd-managed root filesystem with:
  - login prompts on `tty1` and `ttyAMA0`
  - systemd-networkd DHCP networking
  - systemd-resolved and systemd-timesyncd
  - nix-daemon and a boot-time Nix store registration service
- a bootable GPT disk image with:
  - an EFI system partition
  - an ext4 root partition
- a direct QEMU smoke-test path using `qemu-system-aarch64`

## Quick Start

```bash
cd ForgeOS-ARM64
sudo scripts/install-deps.sh
make rootfs
make run
```

The default console accounts are `forge` and `root`; both use the password
`forge`.

To build a bootable ARM64 UEFI disk image:

```bash
cd ForgeOS-ARM64
sudo scripts/install-image-deps.sh
make image
make run-image
```

The disk image is written to `out/forgeos-arm64-7.1.img`.

## Build Notes

- The kernel is built with Linux `ARCH=arm64` and defaults to the ARM64
  `defconfig` plus ForgeOS options for EFI, virtio, PL011 serial, ext4, vfat,
  initramfs, framebuffer console, and common QEMU `virt` devices.
- On non-AArch64 hosts, the build defaults to
  `CROSS_COMPILE=aarch64-linux-gnu-`.
- systemd is built with Meson/Ninja and installed into the target rootfs through
  `DESTDIR`.
- Nix is staged from the official ARM64 binary tarball, then registered at first
  boot by `forgeos-nix-bootstrap.service`.
- BusyBox is still built statically to provide `/bin/sh`, `switch_root`,
  `getty`, diagnostics helpers, and rescue tools needed before Nix is available.
- GRUB is built for `arm64-efi` and installed at `EFI/BOOT/BOOTAA64.EFI`.
- The ARM64 Linux `Image` is also copied to `EFI/BOOT/FORGEOS.EFI` for GRUB to
  load through the EFI stub.
- The default QEMU path uses `qemu-system-aarch64 -machine virt`.

## Systemd Build Requirements

The rootfs script can build systemd from upstream source, but systemd is not a
single static binary. The build needs ARM64 development libraries visible through
pkg-config and runtime libraries available for staging. Override these when
using a custom sysroot:

```bash
SYSTEMD_PKG_CONFIG_LIBDIR=/path/to/sysroot/usr/lib/pkgconfig \
SYSTEMD_RUNTIME_LIB_DIRS=/path/to/sysroot/lib:/path/to/sysroot/usr/lib \
make rootfs
```

## Current Limits

- ARM64 UEFI only; BIOS and 32-bit ARM are not supported.
- No desktop environment or graphical login is built by this repository.
- Hardware support beyond the QEMU `virt` platform depends on kernel config work
  for the target board or machine.
- Secure Boot still requires enrolling your generated local signing certificate.

More detail is in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
Installer usage is documented in [docs/INSTALLER.md](docs/INSTALLER.md).
