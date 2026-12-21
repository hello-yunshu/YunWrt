#!/usr/bin/env bash
# mosdns 门禁：镜像里的二进制必须是配套补丁版，配置必须走上游生成器。
#
# 背景：luci-app-mosdns 的界面只对 /var/etc/mosdns.json 生效——basic.js 里几乎
# 每个开关都 depends('configfile','/var/etc/mosdns.json')。那份 JSON 含 log.size
# 与 stats_api，只有打了 sbwml 那套补丁的 mosdns 才认。
#
# 而 mosdns-5.3.4-r15 这个名字对应两种互不兼容的构建，包名、版本号乃至文件大小
# 都很接近，靠元数据分不出来。装成无补丁版的表现是静默降级：生成器写出的配置
# 加载即 FATAL，FATAL 只进 procd 日志；dnsmasq 上游由 OpenClash 占着，日常完全
# 看不出异常，直到代理挂掉需要 953 兜底时才暴露。
#
# 关于开机自启（2026-12-21 改为构建期固化）：
#   旧版靠 overlay 的 uci-defaults 脚本 97-yunwrt-mosdns 在升级/首启后首次开机
#   去改 UCI（configfile/listen_port/remote_dns…）、enable、restart。它在 sysupgrade
#   保留配置之后仍无条件 uci set，会把用户自己在 LuCI 里调好的 mosdns 配置冲掉。
#   现在：
#     - 开机自启：构建期就把 /etc/rc.d/S75mosdns -> ../init.d/mosdns 打进镜像
#       （overlay/files/etc/rc.d/，sysupgrade 不带 /etc/rc.d，必须来自镜像本身）；
#     - 不再有任何 mosdns 的首启脚本，升级/首启都不碰 /etc/config/mosdns，
#       设备沿用 sysupgrade 保留的配置，全新安装则用 luci-app-mosdns 包自带默认值。
#
# 所以这里把"二进制不配套"和"自启链接缺失"变成构建期失败。检查分两层：
#   静态层：overlay 是否自洽（无需构建即可跑）
#   镜像层：rootfs 里的 mosdns 真的带补丁、自启链接真的在（assemble + ImageBuilder 之后才可跑）
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVERLAY="${ROOT_DIR}/overlay/files"
RC_LINK_REL="etc/rc.d/S75mosdns"
RC_LINK_TARGET="../init.d/mosdns"
ERR=0

die() { printf '  FAIL %s\n' "$*" >&2; ERR=$((ERR + 1)); }
ok() { printf '  ok  %s\n' "$*"; }
note() { printf '  note %s\n' "$*"; }

echo "==> 静态层：overlay 与开机自启"

# overlay 里不能再躺一份 mosdns 配置。带 config_custom.yaml 就意味着 configfile
# 被钉在那个取值上，界面上的开关全部隐藏——正是这一版要根除的状态。
if [ -e "${OVERLAY}/etc/mosdns" ]; then
	die "overlay/files/etc/mosdns 仍存在：方案已改为上游生成器，这里的配置会覆盖包自带文件并让界面开关失效"
else
	ok "overlay 未覆盖 /etc/mosdns"
fi

# 首启脚本已删除：它会在 sysupgrade 之后首次开机无条件覆盖用户的 mosdns 配置。
if [ -e "${OVERLAY}/etc/uci-defaults/97-yunwrt-mosdns" ]; then
	die "overlay/files/etc/uci-defaults/97-yunwrt-mosdns 又出现了：该脚本已废弃（会覆盖用户的 mosdns 配置），自启改由 ${RC_LINK_REL} 提供"
else
	ok "overlay 不再有 97-yunwrt-mosdns 首启脚本"
fi

# 开机自启必须靠镜像里自带的 rc.d 链接。sysupgrade 备份不含 /etc/rc.d，
# 所以这条链接只能来自构建期 overlay，不能靠首启脚本现补。
if [ -L "${OVERLAY}/${RC_LINK_REL}" ] && [ "$(readlink "${OVERLAY}/${RC_LINK_REL}")" = "${RC_LINK_TARGET}" ]; then
	ok "overlay 提供 ${RC_LINK_REL} -> ${RC_LINK_TARGET}（构建期固化开机自启）"
