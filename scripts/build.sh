#!/usr/bin/env bash
# 直接使用 OpenWrt 官方 ImageBuilder。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
SHA="$(git -C "${ROOT_DIR}" rev-parse HEAD)"
IB_LOG="$(mktemp -t yunwrt-ib-XXXXXX)"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# 跨运行复用的下载缓存（均放在 .cache/ 下，不进 build/，assemble.sh 不会清掉）：
#   ${CACHE_DIR}/imagebuilder/  官方 ImageBuilder 原始 .tar.zst
#   ${CACHE_DIR}/dl/            ImageBuilder 的 dl/ 包下载目录，按目标/版本/架构子目录隔离
CACHE_DIR="${YUNWRT_CACHE_DIR:-${ROOT_DIR}/.cache}"
IB_CACHE_DIR="${CACHE_DIR}/imagebuilder"
DL_CACHE_ROOT="${CACHE_DIR}/dl"

# 多 target 入口：--target <id> 或环境变量 YUNWRT_TARGET，默认 x86_64。
CLI_TARGET=""
CLI_CHECK_FEED=0
CLI_PRINT_VERSION=0
while [ "$#" -gt 0 ]; do
	case "$1" in
	--check-feed) CLI_CHECK_FEED=1; shift ;;
	--print-version) CLI_PRINT_VERSION=1; shift ;;
	--target) [ "$#" -ge 2 ] || die "--target 需要 target id"; CLI_TARGET="$2"; shift 2 ;;
	--target=*) CLI_TARGET="${1#*=}"; shift ;;
	*) die "未知参数：$1" ;;
	esac
done
# shellcheck disable=SC1091
source "${ROOT_DIR}/scripts/target-env.sh"
load_target_env "${CLI_TARGET:-${YUNWRT_TARGET:-x86_64}}" || exit 1

# 解析 profiles/series 对应的最新 OpenWrt release（如 25.12 -> 25.12.7）。
resolve_latest_release_version() {
	local series_re="$1"
	curl -fsSL --http1.1 --retry 5 --retry-all-errors --retry-delay 3 --connect-timeout 15 \
		"https://downloads.openwrt.org/releases/" |
		grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+/"' | sed 's/href="//; s|/"||' |
		grep -E "^${series_re}\.[0-9]+$" | sort -V | tail -1
}

