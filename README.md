# YunWrt

**简体中文** · [English](README.en.md)

基于 YAOF 25.12 的自用 x86_64 OpenWrt 固件。使用上游 ImageBuilder 和独立覆盖层组装物理机与 Hyper-V 镜像。

[固件下载](https://github.com/hello-yunshu/YunWrt/releases) · [能力清单](docs/capabilities.md) · [构建记录](https://github.com/hello-yunshu/YunWrt/actions/workflows/build.yml)

## 下载与刷机

在 [Releases](https://github.com/hello-yunshu/YunWrt/releases) 下载镜像和同批次的 SHA-256 清单，校验后再写入。

| 文件后缀 | 用途 |
| --- | --- |
| `ext4-combined-efi.img.gz` | UEFI 物理机、U 盘，或作为虚拟磁盘转换的底图 |
| `squashfs-combined-efi.img.gz` | 使用 SquashFS 根文件系统的 UEFI 镜像 |
| `ext4-combined-efi.vhdx.gz` | 解压后可挂载到 Hyper-V 虚拟机 |

物理机刷写前请备份目标磁盘。将解压后的 `.img` 写入**整块目标磁盘**，这会覆盖原有数据。用 UEFI 启动，默认 LAN 地址为 `192.168.2.1`，LuCI 入口为 `http://192.168.2.1/cgi-bin/luci`。

## 本地构建

在 Linux x86_64 环境运行。macOS 可用 amd64 Linux 容器。依赖包括 `bash git curl rsync zstd unzip gawk gettext libssl-dev python3 jq cpio file bc swig build-essential qemu-utils`（`qemu-utils` 提供 `qemu-img`）。

```sh
./scripts/build.sh
```

构建会检查上游接口、补丁基线、包清单和自有软件源。缺包、基线漂移或软件源注入失败都会中止构建。

构建产物位于 `build/artifact/`，包清单和来源快照位于 `build-log/`。可以用 `./scripts/qemu-capability.sh <ext4-img.gz>` 进行能力验收。

## 上游与自有维护范围

- **YAOF**：只提供版本解析（`25.12` 系列最新版）、`packages.common` / `packages.x86_64` 包清单、ImageBuilder 下载与组装编排；镜像在 `upstream/yaof/`，pin 在 `upstream/yaof.commit`，禁止手改。
- **本仓自有部分**：包由 `yun-openwrt-packages` 的 `25.12.7` / `25.12.6` feed 提供且构建时优先；`overlay/`、`patches/`、feed 注入、门禁与 Release 流程都在本仓。

**这是自用项目，不是产品**：不承诺兼容性，不接泛用需求，不做安全审计。可以自己改，但我不负责别人的机器。

## 项目结构

| 路径 | 用途 |
| --- | --- |
| [upstream/yaof/](upstream/yaof/) | 上游镜像，按同步流程维护 |
| [overlay/](overlay/) · [patches/](patches/) | 文件覆盖、额外软件包和运行时补丁 |
| [scripts/](scripts/) | 同步、检查、构建和验收 |

发布标签为 `X86-<上游版本>`。同一标签会替换镜像资产，便于获取该上游版本的最新构建。项目按自用场景维护，使用前请核对[固件能力清单](docs/capabilities.md)。

## 上游

[QiuSimons/YAOF](https://github.com/QiuSimons/YAOF) · [Yun 统一软件源](https://github.com/hello-yunshu/yun-openwrt-packages)
