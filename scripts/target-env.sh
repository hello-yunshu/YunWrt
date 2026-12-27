#!/usr/bin/env bash
# 按 target id 加载 targets/<id>.env，并导出构建脚本所需的公共变量。
# 用法：source scripts/target-env.sh && load_target_env [target-id]
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

load_target_env() {
	local id="${1:-${YUNWRT_TARGET:-x86_64}}"
	local file="${ROOT_DIR}/targets/${id}.env"
	[ -f "${file}" ] || { printf 'ERROR: 未知 target %s（缺少 %s）\n' "${id}" "${file}" >&2; return 1; }
	YUNWRT_TARGET_ID="${id}"
	# 默认值：所有 target 必须显式在 env 文件里声明核心字段。
	USE_OA_FEED=0
	OA_FEED=""
	APPLY_X86_GRUB=0
	MAKE_VHDX=0
	EXTRA_MAKE_ARGS=""
	X86_IB_CONFIG_KEYS=()
	# shellcheck disable=SC1090
	source "${file}"
	export YUNWRT_TARGET_ID OPENWRT_TARGET OPENWRT_SUBTARGET PACKAGE_ARCH SDK_PREFIX
	export PROFILE_LIST PACKAGE_PROFILES FS_LIST IMAGE_GLOB_TEMPLATE IMAGE_NAME_TEMPLATE
	export USE_OA_FEED OA_FEED APPLY_X86_GRUB MAKE_VHDX EXTRA_MAKE_ARGS
	export RELEASE_TAG_PREFIX CHECKSUM_NAME
}