if [ "${CLI_PRINT_VERSION}" -eq 1 ]; then
	series="$(cat "${ROOT_DIR}/profiles/series")"
	[[ "${series}" =~ ^[0-9]+\.[0-9]+$ ]] || die "profiles/series 内容无效：${series}"
	VERSION_UP="$(resolve_latest_release_version "${series//./\.}")" || true
	[ -n "${VERSION_UP}" ] || die "无法解析 ${series} 系列的最新 release"
	printf '%s\n' "${VERSION_UP}"
	exit 0
fi

FEED_LOCK_FINGERPRINT=""
LOG_JSON="${ROOT_DIR}/build-log/${TS}-${SHA:0:7}-${YUNWRT_TARGET_ID}.json"

# 当前 target 的自有 feed 地址：按 SELF_FEED_VERSIONS 过滤并替换架构段，
# 只包含该 target 实际可用的 OpenWrt 版本目录。
feed_list_urls() {
	self_feed_urls
}

# 自有 feed 的 mosdns/luci-app-mosdns 是后加的，而 feed 走 Pages 部署，跟本仓库的
# 提交不是同一个节奏：本仓库先跑、feed 流水线后部署完，这段空窗期里 apk 只能看到
# OpenWrt-Add 的同名 r15 无补丁构建，一路静默装进去，直到 8 分钟后的 mosdns 门禁
# 才报「不带 stats_api」——看起来像代码坏了，实际是 feed 还没发布。
# 这里对线上 source-lock.json 做短轮询（默认 15 次 × 2 秒），等 Pages 把新索引铺开；
# 超过窗口才报错，避免把「部署完成但 CDN 还没生效」当成代码问题。
# 依据是同上一次 Pages 部署一起发布的 source-lock.json（明文 JSON），它在就说明
# 索引也是同一批——比解 apk 的 .adb 索引稳。
check_feed_ready() {
	local feed url candidate_url lock_file candidate candidate_file pkg missing attempt attempts interval expected actual
	local lock_json mark_version lock_check index_urls index_found index_tmp index_urls_from_configurations probe probe_file
	feed="$(feed_list_urls | head -1)"
	expected="${FEED_EXPECTED_BUILD_ID:-}"
	# .../<版本>/<arch>/packages.adb -> .../source-lock.json
	if [ -n "${FEED_READY_LOCK_URL:-}" ]; then
		url="${FEED_READY_LOCK_URL}"
	else
		[ -n "${feed}" ] || die "yun-feed.list 里没有 feed 地址"
		url="$(printf '%s' "${feed}" | sed -E 's#/[^/]+/[^/]+/packages\.adb$##')/source-lock.json"
	fi
	candidate_url="${FEED_READY_CANDIDATE_URL:-${url%/source-lock.json}/candidate.json}"
	attempts="${FEED_READY_ATTEMPTS:-15}"
	interval="${FEED_READY_INTERVAL:-2}"
	# Feed indexes to probe for the actual Mark package. In production, probe
	# every repository configured on the device (25.12.7 first, then 25.12.6);
	# a package published in either configured feed is installable.
	index_urls_from_configurations="$(feed_list_urls | tr '\n' ' ')"
	if [ -n "${FEED_READY_INDEX_URLS:-}" ]; then
		index_urls="${FEED_READY_INDEX_URLS}"
	elif [ -n "${FEED_READY_INDEX_URL:-}" ]; then
		index_urls="${FEED_READY_INDEX_URL}"
	else
		index_urls="${index_urls_from_configurations}"
	fi
	lock_file="$(mktemp -t yunwrt-feed-lock-XXXXXX)"
	candidate_file="$(mktemp -t yunwrt-feed-candidate-XXXXXX)"
	index_tmp="$(mktemp -t yunwrt-feed-index-XXXXXX)"
	probe_file="$(mktemp -t yunwrt-feed-probe-XXXXXX)"
	# shellcheck disable=SC2064
	trap "rm -f '${lock_file}' '${candidate_file}' '${index_tmp}' '${probe_file}'" RETURN
	attempt=1
	while :; do
		missing=""
		: > "${lock_file}"
		: > "${candidate_file}"
		curl -fsSL --connect-timeout 5 --max-time 10 --retry 1 --retry-delay 1 "${url}" -o "${lock_file}" || : > "${lock_file}"
		curl -fsSL --connect-timeout 5 --max-time 10 --retry 1 --retry-delay 1 "${candidate_url}" -o "${candidate_file}" || : > "${candidate_file}"
		if [ -s "${lock_file}" ]; then
			lock_json="$(cat "${lock_file}")"
			# 1) Keep the mosdns gate: the patched packages and their ARM/Go
			#    dependency geo2txt must be published.
			for pkg in mosdns luci-app-mosdns geo2txt; do
				printf '%s' "${lock_json}" | grep -q "\"${pkg}\"" || missing="${missing} ${pkg}"
			done
			# 2) CFI and its hard dependency must be locked to the same source
			#    commit/version; a mixed lock must never be assembled.
			lock_check="$(python3 - "${lock_file}" <<'PY'
import json, sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    print("lock-invalid")
    raise SystemExit(0)
packages = data.get("packages", {})
cfi = packages.get("luci-app-cloudflare-ip")
mark = packages.get("cloudflare-ip-mark-exec")
if not isinstance(cfi, dict) or not isinstance(mark, dict):
    print("missing-cfi-mark")
    raise SystemExit(0)
def repo(value):
    return str(value or "").removesuffix(".git").rstrip("/")
problems = []
if repo(cfi.get("repository")) != repo(mark.get("repository")):
    problems.append("repository")
if cfi.get("ref") != mark.get("ref"):
    problems.append("ref")
if cfi.get("packageVersion") != mark.get("packageVersion"):
    problems.append("packageVersion")
if problems:
    print("mismatch:" + ",".join(problems))
else:
    print("ok:%s" % mark.get("packageVersion", ""))
PY
)"
			case "${lock_check}" in
			ok:*)
				mark_version="${lock_check#ok:}"
				;;
			*)
				missing="${missing} CFI/Mark同源锁(${lock_check:-lock-invalid})"
				mark_version=""
				;;
			esac
			# 3) Probe the configured apk repository indexes rather than trusting
			#    only keys in source-lock.json. Mark must actually be published
			#    for this target's PACKAGE_ARCH in at least one configured feed.
			#    OpenWrt 25.12 的 packages.adb 是 apk v3 二进制 ADB 索引（非明文，
			#    不能用 grep 搜包名）；明文/旧格式索引直接匹配，二进制索引则用同一次
			#    Pages 部署发布的 candidate.json qualificationLevels 校验该
			#    version/arch 已通过构建验证。
			if [ -z "${missing}" ]; then
				index_found=""
				for index_url in ${index_urls}; do
					: > "${index_tmp}"
					if ! curl -fsSL --connect-timeout 5 --max-time 15 --retry 1 --retry-delay 1 "${index_url}" -o "${index_tmp}" 2>/dev/null || [ ! -s "${index_tmp}" ]; then
						# 每个配置到设备上的自有 feed 地址都必须真实可下载：
						# 只探测到其中一条能拿到 Mark 就放行，会漏掉另一条
						# 404（例如目标版本/架构还没发布）到 apk 阶段才报错。
						missing="${missing} feed索引不可达(${index_url})"
						continue
					fi
					if [ -n "${index_found}" ]; then
						continue
					fi
					: > "${probe_file}"
					python3 - "${index_tmp}" "${candidate_file}" "${index_url}" "${mark_version}" > "${probe_file}" 2>/dev/null <<'PY' || true
import json, pathlib, re, sys
idx_path, cand_path, url, mark_version = sys.argv[1:5]
raw = pathlib.Path(idx_path).read_bytes()
name = b"cloudflare-ip-mark-exec"
# 1) 明文索引（测试夹具或旧格式）：直接匹配包名与版本。
if name in raw:
    if not mark_version or mark_version.encode() in raw:
        print("plaintext-index")
    else:
        print("plaintext-version-mismatch")
    raise SystemExit(0)
