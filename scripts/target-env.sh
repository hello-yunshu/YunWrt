#!/usr/bin/env bash
# 按 target id 加载 targets/<id>.env，并导出构建脚本所需的公共变量。
# 用法：source scripts/target-env.sh && load_target_env [target-id]
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

load_target_env() {
	local id="${1:-${YUNWRT_TARGET:-x86_64}}"
	local file="${ROOT_DIR}/targets/${id}.env"
	[ -f "${file}" ] || { printf 'ERROR: 未知 target %s（缺少 %s）\n' "${id}" "${file}" >&2; return 1; }
	YUNWRT_TARGET_ID="${id}"
	# 同步导出 YUNWRT_TARGET，让 build.sh 拉起的子脚本（assemble.sh、check-packages.sh
	# 等）按同一个 target 加载配置，而不是落回默认的 x86_64。
	YUNWRT_TARGET="${id}"
	# 默认值：所有 target 必须显式在 env 文件里声明核心字段。
	USE_OA_FEED=0
	OA_FEED=""
	APPLY_X86_GRUB=0
	MAKE_VHDX=0
	EXTRA_MAKE_ARGS=""
	X86_IB_CONFIG_KEYS=()
	SELF_FEED_VERSIONS=""
	# shellcheck disable=SC1090
	source "${file}"
	export YUNWRT_TARGET_ID YUNWRT_TARGET OPENWRT_TARGET OPENWRT_SUBTARGET PACKAGE_ARCH SDK_PREFIX
	export PROFILE_LIST PACKAGE_PROFILES FS_LIST IMAGE_GLOB_TEMPLATE IMAGE_NAME_TEMPLATE
	export USE_OA_FEED OA_FEED APPLY_X86_GRUB MAKE_VHDX EXTRA_MAKE_ARGS
	export RELEASE_TAG_PREFIX CHECKSUM_NAME SELF_FEED_VERSIONS
}

# 按当前 target 的架构与 SELF_FEED_VERSIONS 输出去注释后的自有 feed 地址。
# overlay 里的 yun-feed.list 只是全量模板；每个 target 只保留自己声明且
# 软件源实际发布了的 OpenWrt 版本，避免把不存在的 <版本>/<架构>/packages.adb
# 写进镜像配置，或在构建时请求 404。
self_feed_urls() {
	local template="${ROOT_DIR}/overlay/files/etc/apk/repositories.d/yun-feed.list"
	local arch="${PACKAGE_ARCH:-x86_64}" line rest version from to
	[ -f "${template}" ] || { printf 'ERROR: 缺少 %s\n' "${template}" >&2; return 1; }
	[ -n "${SELF_FEED_VERSIONS:-}" ] || {
		printf 'ERROR: target %s 未声明 SELF_FEED_VERSIONS\n' "${YUNWRT_TARGET_ID:-?}" >&2
		return 1
	}
	while IFS= read -r line || [ -n "${line}" ]; do
		case "${line}" in '' | '#'*) continue ;; esac
		rest="${line#*yun-openwrt-packages/}"
		version="${rest%%/*}"
		case " ${SELF_FEED_VERSIONS} " in
		*" ${version} "*)
			from="/x86_64/"
			to="/${arch}/"
			printf '%s\n' "${line//${from}/${to}}"
			;;
		esac
	done <"${template}"
}

# 从当前 target 的第一条自有 feed 地址推导线上 source-lock.json 地址。
# 与 build.sh 的 check_feed_ready 保持同一口径：
#   https://host/yun-openwrt-packages/<版本>/<arch>/packages.adb
#   -> https://host/yun-openwrt-packages/source-lock.json
feed_source_lock_url() {
	local feed
	feed="$(self_feed_urls | head -1)" || return 1
	[ -n "${feed}" ] || return 1
	printf '%s\n' "$(printf '%s' "${feed}" | sed -E 's#/[^/]+/[^/]+/packages\.adb$##')/source-lock.json"
}

# 对 source-lock.json 与随镜像发布的 apk 公钥做指纹。缓存键与构建脚本共用
# 这一个函数，保证 cache-meta.sh 与 build.sh 算出的值一致。
compute_feed_fingerprint_from_file() {
	local lock_file="$1" out
	if command -v sha256sum >/dev/null 2>&1; then
		out="$({ cat "${lock_file}"; cat "${ROOT_DIR}"/overlay/keys/*.rsa.pub 2>/dev/null || true; } | sha256sum | awk '{print $1}')"
	else
		out="$({ cat "${lock_file}"; cat "${ROOT_DIR}"/overlay/keys/*.rsa.pub 2>/dev/null || true; } | shasum -a 256 | awk '{print $1}')"
	fi
	[ -n "${out}" ] || return 1
	printf '%s\n' "${out}"
}
