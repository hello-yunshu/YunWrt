# YunWrt

[简体中文](README.md) · **English**

Personal x86_64 OpenWrt firmware using the official OpenWrt 25.12 ImageBuilder and a separate overlay.

[Firmware](https://github.com/hello-yunshu/YunWrt/releases) · [Capabilities](docs/capabilities.md) · [Builds](https://github.com/hello-yunshu/YunWrt/actions/workflows/build.yml)

## Download and boot

Get an image and its SHA-256 checksums from the same [release](https://github.com/hello-yunshu/YunWrt/releases). Use an EFI `.img.gz` for a physical disk or for conversion to a virtual disk. For Hyper-V, decompress the `.vhdx.gz` and attach it directly.

Back up the destination before writing a raw image to the whole disk. Boot via UEFI. The default LAN address is `192.168.2.1`.

## Build

Run `./scripts/build.sh` on Linux x86_64 or in an amd64 Linux container. `qemu-img` is required to produce the Hyper-V disk. Images are written to `build/artifact/`. Each upstream version has one release tag whose assets are refreshed when rebuilt.

See the [capability checklist](docs/capabilities.md) and [package list attribution](profiles/README.md).

## Maintenance

YunWrt selects the latest stable release in `profiles/series` and maintains both package lists locally. Build priority is the YunWrt feed, official repositories, then OpenWrt-Add. Only main publishes releases. Manual branch builds produce test artifacts. This personal build carries no compatibility guarantee or security audit.