# 2) apk v3 二进制 ADB 索引：从同次部署的 candidate.json 检查该 cell。
m = re.search(r"/([0-9]+\.[0-9]+\.[0-9]+)/([^/]+)/packages\.adb$", url)
if not m:
    print("unparseable-index-url")
    raise SystemExit(0)
version, arch = m.group(1), m.group(2)
try:
    cand = json.loads(pathlib.Path(cand_path).read_text(encoding="utf-8"))
except Exception:
    print("candidate-unavailable")
    raise SystemExit(0)
qualified = {"build-verified", "build-install-qualified", "device-runtime-qualified"}
for row in cand.get("qualificationLevels", []):
    if (
        row.get("package") == "cloudflare-ip-mark-exec"
        and row.get("openwrtVersion") == version
        and row.get("packageArch") == arch
        and row.get("level") in qualified
    ):
        print("candidate:%s" % row.get("level"))
        raise SystemExit(0)
print("candidate-no-mark-cell")
PY
					probe="$(cat "${probe_file}")"
					case "${probe}" in
					plaintext-index|candidate:*)
						index_found="yes"
						;;
					esac
				done
				[ -n "${index_found}" ] || missing="${missing} cloudflare-ip-mark-exec(${PACKAGE_ARCH} feed index)"
			fi
			# source-lock.json 自引入 mosdns 起就固定带这两个键，CDN 还在返回旧
			# 副本时键检查也会通过。dispatch 触发时用它 payload 里的
			# feed_run_id 对齐线上 candidate.json 的 buildId，才能证明这次部署
			# 真的已经生效；没有期望值时保持旧行为（手动/定时触发）。
			if [ -z "${missing}" ] && [ -n "${expected}" ]; then
				candidate="$(cat "${candidate_file}")"
				actual=""
				if [ -n "${candidate}" ]; then
					actual="$(printf '%s' "${candidate}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("buildId", ""))' 2>/dev/null || true)"
				fi
				[ "${actual}" = "${expected}" ] || missing="${missing} buildId(期望 ${expected}，实际 ${actual:-未取到})"
			fi
			[ -z "${missing}" ] && break
		fi
		if [ "${attempt}" -ge "${attempts}" ]; then
			if [ ! -s "${lock_file}" ]; then
				die "取不到 feed 的 source-lock.json：${url}（已重试 ${attempts} 次）"
			fi
			case "${missing}" in
			*cloudflare-ip-mark-exec*|*CFI/Mark*)
				die "feed 未发布配套 Mark 包（缺${missing}，已重试 ${attempts} 次）：CFI 的硬依赖 cloudflare-ip-mark-exec 必须与 luci-app-cloudflare-ip 同源发布并出现在当前配置的 ${PACKAGE_ARCH} feed 索引中。
      等 yun-openwrt-packages 的 feed 流水线部署完成（Pages 部署成功）再重跑，别在这里绕。"
				;;
			*feed索引不可达*)
				die "自有 feed 索引不可达（缺${missing}，已重试 ${attempts} 次）：target ${YUNWRT_TARGET_ID} 配置的每一条 feed 地址都必须返回有效的 packages.adb。
      等 yun-openwrt-packages 发布对应版本/架构的 feed，或核对 targets/${YUNWRT_TARGET_ID}.env 的 SELF_FEED_VERSIONS 后再重跑。"
				;;
			*)
				die "线上 feed 还没发布配套版（缺${missing}，已重试 ${attempts} 次）：继续构建只会装到 OpenWrt-Add 的无补丁 mosdns。
      等 yun-openwrt-packages 的 feed 流水线部署完成（Pages 部署成功）再重跑，别在这里绕。"
				;;
			esac
		fi
		attempt=$((attempt + 1))
		sleep "${interval}"
	done
	FEED_LOCK_FINGERPRINT="$(compute_feed_fingerprint_from_file "${lock_file}")" ||
		die "无法计算 feed source-lock 指纹：${url}"
	echo "    feed 已带 mosdns / luci-app-mosdns 以及同源 CFI / Mark（${url}${expected:+，buildId=${expected}}）"
}

# 供 CI 在 repository_dispatch 触发时先探测：只读线上 feed，不做任何本地准备。
if [ "${CLI_CHECK_FEED}" -eq 1 ]; then
	check_feed_ready
	exit 0
fi

mkdir -p "${ROOT_DIR}/build-log"
echo "==> 1/7 校验本地构建配置（target=${YUNWRT_TARGET_ID} arch=${PACKAGE_ARCH}）"
series="$(cat "${ROOT_DIR}/profiles/series")"
[[ "$series" =~ ^[0-9]+\.[0-9]+$ ]] || die "版本线无效"
for profile in ${PACKAGE_PROFILES}; do
    [ -s "${ROOT_DIR}/profiles/packages.$profile" ] || die "缺少包清单 $profile"
done

echo "==> 2/7 base 校验"
bash "${ROOT_DIR}/scripts/verify-bases.sh"

