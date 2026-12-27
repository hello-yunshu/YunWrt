#!/usr/bin/env bash
# 包清单检查。缺包、写错包名、越界包一律非 0 退出——不允许"警告后继续出镜像"。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/target-env.sh"
load_target_env "${YUNWRT_TARGET:-x86_64}" || exit 1
ERR=0

die() { printf 'FAIL %s\n' "$*" >&2; ERR=$((ERR + 1)); }

# 首版范围冻结线（迁移方案 §7.5 / 保全审计 §10.4）：这些包不进首版。
# 例外见 D12：性能管理器经 luci-app-performance-manager-all 纳入；这里继续封禁
# 旧拆分包名（performance-manager / luci-app-performance-manager /
# performance-manager-rill / performance-manager-loopback-endpoint /
# luci-i18n-performance-manager-zh-cn），它们与 all
# 单包 CONFLICTS，进镜像会破坏安装。all 包名不在本正则内，不会被误拦。
FORBIDDEN='tc-tiny|3proxy|performance-manager|luci-app-performance-manager|performance-manager-rill|performance-manager-loopback-endpoint|luci-i18n-performance-manager-zh-cn|rill-runtime-preview|dnsmasq_full_ipset|luci-app-wireguard|kmod-ipt-nat6'

for profile in ${PACKAGE_PROFILES}; do
    file="$ROOT_DIR/profiles/packages.$profile"
    [ -s "$file" ] || die "缺少包清单 $profile"
    if sed 's/[[:space:]]*#.*//' "$file" | grep -Ex "$FORBIDDEN"; then
        die "$profile 含禁用包"
    fi
done

echo "==> 收集当前 target 的 overlay/packages/<profile>.extra"
list=""
for profile in ${PACKAGE_PROFILES}; do
    f="${ROOT_DIR}/overlay/packages/${profile}.extra"
    [ -f "$f" ] && list="${list}$(cat "$f")
"
done
pkgs="$(printf '%s\n' "${list}" | sed 's/[[:space:]]*#.*//' | tr -d '\r' | awk 'NF')"

if [ -z "${pkgs}" ]; then
	echo "  （空清单，P3 前正常）"
else
	dups="$(printf '%s\n' "${pkgs}" | sort | uniq -d)"
	[ -z "${dups}" ] || die "重复包名：$(echo ${dups})"

	while IFS= read -r p; do
		case "${p}" in
		*[!a-zA-Z0-9._+-]*) die "非法包名：${p}" ;;
		esac
		if printf '%s\n' "${p}" | grep -qE "^(${FORBIDDEN})$"; then
			die "越界包（不在首版冻结线内）：${p}"
		fi
	done <<< "${pkgs}"
fi

echo "==> 检查 profiles 里的包名与 overlay 不冲突"
overlap="$(comm -12 \
	<(printf '%s\n' "${pkgs}" | sort -u) \
	<(for profile in ${PACKAGE_PROFILES}; do cat "${ROOT_DIR}/profiles/packages.$profile" 2>/dev/null; done | sed 's/[[:space:]]*#.*//' | awk 'NF' | sort -u) 2>/dev/null)"
# 仅提示重复包，保留负条目覆盖语义
[ -z "${overlap}" ] || echo "  note 与基础 profiles 重复（可清理）：$(echo ${overlap})"

if [ "${ERR}" -ne 0 ]; then
	printf '==> 包检查失败：%d 项\n' "${ERR}" >&2
	exit 1
fi
echo "==> 包检查通过（$(printf '%s\n' "${pkgs}" | awk 'NF' | wc -l | tr -d ' ') 个追加包）"
