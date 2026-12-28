#!/usr/bin/env bash
# 从本仓包清单叠加 overlay 与 patch。build/ 不手工修改、不提交。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${ROOT_DIR}/build"

# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/target-env.sh"
load_target_env "${YUNWRT_TARGET:-x86_64}" || exit 1

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

echo "==> 重建 build/"
rm -rf "${BUILD}"
mkdir -p "${BUILD}"
cp -a "${ROOT_DIR}/profiles" "${BUILD}/"

has_files() { [ -n "$(find "$1" -type f ! -name '.gitkeep' -print -quit 2>/dev/null)" ]; }

OVERLAY_ROOTS=("${ROOT_DIR}/overlay/files")
[ -d "${ROOT_DIR}/overlay/files.${PACKAGE_ARCH}" ] && OVERLAY_ROOTS+=("${ROOT_DIR}/overlay/files.${PACKAGE_ARCH}")

echo "==> 叠加 rootfs 覆盖（.meta.json 是校验元数据，不进镜像）"
for root in "${OVERLAY_ROOTS[@]}"; do
	if has_files "${root}"; then
		rsync -a --exclude='*.meta.json' --exclude='.gitkeep' --exclude='.DS_Store' \
			"${root}/" "${BUILD}/files/"
	fi
done

echo "==> 断言：overlay 提供的 init / uci-defaults / hotplug 脚本必须可执行"
# 只校验 overlay/files* 里的文件：init.d 由 procd 直接 exec、uci-defaults 由 /etc/init.d/boot
# 逐个 source，hotplug.d 由 hotplug-call source，后两者虽不强制 +x，但我们自己的脚本一律 755，
# 一旦丢失就是打包失误。上游自带的（不在 overlay 里）权限不归我们管，扫全树会误伤。
bad=""
for root in "${OVERLAY_ROOTS[@]}"; do
	[ -d "${root}" ] || continue
	while IFS= read -r f; do
		rel="${f#"${root}/"}"
		[ -x "${BUILD}/files/${rel}" ] || bad="${bad} ${rel}"
	done < <(find "${root}" -type f ! -name '*.meta.json' ! -name '.gitkeep' ! -name '.DS_Store' \
		\( -path '*/etc/uci-defaults/*' -o -path '*/etc/init.d/*' -o -path '*/etc/hotplug.d/*' \) 2>/dev/null)
done
[ -z "${bad}" ] || die "以下脚本缺少可执行位：${bad}"

echo "==> 叠加 apk 公钥"
mkdir -p "${BUILD}/keys"
if has_files "${ROOT_DIR}/overlay/keys"; then
	rsync -a --exclude='.gitkeep' "${ROOT_DIR}/overlay/keys/" "${BUILD}/keys/"
fi

echo "==> 按目标架构与版本筛选自有 feed 地址（${PACKAGE_ARCH}：${SELF_FEED_VERSIONS}）"
feed_file="${BUILD}/files/etc/apk/repositories.d/yun-feed.list"
if [ -f "${feed_file}" ]; then
	{
		echo "# 自有 feed 按 OpenWrt 版本分目录（target=${YUNWRT_TARGET_ID} arch=${PACKAGE_ARCH}）"
		self_feed_urls
	} > "${feed_file}.tmp"
	if ! grep -q '^https://' "${feed_file}.tmp"; then
		die "target ${YUNWRT_TARGET_ID} 在 overlay yun-feed.list 中匹配不到任何 SELF_FEED_VERSIONS（${SELF_FEED_VERSIONS:-空}）"
	fi
	mv -f "${feed_file}.tmp" "${feed_file}"
fi

echo "==> 追加包清单"
for prof in ${PACKAGE_PROFILES}; do
	f="${ROOT_DIR}/overlay/packages/${prof}.extra"
	if [ -f "${f}" ]; then
		cat "${f}" >> "${BUILD}/profiles/packages.${prof}"
	fi
done

echo "==> 应用 patch 层"
shopt -s nullglob
for d in "${ROOT_DIR}"/patches/*/; do
	[ -f "${d}meta.json" ] || continue
	[ -f "${d}apply.sh" ] || die "$(basename "${d}"): 有 meta.json 却没有 apply.sh"
	echo "    -> $(basename "${d}")"
	bash "${d}apply.sh" "${BUILD}"
done

echo "==> 组装断言"
rej="$(find "${BUILD}" -name '*.rej' -print)"
[ -z "${rej}" ] || die "存在 .rej 文件：${rej}"
for prof in ${PACKAGE_PROFILES}; do
	[ -e "${BUILD}/profiles/packages.${prof}" ] || die "组装后缺少 profiles/packages.${prof}"
done
if has_files "${ROOT_DIR}/overlay/files"; then
	[ -e "${BUILD}/files" ] || die "overlay/files 未叠加进 build/files"
fi

echo "==> build/ 就绪（target=${YUNWRT_TARGET_ID} arch=${PACKAGE_ARCH}）"
