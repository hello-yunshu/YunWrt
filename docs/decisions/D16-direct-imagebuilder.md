# D16 直接使用 OpenWrt ImageBuilder

2026-12-21 起取代 D3 的 YAOF 同步方式。版本线和 x86 包清单由 profiles/ 维护。构建不再下载 YAOF 或外部 clean-overlay.sh（原 /usr/bin/fuck）。OpenWrt-Add 仍是补充软件源。appdpi 需要 tc-full，禁止并装 tc-tiny。

## 迁移验收

- [旧版成功构建](https://github.com/hello-yunshu/YunWrt/actions/runs/50743588633) 使用 25.12.7。迁移前 main 的 131a943 存在 tc 冲突，回退应选旧版成功产物。
- [独立分支构建](https://github.com/hello-yunshu/YunWrt/actions/runs/50752118535) 的 506 个包保留旧版全部 503 个包及版本，新增 ss、nstat、kmod-netlink-diag。EXT4、SquashFS 和 VHDX 均通过 SHA-256 核对。
- 新旧 EXT4 在本机 QEMU 均通过 16/16 项。运行 scripts/qemu-capability.sh 时只在临时副本将普通启动项的 mitigations=off 替换为 console=ttyS0。正式镜像的原始 GRUB 配置由 scripts/check-artifact.sh 校验。未实机刷写或启动 Hyper-V。
- 在其他分支手动运行 build 可生成测试产物。只有 main 更新 Release。