echo "==> 3/7 包检查"
bash "${ROOT_DIR}/scripts/check-packages.sh"

echo "==> 4/7 组装"
bash "${ROOT_DIR}/scripts/assemble.sh"

echo "==> 5/7 feed 就绪检查 + 预置 ImageBuilder（注入自有 feed）"

check_feed_ready


# 构建期的仓库顺序独立于写入 rootfs 的 apk 配置。
prepare_imagebuilder() {
	local work ib_name tarball extract_dir dl_cache marker feed
	# CI 会把 cache-meta 解析出的版本传进来，保证缓存键与本次实际构建版本一致。
	if [ -n "${YUNWRT_VERSION_UP:-}" ]; then
		VERSION_UP="${YUNWRT_VERSION_UP}"
	else
		VERSION_UP="$(resolve_latest_release_version "${series//./\\.}")" || true
	fi
	[ -n "${VERSION_UP}" ] || die "无法解析 ${series} 系列的最新 release"

	work="${ROOT_DIR}/build/build_${YUNWRT_TARGET_ID//-/_}"
	ib_name="openwrt-imagebuilder-${VERSION_UP}-${SDK_PREFIX}.Linux-x86_64"
	ib_dir="${work}/${ib_name}"
	# 只缓存原始压缩包，不缓存解压后会被改写 .config / repositories / Makefile / GRUB
	# 且带 bin/ 产物的目录树，避免重复补丁或旧镜像混入产物。
	if [ ! -d "${ib_dir}" ]; then
		mkdir -p "${work}" "${IB_CACHE_DIR}"
		tarball="${IB_CACHE_DIR}/${ib_name}.tar.zst"
		if [ ! -s "${tarball}" ]; then
			echo "    imagebuilder: 缓存未命中，下载 ${ib_name}.tar.zst"
			tmp_tarball="${tarball}.download.$$"
			rm -f "${tmp_tarball}"
			if ! curl -fSL --http1.1 --retry 5 --retry-all-errors --retry-delay 3 --connect-timeout 15 \
				-o "${tmp_tarball}" \
				"https://downloads.openwrt.org/releases/${VERSION_UP}/targets/${OPENWRT_TARGET}/${OPENWRT_SUBTARGET}/${ib_name}.tar.zst"; then
				rm -f "${tmp_tarball}"
				die "ImageBuilder 下载失败：${VERSION_UP}"
			fi
			mv -f "${tmp_tarball}" "${tarball}"
		else
			echo "    imagebuilder: 命中缓存 ${ib_name}.tar.zst"
		fi
		extract_dir="${work}/.extract-${ib_name}"
		rm -rf "${extract_dir}"
		mkdir -p "${extract_dir}"
		if ! tar --zstd -xf "${tarball}" -C "${extract_dir}"; then
			rm -rf "${extract_dir}"
			rm -f "${tarball}"
			die "ImageBuilder 解包失败：${VERSION_UP}（已删除损坏的缓存压缩包，重跑会重新下载）"
		fi
		[ -d "${extract_dir}/${ib_name}" ] || { rm -rf "${extract_dir}"; die "ImageBuilder 解包产物不完整：${ib_name}"; }
		mv "${extract_dir}/${ib_name}" "${ib_dir}"
		rm -rf "${extract_dir}"
	fi
	[ -f "${ib_dir}/repositories" ] || die "预置失败：${ib_dir}/repositories 不存在"

	# 只把 ImageBuilder 的 dl/（apk 包下载缓存）接到跨运行缓存目录；bin/、build_dir/、
	# .config、repositories 等一律每次从干净压缩包重建。
	# .feed-fingerprint 记录这份 dl 对应的 source-lock+公钥指纹；feed 更新后旧缓存
	# 直接清空，避免同版本号不同内容的包被复用。
	dl_cache="${DL_CACHE_ROOT}/${SDK_PREFIX}-${VERSION_UP}-${PACKAGE_ARCH}"
	mkdir -p "${dl_cache}"
	marker="${dl_cache}/.feed-fingerprint"
	if [ -f "${marker}" ] && [ "$(cat "${marker}")" != "${FEED_LOCK_FINGERPRINT}" ]; then
		echo "    package-cache: feed 指纹变化，清空旧下载缓存"
		find "${dl_cache}" -mindepth 1 -maxdepth 1 ! -name '.feed-fingerprint' -exec rm -rf -- {} +
	fi
	printf '%s\n' "${FEED_LOCK_FINGERPRINT}" > "${marker}"
	rm -rf "${ib_dir}/dl"
	ln -s "${dl_cache}" "${ib_dir}/dl"

	# 分区几何必须与设备逐项一致（D11）：IB 默认 p1=16 MiB / p2=104 MiB，
	# 布局不同会让 platform_check_image 判定「layout changed」→ get_image_dd 整盘写，
	# 而新镜像 p1 只剩 16 MiB，platform_copy_config 写不进配置包且 do_stage2 不查返回值。
	# ImageBuilder 没有 KERNEL_PARTSIZE 的 make 变量映射，只能写进解包后的 .config。
	# 分区几何与 GRUB 模板修补只适用于 x86/64 combined-efi 镜像。
	if [ "${APPLY_X86_GRUB}" = "1" ]; then
	[ -f "${ib_dir}/.config" ] || die "预置失败：${ib_dir}/.config 不存在"
	set_ib_config() {
		local key="$1" val="$2" file="${ib_dir}/.config"
		if grep -q "^${key}=" "$file"; then
			sed -i.bak "s|^${key}=.*|${key}=${val}|" "$file" && rm -f "${file}.bak"
		else
			# ImageBuilder 不附带 Kconfig（无 config/*.in），无法回溯定义；键不在自带
			# .config 里基本只意味着上游改名。追加无效键会静默回退默认值，所以直接停。
			die "IB .config 中没有 ${key}，上游可能已更名（拒绝追加无效键）"
		fi
		grep -qx "${key}=${val}" "$file" || die "写入 ${key}=${val} 失败"
	}
	# p1 里的 grub.cfg 必须与设备原版逐字段一致：sysupgrade 会整块重写 p1，
	# 镜像那份会直接顶掉现网（title/yunshu、timeout=0、无 console=、mitigations=off）。
	# .config 只能给 title/timeout/bootopts；CONFIG_GRUB_CONSOLE=y 是保住
	# 「terminal_input console serial」的必要条件，但它会无条件往内核 cmdline 塞
	# console=tty1 与 console=ttyS0,115200n8，所以模板与 Makefile 也得改。

	# 选解包后的 ImageBuilder 目录这一层：Build/grub-config 是 p1 中 grub.cfg 的唯一来源。
	# files/ 只进 rootfs，不参与 p1 的 FAT 生成；后处理 p1 则要重写 FAT 并重算校验，
	# 既容易破坏 GPT/FAT，也让镜像不再由构建系统直接产出。
	align_ib_grub() {
		local img="$1/target/linux/x86/image" mk tpl
		mk="${img}/Makefile"

		# ① 内核 cmdline 不注入 console=：把拼 console 参数的那行整行清空。
		#    GRUB_TERMINALS 仍含 console，grub 自身的双终端输出不受影响。
		sed -i.bak 's|^GRUB_CONSOLE_CMDLINE += console=.*$|GRUB_CONSOLE_CMDLINE :=|' "${mk}"
		rm -f "${mk}.bak"
		grep -qx 'GRUB_CONSOLE_CMDLINE :=' "${mk}" ||
			die "grub 补丁失败：未能清空 GRUB_CONSOLE_CMDLINE（上游 Makefile 可能已变）"

		# ② @CMDLINE@ 用 strip，避免 BOOTOPTS 为空时渲染出尾随空格。
		sed -i.bak 's|s#@CMDLINE@#$(BOOTOPTS) $(GRUB_CONSOLE_CMDLINE)#g|s#@CMDLINE@#$(strip $(BOOTOPTS) $(GRUB_CONSOLE_CMDLINE))#g|' "${mk}"
		rm -f "${mk}.bak"
		grep -q 's#@CMDLINE@#$(strip ' "${mk}" ||
			die "grub 补丁失败：@CMDLINE@ 未改成 strip"

		# ③ 模板里 @CMDLINE@ 移到 noinitrd 之后，与设备原文顺序一致。
		for tpl in "${img}/grub-efi.cfg" "${img}/grub-pc.cfg"; do
			sed -i.bak \
				-e 's|@GPT_ROOTPART@ @CMDLINE@ noinitrd|@GPT_ROOTPART@ noinitrd @CMDLINE@|' \
				-e 's|@ROOTPART@ @CMDLINE@ noinitrd|@ROOTPART@ noinitrd @CMDLINE@|' "${tpl}"
			rm -f "${tpl}.bak"
			grep -qE '@(GPT_)?ROOTPART@ noinitrd @CMDLINE@' "${tpl}" ||
				die "grub 补丁失败：$(basename "${tpl}") 的 @CMDLINE@ 顺序未调整"
		done

		# 渲染结果必须与设备原版逐字节一致（唯一预期差异是镜像自己的 PARTUUID）。
		# 这里用同一组占位符做一次离线渲染，早失败优于发布后才发现 p1 被顶掉。
		local want got
		want="$(printf '%s\n' \
			'serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1 --rtscts=off' \
			'terminal_input console serial; terminal_output console serial' \
			'' \
			'set default="0"' \
			'set timeout="0"' \
			'search -l kernel -s root' \
			'' \
			'menuentry "yunshu" {' \
			$'\tlinux /boot/vmlinuz root=__ROOT__ rootwait noinitrd mitigations=off' \
			'}' \
			'menuentry "yunshu (failsafe)" {' \
			$'\tlinux /boot/vmlinuz failsafe=true root=__ROOT__ rootwait noinitrd mitigations=off' \
			'}')"
		got="$(sed \
			-e 's#@SERIAL_CONFIG@#serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1 --rtscts=off#g' \
			-e 's#@TERMINAL_CONFIG@#terminal_input console serial; terminal_output console serial#g' \
			-e 's#@GPT_ROOTPART@#root=__ROOT__ rootwait#g' \
			-e 's#@CMDLINE@#mitigations=off#g' \
			-e 's#@TIMEOUT@#0#g' \
			-e 's#@TITLE@#yunshu#g' \
			"${img}/grub-efi.cfg")"
		[ "${got}" = "${want}" ] || die "grub.cfg 渲染结果与设备原版不一致：
${got}"
	}
	if [ "${#X86_IB_CONFIG_KEYS[@]}" -gt 0 ]; then
		for kv in "${X86_IB_CONFIG_KEYS[@]}"; do
			set_ib_config "${kv%%=*}" "${kv#*=}"
		done
	fi
	align_ib_grub "${ib_dir}"
	fi

	mapfile -t feeds < <(feed_list_urls)
	[ "${#feeds[@]}" -gt 0 ] || die "yun-feed.list 里没有 feed 地址"
	feed="${feeds[0]}"

	mkdir -p "${ib_dir}/keys"
	shopt -s nullglob
	keyfiles=("${ROOT_DIR}"/overlay/keys/*.rsa.pub)
	[ "${#keyfiles[@]}" -gt 0 ] || die "overlay/keys 下没有公钥"
	cp -f "${keyfiles[@]}" "${ib_dir}/keys/"

	# 自有 feed 可能按版本分多条（例如 25.12.7 内核包 + 25.12.6 既有包）。
	# 统一按清单顺序置顶，并清掉旧构建残留在其他位置的同名条目。
	tmp_repos="${ib_dir}/repositories.yun"
	: > "${tmp_repos}"
	for f in "${feeds[@]}"; do
		printf '%s\n' "${f}" >> "${tmp_repos}"
	done
	grep -vxF -f <(printf '%s\n' "${feeds[@]}") "${ib_dir}/repositories" >> "${tmp_repos}" || true
	mv -f "${tmp_repos}" "${ib_dir}/repositories"
	for f in "${feeds[@]}"; do
		grep -qxF "${f}" "${ib_dir}/repositories" || die "自有 feed 未写入 ImageBuilder repositories：${f}"
	done

	# 补充源排在自有及官方源之后（仅 x86 等声明了 OpenWrt-Add 源的 target）。
	oa_feed="${OA_FEED}"
	if [ "${USE_OA_FEED}" = "1" ] && [ -n "${oa_feed}" ]; then
		if ! grep -qxF "${oa_feed}" "${ib_dir}/repositories"; then
			printf '%s\n' "${oa_feed}" >> "${ib_dir}/repositories"
		fi
	fi
	[ "$(head -n1 "${ib_dir}/repositories")" = "${feed}" ] ||
		die "ImageBuilder repositories 首位不是自有 feed：$(head -n1 "${ib_dir}/repositories")"
	echo "    version: ${VERSION_UP}"
	echo "    feed: ${feeds[*]}"
}
prepare_imagebuilder

echo "==> 6/7 OpenWrt ImageBuilder"
VERSION="$VERSION_UP"
files="${ROOT_DIR}/build/files"
mkdir -p "$files/etc/apk/keys" "$files/etc/apk/repositories.d"
if [ "${USE_OA_FEED}" = "1" ]; then
curl -fsSL --retry 3 https://qiusimons.github.io/OpenWrt-Add/keys/custom-feed.rsa.pub -o "$ib_dir/keys/custom-feed.rsa.pub"
cp "$ib_dir/keys/custom-feed.rsa.pub" "$files/etc/apk/keys/"
printf '%s\n' "$oa_feed" > "$files/etc/apk/repositories.d/customfeeds.list"
fi

# APK 的 ABI 字段可能附带多个标签，仅使用首个字段。
python3 - "$ib_dir/Makefile" <<'PYTHON'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
p.write_text(s.replace("awk -F= '{print $$2; exit}'", """awk -F= '{split($$2,a," "); print a[1]; exit}'"""))
PYTHON
packages="$(for prof in ${PACKAGE_PROFILES}; do awk '{sub(/#.*/, "")} NF {print}' "${ROOT_DIR}/build/profiles/packages.${prof}"; done | tr '\n' ' ')"
# OpenWrt 25.12 ImageBuilder 的 PROFILE 只接受单个 profile（Makefile 里
# USER_PROFILE="$(PROFILE_FILTER)" 是单值），空格拼接多个只会构建第一个。
# 每个设备 profile 单独跑一次 make image，产物统一落在 IB 的 bin/ 下。
: > "${IB_LOG}"
for ib_profile in ${PROFILE_LIST}; do
	echo "    profile: ${ib_profile}"
	# shellcheck disable=SC2086
	make -C "$ib_dir" image PROFILE="${ib_profile}" PACKAGES="$packages" FILES="$files" ${EXTRA_MAKE_ARGS} 2>&1 | tee -a "$IB_LOG"
done

mapfile -t yun_feed_urls < <(feed_list_urls)
[ "${#yun_feed_urls[@]}" -gt 0 ] || die "yun-feed.list 里没有 feed 地址"
ib_repos="${ib_dir}/repositories"
[ -n "${ib_repos}" ] || die "找不到 ImageBuilder repositories，无法复核 feed 顺序"
[ "$(head -n1 "${ib_repos}")" = "${yun_feed_urls[0]}" ] ||
	die "ImageBuilder repositories 首位被改成 $(head -n1 "${ib_repos}")，应为 ${yun_feed_urls[0]}"
for f in "${yun_feed_urls[@]}"; do
	grep -qxF "${f}" "${ib_repos}" || die "ImageBuilder repositories 缺少自有 feed：${f}"
done
echo "    feed 顺序复核通过：自有 feed 仍在首位"

echo "==> 6/7 缺包检查"
skipped="$(sed -n 's/.*skipping: //p' "${IB_LOG}" | tr '\n' ' ' | sed 's/  */ /g')"
[ -z "${skipped}" ] || die "以下包在 feed 中不可用，镜像不完整：${skipped}"

echo "==> 6/7 OpenClash 看门狗门禁（防 feed 回退到坏版本）"
bash "${ROOT_DIR}/scripts/check-openclash-watchdog.sh"

echo "==> 6/7 openclash-dns-guard 门禁（overlay 进 rootfs + 开机自启）"
bash "${ROOT_DIR}/scripts/check-dns-guard.sh"

echo "==> 6/7 mosdns 配置门禁（自带配置与二进制配套、953 真能监听）"
bash "${ROOT_DIR}/scripts/check-mosdns-config.sh"

echo "==> 6/7 patch 基线（按实际解析出的 release）"
bash "${ROOT_DIR}/scripts/check-patch-bases.sh" "${VERSION}"

echo "==> 7/7 产物整理"
MANIFESTS=()
for prof in ${PROFILE_LIST}; do
	mapfile -t _manifests < <(find "${ib_dir}/bin/targets/${OPENWRT_TARGET}/${OPENWRT_SUBTARGET}" -maxdepth 1 -name "*${prof}*.manifest" -type f)
	[ "${#_manifests[@]}" -eq 1 ] || die "找不到唯一的 ${prof} manifest（实际 ${#_manifests[@]} 个），构建产物不完整"
	MANIFESTS+=("${_manifests[0]}")
done
MANIFEST="${MANIFESTS[0]}"

KERNEL="$(sed -n 's/^kernel - \([^ ]*\).*/\1/p' "${MANIFEST}" | head -1)"
[ -n "${KERNEL}" ] || KERNEL="unknown"

echo "==> 5b 清单核对（请求的包必须在 manifest 里，显式移除的除外）"
ALL="$(for prof in ${PACKAGE_PROFILES}; do cat "${ROOT_DIR}/build/profiles/packages.${prof}"; done |
	sed 's/[[:space:]]*#.*//' | tr -d '\r' | awk 'NF' | sort -u)"
