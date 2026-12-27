# YunWrt

[简体中文](README.md) · **English**

YunWrt is a personal OpenWrt firmware build for routers and SBCs. Current targets: x86_64 (UEFI hardware / Hyper-V), ARM64 virtual machines (armsr/armv8), Rockchip boards (NanoPi R2S/R4S/R5S/R6S) and MediaTek Filogic routers (GL-MT6000, GL-MT3000, Xiaomi AX3000T, Redmi AX6000). It uses the official OpenWrt 25.12 ImageBuilder directly and maintains its own package lists, system configuration and release workflow.

[Latest firmware](https://github.com/hello-yunshu/YunWrt/releases/latest) · [Build history](https://github.com/hello-yunshu/YunWrt/actions/workflows/build.yml) · [Package feed](https://github.com/hello-yunshu/yun-openwrt-packages)

## Choose an image

| Target | Filename suffix | After decompression |
| --- | --- | --- |
| UEFI hardware or USB drive with a writable EXT4 root | `ext4-combined-efi.img.gz` | Write the `.img` to the whole disk |
| UEFI hardware with a read-only SquashFS root | `squashfs-combined-efi.img.gz` | Write the `.img` to the whole disk |
| Hyper-V virtual machine | `ext4-combined-efi.vhdx.gz` | Attach the `.vhdx` as the boot disk |
| ARM64 virtual machine (QEMU/EDK2) | `YunWrt-armsr-armv8-…-combined-efi.img.gz` | Write the `.img` to a disk and boot via UEFI |
| Rockchip board | `YunWrt-rockchip-armv8-<board>-…-sysupgrade.img.gz` | Write to the board's SD/eMMC |
| MediaTek Filogic router | `YunWrt-mediatek-filogic-<board>-…-squashfs-sysupgrade.bin` | Flash via sysupgrade |

Feature scope differs by architecture: x86_64 keeps the full set (FlowCone, Performance Manager/Rill, OpenWrt-Add extensions and x86 drivers); ARM64 targets use slim lists with LuCI, CFI/Mark, Nginx manager, OpenClash, MosDNS, UPnP relay, DDNS and WireGuard, without x86-only drivers or OpenWrt-Add packages. Filogic is trimmed further for the four listed routers.

Rebuilds replace the assets for the same OpenWrt version. Download the image and `.sha256sum` file from the same build. Before decompressing, run the appropriate command in a directory containing only the downloaded image and checksum file.

```sh
# Linux
sha256sum --check --ignore-missing YunWrt-*.sha256sum
# macOS
shasum -a 256 *.gz
```

On macOS, compare the output with the checksum for the matching filename.

> **Writing a raw image overwrites the entire disk.** Back up your data and confirm the destination first. Boot via UEFI, connect to the LAN and open LuCI at `http://192.168.2.1/cgi-bin/luci`. Use a trusted network because the management interface uses HTTP.

## Included features

- **Forwarding and NAT** — Linux software flow offloading accelerates TCP and UDP forwarding. FlowCone provides full-cone NAT for UDP.
- **Proxy and DNS** — DNS Guard switches queries to MosDNS when the OpenClash DNS service becomes unavailable.
- **Administration and tuning** — Manage Nginx sites and reverse proxies in LuCI. Use Performance Manager to inspect metrics, run benchmarks and tune system settings.

This personal build has not undergone a full security audit. Hardware compatibility varies. Review the [feature checklist](docs/capabilities.md) before deploying.

## Build locally

Use Linux x86_64 or an amd64 Linux container on macOS. From a checkout of this repository on Ubuntu 24.04, run the following commands.

```sh
sudo apt-get update
sudo apt-get install -y build-essential libncurses-dev gawk gettext libssl-dev unzip \
  rsync zstd file wget curl ca-certificates jq python3 swig cpio qemu-utils git bc
./scripts/build.sh --target x86_64   # or armsr-armv8 / rockchip-armv8 / mediatek-filogic
```

Images and checksums go to `build/artifact/`. Package versions and build metadata go to `build-log/`. With QEMU and OVMF installed, test networking, LuCI, DNS and forwarding on the EXT4 image.

```sh
./scripts/qemu-capability.sh build/artifact/*-ext4-combined-efi.img.gz
```

## Maintenance and releases

- [profiles/](profiles/) defines the OpenWrt series and base packages. Builds select the latest stable release in that series. See [package list attribution and license](profiles/README.md).
- [overlay/](overlay/) contains system configuration and package additions and exclusions. [patches/](patches/) contains runtime patches. Builds prioritize the YunWrt feed, followed by official OpenWrt repositories and OpenWrt-Add.
- [targets/](targets/) defines target/subtarget, device lists and image naming per architecture. The [build script](scripts/build.sh) checks feeds, patch baselines and the final package manifest. Only `main` updates release assets under `<TAG_PREFIX>-<OpenWrt version>` (`X86-`, `ARMSR-`, `ROCKCHIP-`, `FILOGIC-`). Run the workflow manually on other branches to download test artifacts from Actions.