else
	die "overlay 缺少 ${RC_LINK_REL} -> ${RC_LINK_TARGET}：升级后 mosdns 不会随开机启动（/etc/rc.d 不进 sysupgrade 备份）"
fi

echo "==> 镜像层：build/ 的 rootfs"

# build/ 下有两个 root-x86（target-x86_64_musl 与 target-x86_64-musl），只有一个
# 是 prepare_rootfs 真正处理过的。挑那个带 etc/ 的，否则会对着空目录报一堆假失败。
rootfs=""
while IFS= read -r d; do
	[ -d "${d}/etc" ] || continue
	rootfs="${d}"
	break
done < <(find "${ROOT_DIR}/build" -type d -path '*/build_dir/*/root-x86' 2>/dev/null | sort)

if [ -z "${rootfs}" ]; then
	note "没有 build/ 的 rootfs（尚未 assemble/构建），跳过镜像层检查"
else
	if [ ! -f "${rootfs}/etc/init.d/mosdns" ]; then
		die "rootfs 里没有 /etc/init.d/mosdns：mosdns 未进镜像"
	elif [ ! -L "${rootfs}/${RC_LINK_REL}" ] || [ "$(readlink "${rootfs}/${RC_LINK_REL}")" != "${RC_LINK_TARGET}" ]; then
		die "rootfs 里缺少 ${RC_LINK_REL} -> ${RC_LINK_TARGET}：镜像构建期没把开机自启链接带上，升级/重启后 mosdns 不会自启"
	else
		ok "rootfs 带 ${RC_LINK_REL} -> ${RC_LINK_TARGET}（开机自启已固化进镜像）"
	fi

	if [ -e "${rootfs}/etc/uci-defaults/97-yunwrt-mosdns" ]; then
		die "rootfs 仍带 97-yunwrt-mosdns：该脚本已废弃，会覆盖用户的 mosdns 配置"
	fi

	# 这一条是本门禁的核心：镜像里的 mosdns 必须是补丁版。三个插件名只要缺一个，
	# 生成器写出的 /var/etc/mosdns.json 就会加载失败。
	bin="${rootfs}/usr/bin/mosdns"
	if [ ! -f "${bin}" ]; then
		die "rootfs 里没有 /usr/bin/mosdns：mosdns 未进镜像"
	else
		for plugin in stats_api adblock_set ip_set; do
			if LC_ALL=C grep -aq "${plugin}" "${bin}"; then
				ok "mosdns 带 ${plugin}"
			else
				die "mosdns 不带 ${plugin}：装成了无补丁构建，上游生成器的配置必然加载失败（详见 docs/decisions/D15）"
			fi
		done
	fi

	# 配置由生成器写到 /var/etc，rootfs 里不该出现我们自己的 /etc/mosdns/*.yaml。
	# 上一版就是因为留了个从没被加载的死文件，看起来"带了配置"，实际全靠手写。
	#
	# 但有一个例外必须放行：luci-app-mosdns 自己的 Makefile 就装了一份
	#   /etc/mosdns/config_custom.yaml   （sbwml 上游 root/etc/mosdns/ 下的模板）
	# 它是界面「自定义配置」的落点，configfile 钉在 /var/etc/mosdns.json 时不会被加载。
	# 静态层已经断言 overlay 里没有 /etc/mosdns，所以 rootfs 里出现的 YAML 只可能来自包，
	# 这一条要挡的是「我们自己又塞了一份覆盖包自带文件」——不是包自带那份。
	pkg_own="${rootfs}/etc/mosdns/config_custom.yaml"
	stray="$(find "${rootfs}/etc/mosdns" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) 2>/dev/null |
		grep -vxF "${pkg_own}" || true)"
	[ -z "${stray}" ] || die "rootfs 的 /etc/mosdns 下有多余 YAML（不会被加载，只会误导排查）：${stray}"
	if [ -f "${pkg_own}" ]; then
		ok "/etc/mosdns 下只有包自带的 config_custom.yaml（configfile 指向 /var/etc，不会被加载）"
	else
		ok "/etc/mosdns 下没有多余 YAML"
	fi
fi

if [ "${ERR}" -ne 0 ]; then
	printf '==> mosdns 门禁失败：%d 项\n' "${ERR}" >&2
	exit 1
fi
echo "==> mosdns 门禁通过"