REMOVED="$(printf '%s\n' "${ALL}" | sed -n 's/^-//p' | sort -u)"
EXPECTED="$(printf '%s\n' "${ALL}" | grep -v '^-')"
if [ -n "${REMOVED}" ]; then
	EXPECTED="$(printf '%s\n' "${EXPECTED}" | grep -vxF -f <(printf '%s\n' "${REMOVED}") || true)"
fi
for MANIFEST in "${MANIFESTS[@]}"; do
	man_name="$(basename "${MANIFEST}")"
	missing=""
	for p in ${EXPECTED}; do
		case "${p}" in
		libcurl) pattern='^(libcurl|libcurl4) - ' ;;
		*) pattern="^${p} - " ;;
		esac
		grep -qE "${pattern}" "${MANIFEST}" || missing="${missing} ${p}"
	done
	[ -z "${missing}" ] || die "${man_name} 中缺少：${missing}"

	# CFI 的硬依赖核对：只要镜像里安装了 luci-app-cloudflare-ip，manifest 必须
	# 显式包含 cloudflare-ip-mark-exec，不能依赖 apk 静默求解或只看显式清单。
	if grep -qE '^luci-app-cloudflare-ip - ' "${MANIFEST}"; then
		grep -qE '^cloudflare-ip-mark-exec - ' "${MANIFEST}" ||
			die "${man_name} 中 luci-app-cloudflare-ip 已安装但缺少硬依赖 cloudflare-ip-mark-exec"
	fi

	# 反向核对：显式移除的包（-pkg）必须真的不在 manifest 里。只从 EXPECTED 里划掉
	# 不算验证——上游一旦不认 `-` 语法，这些包会静默留在镜像里。
	removed_present=""
	for p in ${REMOVED}; do
		if grep -qE "^${p} - " "${MANIFEST}"; then
			removed_present="${removed_present} ${p}"
		fi
	done
	[ -z "${removed_present}" ] || die "${man_name} 中显式移除的包仍在镜像里：${removed_present}（-pkg 语法可能已失效）"
