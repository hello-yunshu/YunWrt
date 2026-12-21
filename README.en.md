# YunWrt

[简体中文](README.md) · **English**

YunWrt is a personal OpenWrt firmware build for x86_64 routers running on UEFI hardware or Hyper-V. It uses the official OpenWrt 25.12 ImageBuilder directly and maintains its own package lists, system configuration and release workflow.

[Latest firmware](https://github.com/hello-yunshu/YunWrt/releases/latest) · [Build history](https://github.com/hello-yunshu/YunWrt/actions/workflows/build.yml) · [Package feed](https://github.com/hello-yunshu/yun-openwrt-packages)

## Choose an image

| Target | Filename suffix | After decompression |
| --- | --- | --- |
| UEFI hardware or USB drive with a writable EXT4 root | `ext4-combined-efi.img.gz` | Write the `.img` to the whole disk |
| UEFI hardware with a read-only SquashFS root | `squashfs-combined-efi.img.gz` | Write the `.img` to the whole disk |
| Hyper-V virtual machine | `ext4-combined-efi.vhdx.gz` | Attach the `.vhdx` as the boot disk |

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
./scripts/build.sh
```

Images and checksums go to `build/artifact/`. Package versions and build metadata go to `build-log/`. With QEMU and OVMF installed, test networking, LuCI, DNS and forwarding on the EXT4 image.

```sh
./scripts/qemu-capability.sh build/artifact/*-ext4-combined-efi.img.gz
```

## Maintenance and releases

- [profiles/](profiles/) defines the OpenWrt series and base packages. Builds select the latest stable release in that series. See [package list attribution and license](profiles/README.md).
- [overlay/](overlay/) contains system configuration and package additions and exclusions. [patches/](patches/) contains runtime patches. Builds prioritize the YunWrt feed, followed by official OpenWrt repositories and OpenWrt-Add.
- The [build script](scripts/build.sh) checks feeds, patch baselines and the final package manifest. Only `main` updates release assets under `X86-<OpenWrt version>`. Run the workflow manually on other branches to download test artifacts from Actions.
