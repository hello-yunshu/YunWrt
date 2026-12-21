# YunWrt

**简体中文** · [English](README.en.md)

面向 x86_64 软路由的个人定制固件，支持 UEFI 物理机和 Hyper-V 虚拟机。YunWrt 直接使用 OpenWrt 25.12 官方 ImageBuilder 构建，独立维护软件包清单、系统配置和发布流程。

[下载最新固件](https://github.com/hello-yunshu/YunWrt/releases/latest) · [构建记录](https://github.com/hello-yunshu/YunWrt/actions/workflows/build.yml) · [自维护软件源](https://github.com/hello-yunshu/yun-openwrt-packages)

## 选择镜像

| 使用场景 | 下载文件后缀 | 解压后 |
| --- | --- | --- |
| UEFI 物理机或 U 盘，使用可写的 EXT4 根文件系统 | `ext4-combined-efi.img.gz` | 将 `.img` 写入整盘 |
| UEFI 物理机，使用 SquashFS 只读根文件系统 | `squashfs-combined-efi.img.gz` | 将 `.img` 写入整盘 |
| Hyper-V 虚拟机 | `ext4-combined-efi.vhdx.gz` | 直接挂载 `.vhdx` 作为启动磁盘 |

同一 OpenWrt 版本重新构建时会替换发布文件。请从同一批次下载镜像和 `.sha256sum`，在解压前核对压缩包的 SHA-256。只下载一份镜像时，在仅含该镜像和校验清单的目录中运行以下命令。

```sh
# Linux
sha256sum --check --ignore-missing YunWrt-*.sha256sum
# macOS
shasum -a 256 *.gz
```

macOS 用户请将输出与清单中同名文件的哈希值比对。

> **整盘写入会覆盖原有数据。** 请先备份并确认目标磁盘。使用 UEFI 启动后，将电脑接入 LAN，在可信局域网内通过 HTTP 打开 LuCI。默认地址为 `http://192.168.2.1/cgi-bin/luci`。

## 内置功能

- **转发与 NAT**　Linux 软件流表加速 TCP 和 UDP 转发，FlowCone 提供 UDP 全锥形 NAT。
- **代理与 DNS**　集成 OpenClash。其 DNS 服务不可用时，DNS Guard 将解析请求切换到 MosDNS。
- **管理与调优**　通过 LuCI 管理 Nginx 站点和反向代理，使用 Performance Manager 查看性能指标、运行基准测试和调整系统参数。

项目按个人使用场景维护，未做完整安全审计，也不保证兼容所有设备。部署前请核对[功能与验收清单](docs/capabilities.md)。

## 本地构建

在 Linux x86_64 上运行。macOS 可使用 amd64 Linux 容器。以下命令适用于已检出本仓库的 Ubuntu 24.04 环境。

```sh
sudo apt-get update
sudo apt-get install -y build-essential libncurses-dev gawk gettext libssl-dev unzip \
  rsync zstd file wget curl ca-certificates jq python3 swig cpio qemu-utils git bc
./scripts/build.sh
```

镜像与校验清单位于 `build/artifact/`，包版本与构建来源记录位于 `build-log/`。安装 QEMU 和 OVMF 后，可用 EXT4 镜像检查网络、LuCI、DNS 和转发功能。

```sh
./scripts/qemu-capability.sh build/artifact/*-ext4-combined-efi.img.gz
```

## 维护与发布

- [profiles/](profiles/) 定义版本系列和基础包清单。构建时选取该系列最新正式版。包清单的原始来源和许可见[来源说明](profiles/README.md)。
- [overlay/](overlay/) 存放系统配置和增减包清单，[patches/](patches/) 存放运行时补丁。构建优先使用自维护软件源，其次为 OpenWrt 官方源，最后为 OpenWrt-Add 补充源。
- [构建脚本](scripts/build.sh) 检查软件源、补丁基线和最终包清单。只有 `main` 更新 `X86-<OpenWrt 版本>` 发布标签下的文件。其他分支可手动运行构建工作流，从 Actions 下载测试产物。