done

mkdir -p "$ROOT_DIR/build/artifact"
stamp="$(date -u +%F)"
export VERSION STAMP="$stamp" PROFILE FS
for fs in ${FS_LIST}; do
	FS="$fs"
	for PROFILE in ${PROFILE_LIST}; do
		glob_tpl="${IMAGE_GLOB_TEMPLATE}"
		glob="$(eval "printf '%s' \"${glob_tpl}\"")"
		# shellcheck disable=SC2086
		images=("$ib_dir"/bin/targets/${OPENWRT_TARGET}/${OPENWRT_SUBTARGET}/${glob})
		[ "${#images[@]}" -eq 1 ] || die "${PROFILE}/${fs} 镜像数量异常：${#images[@]}"
		name_tpl="${IMAGE_NAME_TEMPLATE}"
		dest="$(eval "printf '%s' \"${name_tpl}\"")"
		cp "${images[0]}" "$ROOT_DIR/build/artifact/${dest}"
		echo "    ${dest}"
	done
done

if [ "${MAKE_VHDX}" = "1" ]; then
	# Hyper-V 动态 VHDX：ImageBuilder 不带 qemu-img，VHDX_IMAGES 又默认关闭，
	# 只能从 ext4 原始镜像自行转换。口径对齐 SWrt：只做 ext4，gzip 后发布。
	vhdx_src="$(ls -1 "${ROOT_DIR}"/build/artifact/YunWrt-*-ext4-combined-efi.img.gz 2>/dev/null | head -1)"
	[ -n "${vhdx_src}" ] || die "找不到 ext4 镜像，无法生成 VHDX"
	command -v qemu-img >/dev/null 2>&1 || die "缺少 qemu-img，无法生成 VHDX（Debian/Ubuntu 装 qemu-utils）"
	vhdx="${vhdx_src%.img.gz}.vhdx"
	raw="${ROOT_DIR}/build/.vhdx-src.img"
	gunzip -c "${vhdx_src}" > "${raw}"
	# 唯一能证明 .config 与模板改写真落到产物的检查：从 p1 读 grub.cfg、从 GPT 读分区尺寸。
	if ! bash "${ROOT_DIR}/scripts/check-artifact.sh" "${raw}"; then
		rm -f "${raw}"
		die "产物回查失败"
	fi
	qemu-img convert -f raw -O vhdx -o subformat=dynamic "${raw}" "${vhdx}"
	rm -f "${raw}"
	gzip -9 -n "${vhdx}"
	echo "    $(basename "${vhdx}.gz")"
