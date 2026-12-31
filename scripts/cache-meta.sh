#!/usr/bin/env bash
# 为 GitHub Actions 缓存步骤解析本次构建实际使用的版本和 feed 指纹。
# 输出写入 $GITHUB_OUTPUT（本地直接运行时打印到 stdout）：
#   version=25.12.7
#   feed_fingerprint=<64位sha256，失败时为 unavailable-* 唯一值>
#   dl_cacheable=true|false
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

target="${1:-${YUNWRT_TARGET:-x86_64}}"
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/target-env.sh"
load_target_env "${target}" || exit 1

version="$(bash "${ROOT_DIR}/scripts/build.sh" --target "${target}" --print-version)" ||
	die "无法解析 ${target} 对应的 OpenWrt 版本"
[ -n "${version}" ] || die "无法解析 ${target} 对应的 OpenWrt 版本"

lock_url="$(feed_source_lock_url)" || die "无法推导 ${target} 的 source-lock.json 地址"
lock_tmp="$(mktemp -t yunwrt-cache-lock-XXXXXX)"
# shellcheck disable=SC2064
trap "rm -f '${lock_tmp}'" EXIT

valid_lock=0
if curl -fsSL --http1.1 --retry 5 --retry-all-errors --retry-delay 3 \
	--connect-timeout 10 --max-time 60 -o "${lock_tmp}" "${lock_url}" && [ -s "${lock_tmp}" ]; then
	if command -v python3 >/dev/null 2>&1; then
		if python3 - "${lock_tmp}" >/dev/null 2>&1 <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert isinstance(data.get("packages"), dict) and data["packages"]
PY
		then
			valid_lock=1
		fi
	elif grep -q '"packages"' "${lock_tmp}"; then
		valid_lock=1
	fi
fi

dl_cacheable="false"
if [ "${valid_lock}" -eq 1 ]; then
	feed_fingerprint="$(compute_feed_fingerprint_from_file "${lock_tmp}")" ||
		die "无法计算 feed source-lock 指纹"
	dl_cacheable="true"
else
	# 不阻塞构建：build.sh 的 check_feed_ready 会按自己的重试窗口再检查 feed。
	# 但要用一次性 key，避免把这次运行产生的 dl 写到以后可能被真实指纹复用的缓存键下。
	feed_fingerprint="unavailable-$(date -u +%s)-${RANDOM}"
	echo "::warning::无法读取 ${lock_url}，本次不使用包下载缓存" >&2
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
	{
		printf 'version=%s\n' "${version}"
		printf 'feed_fingerprint=%s\n' "${feed_fingerprint}"
		printf 'dl_cacheable=%s\n' "${dl_cacheable}"
	} >>"${GITHUB_OUTPUT}"
else
	printf 'version=%s\n' "${version}"
	printf 'feed_fingerprint=%s\n' "${feed_fingerprint}"
	printf 'dl_cacheable=%s\n' "${dl_cacheable}"
fi