fi

# 发布附带按 target 区分的校验文件；x86 保持原文件名兼容既有发布习惯。
ck_tpl="${CHECKSUM_NAME}"
checksum_name="$(eval "printf '%s' \"${ck_tpl}\"")"
(
	cd "${ROOT_DIR}/build/artifact"
	shopt -s nullglob
	checksum_files=(*.img.gz *.vhdx.gz *.bin)
	[ "${#checksum_files[@]}" -gt 0 ] || die "build/artifact 下没有可校验的镜像"
	sha256 "${checksum_files[@]}" > "${checksum_name}"
)
echo "    ${checksum_name}"

# 记录本次构建所用 feed 索引的指纹，供日后复现与溯源。
# 原来指向 qiusimons.github.io/OpenWrt-Add —— 那正是 mosdns 装错版本的来源：
# 它的 mosdns-5.3.4-r15 是无补丁构建，与 luci-app-mosdns 不配套。mosdns 现在
# 由自有 feed 提供配套版（见 docs/decisions/D15），因此改为记录自有 feed。
FEED_URL="$(feed_list_urls | head -1)"
FEED_SHA="$(curl -fsSL --retry 3 "${FEED_URL}" 2>/dev/null | sha256 | awk '{print $1}' || true)"
ARTIFACT="$(basename "$(ls -1 "${ROOT_DIR}"/build/artifact/YunWrt-*.img.gz "${ROOT_DIR}"/build/artifact/YunWrt-*.bin 2>/dev/null | head -1)")"

jq -n \
	--arg built_at "${TS}" \
	--arg yunwrt_commit "${SHA}" \
	--arg target "${YUNWRT_TARGET_ID}" \
	--arg openwrt_target "${OPENWRT_TARGET}/${OPENWRT_SUBTARGET}" \
	--arg package_arch "${PACKAGE_ARCH}" \
	--arg openwrt_version "${VERSION}" \
	--arg kernel_version "${KERNEL}" \
	--arg feed_index_sha256 "${FEED_SHA:-unavailable}" \
	--arg artifact "${ARTIFACT}" \
	--rawfile manifest "${MANIFEST}" \
	'{
    built_at: $built_at,
    yunwrt_commit: $yunwrt_commit,
    target: $target,
    openwrt_target: $openwrt_target,
    package_arch: $package_arch,
    openwrt_version: $openwrt_version,
    kernel_version: $kernel_version,
    kmod_vermagic: "",
    feed_index_sha256: $feed_index_sha256,
    artifact: $artifact,
    packages: ($manifest | split("\n") | map(select(length > 0)) | map(split(" - ") | {name: .[0], version: (.[1] // "")})),
    capability_result: "not-run",
    failed_capabilities: []
  }' > "${LOG_JSON}"

echo "==> 完成 ${YUNWRT_TARGET_ID} / ${VERSION} / kernel ${KERNEL}"
echo "    build-log: ${LOG_JSON}"
rm -f "${IB_LOG}"
