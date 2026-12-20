#!/usr/bin/env bash
# 唯一构建入口。不向 build.sh 传版本：版本由上游 resolve_version() 决定（D3）。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
SHA="$(cat "${ROOT_DIR}/upstream/yaof.commit" 2>/dev/null || echo unknown)"
IB_LOG="$(mktemp -t yunwrt-ib-XXXXXX).log"
LOG_JSON="${ROOT_DIR}/build-log/${TS}-${SHA:0:7}.json"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# 自有 feed 的 mosdns/luci-app-mosdns 是后加的，而 feed 走 Pages 部署，跟本仓库的
# 提交不是同一个节奏：本仓库先跑、feed 流水线后部署完，这段空窗期里 apk 只能看到
# OpenWrt-Add 的同名 r15 无补丁构建，一路静默装进去，直到 8 分钟后的 mosdns 门禁
# 才报「不带 stats_api」——看起来像代码坏了，实际是 feed 还没发布。
# 这里对线上 source-lock.json 做短轮询（默认 15 次 × 2 秒），等 Pages 把新索引铺开；
# 超过窗口才报错，避免把「部署完成但 CDN 还没生效」当成代码问题。
# 依据是同上一次 Pages 部署一起发布的 source-lock.json（明文 JSON），它在就说明
# 索引也是同一批——比解 apk 的 .adb 索引稳。
check_feed_ready() {
	local feed url candidate_url lock candidate pkg missing attempt attempts interval expected actual
	feed="$(grep -v '^[[:space:]]*#' "${ROOT_DIR}/overlay/files/etc/apk/repositories.d/yun-feed.list" |
		awk 'NF' | head -1)"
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
	attempt=1
	while :; do
		missing=""
		lock="$(curl -fsSL --connect-timeout 5 --max-time 10 --retry 1 --retry-delay 1 "${url}" || true)"
		if [ -n "${lock}" ]; then
			for pkg in mosdns luci-app-mosdns; do
				printf '%s' "${lock}" | grep -q "\"${pkg}\"" || missing="${missing} ${pkg}"
			done
			# source-lock.json 自引入 mosdns 起就固定带这两个键，CDN 还在返回旧
			# 副本时键检查也会通过。dispatch 触发时用它 payload 里的
			# feed_run_id 对齐线上 candidate.json 的 buildId，才能证明这次部署
			# 真的已经生效；没有期望值时保持旧行为（手动/定时触发）。
			if [ -z "${missing}" ] && [ -n "${expected}" ]; then
				candidate="$(curl -fsSL --connect-timeout 5 --max-time 10 --retry 1 --retry-delay 1 "${candidate_url}" || true)"
				actual=""
				if [ -n "${candidate}" ]; then
					actual="$(printf '%s' "${candidate}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("buildId", ""))' 2>/dev/null || true)"
				fi
				[ "${actual}" = "${expected}" ] || missing="${missing} buildId(期望 ${expected}，实际 ${actual:-未取到})"
			fi
			[ -z "${missing}" ] && break
		fi
		if [ "${attempt}" -ge "${attempts}" ]; then
			if [ -z "${lock}" ]; then
				die "取不到 feed 的 source-lock.json：${url}（已重试 ${attempts} 次）"
			fi
			die "线上 feed 还没发布配套版（缺${missing}，已重试 ${attempts} 次）：继续构建只会装到 OpenWrt-Add 的无补丁 mosdns。
      等 yun-openwrt-packages 的 feed 流水线部署完成（Pages 部署成功）再重跑，别在这里绕。"
		fi
		attempt=$((attempt + 1))
		sleep "${interval}"
	done
	echo "    feed 已带 mosdns / luci-app-mosdns（${url}${expected:+，buildId=${expected}}）"
}

# 供 CI 在 repository_dispatch 触发时先探测：只读线上 feed，不做任何本地准备。
if [ "${1:-}" = "--check-feed" ]; then
	check_feed_ready
	exit 0
fi

echo "==> 1/7 接口检查"
bash "${ROOT_DIR}/scripts/check-upstream.sh"

echo "==> 2/7 base 校验"
bash "${ROOT_DIR}/scripts/verify-bases.sh"

echo "==> 3/7 包检查"
bash "${ROOT_DIR}/scripts/check-packages.sh"

echo "==> 4/7 组装"
bash "${ROOT_DIR}/scripts/assemble.sh"

echo "==> 5/7 feed 就绪检查 + 预置 ImageBuilder（注入自有 feed）"

check_feed_ready


# 上游 build.sh 只把自己维护的 feed 写进 IB 的 repositories；
# overlay/files 里的 yun-feed.list 只进镜像 rootfs，构建期 apk 看不到 → 自有包会被跳过。
# 因此先按上游即将使用的版本号把 IB 解包到位，注入 feed 地址与公钥；上游看到目录已存在即不再下载。
prepare_imagebuilder() {
	local series work ib_name ib_dir tarball feed
	series="$(sed -n 's/^[[:space:]]*local default_major="\([0-9][0-9.]*\)"$/\1/p' \
		"${ROOT_DIR}/build/scripts/build.sh" | head -1)"
	[ -n "${series}" ] || die "无法从上游 build.sh 解析版本线（default_major）——上游接口可能已变"

	VERSION_UP="$(curl -fsSL --retry 3 "https://downloads.openwrt.org/releases/" |
		grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+/"' | sed 's/href="//; s|/"||' |
		grep -E "^${series//./\\.}\.[0-9]+$" | sort -V | tail -1)"
	[ -n "${VERSION_UP}" ] || die "无法解析 ${series} 系列的最新 release"

	work="${ROOT_DIR}/build/build_x86_64_generic"
	ib_name="openwrt-imagebuilder-${VERSION_UP}-x86-64.Linux-x86_64"
	ib_dir="${work}/${ib_name}"
	if [ ! -d "${ib_dir}" ]; then
		mkdir -p "${work}"
		tarball="${work}/${ib_name}.tar.zst"
		curl -fsSL --retry 3 --retry-delay 2 -o "${tarball}" \
			"https://downloads.openwrt.org/releases/${VERSION_UP}/targets/x86/64/${ib_name}.tar.zst" ||
			die "ImageBuilder 下载失败：${VERSION_UP}"
		tar --zstd -xf "${tarball}" -C "${work}" || die "ImageBuilder 解包失败"
		rm -f "${tarball}"
	fi
	[ -f "${ib_dir}/repositories" ] || die "预置失败：${ib_dir}/repositories 不存在"

	# 分区几何必须与设备逐项一致（D11）：IB 默认 p1=16 MiB / p2=104 MiB，
	# 布局不同会让 platform_check_image 判定「layout changed」→ get_image_dd 整盘写，
	# 而新镜像 p1 只剩 16 MiB，platform_copy_config 写不进配置包且 do_stage2 不查返回值。
	# ImageBuilder 没有 KERNEL_PARTSIZE 的 make 变量映射，只能写进解包后的 .config。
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
	set_ib_config CONFIG_TARGET_KERNEL_PARTSIZE 64
	set_ib_config CONFIG_TARGET_ROOTFS_PARTSIZE 1024

	# p1 里的 grub.cfg 必须与设备原版逐字段一致：sysupgrade 会整块重写 p1，
	# 镜像那份会直接顶掉现网（title/yunshu、timeout=0、无 console=、mitigations=off）。
	# .config 只能给 title/timeout/bootopts；CONFIG_GRUB_CONSOLE=y 是保住
	# 「terminal_input console serial」的必要条件，但它会无条件往内核 cmdline 塞
	# console=tty1 与 console=ttyS0,115200n8，所以模板与 Makefile 也得改。
	set_ib_config CONFIG_GRUB_CONSOLE y
	set_ib_config CONFIG_GRUB_TITLE '"yunshu"'
	set_ib_config CONFIG_GRUB_TIMEOUT '"0"'
	set_ib_config CONFIG_GRUB_BOOTOPTS '"mitigations=off"'
	set_ib_config CONFIG_GRUB_BAUDRATE 115200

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
	align_ib_grub "${ib_dir}"

	mapfile -t feeds < <(grep -v '^[[:space:]]*#' "${ROOT_DIR}/overlay/files/etc/apk/repositories.d/yun-feed.list" |
		awk 'NF')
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

	# 上游 build/scripts/build.sh 随后会用 `sed -i "1i"` 把 OpenWrt-Add 插到
	# repositories 第一行，把自有 feed 挤到第二位。mosdns 与 luci-app-mosdns 在
	# 两个源里是同一个版本号，源顺序就决定了装哪一份——而 OpenWrt-Add 的
	# mosdns-5.3.4-r15 是无补丁构建，装上就是 953 端口那份故障。
	# 上游那句插入被 `if ! grep -qxF` 包着，所以先把 OpenWrt-Add 追加到末尾，
	# 幂等检查就会命中，它不会再插到第一位。
	oa_feed="https://qiusimons.github.io/OpenWrt-Add/x86_64/packages.adb"
	if ! grep -qxF "${oa_feed}" "${ib_dir}/repositories"; then
		printf '%s\n' "${oa_feed}" >> "${ib_dir}/repositories"
	fi
	[ "$(head -n1 "${ib_dir}/repositories")" = "${feed}" ] ||
		die "ImageBuilder repositories 首位不是自有 feed：$(head -n1 "${ib_dir}/repositories")"
	echo "    version: ${VERSION_UP}"
	echo "    feed: ${feeds[*]}"
}
prepare_imagebuilder

echo "==> 6/7 构建（上游 ImageBuilder）"
set +e
bash "${ROOT_DIR}/build/scripts/build.sh" x86 64 generic packages.x86_64 2>&1 | tee "${IB_LOG}"
rc=${PIPESTATUS[0]}
set -e
[ "${rc}" -eq 0 ] || die "上游 build.sh 退出码 ${rc}，日志：${IB_LOG}"

# 兜底复核：prepare_imagebuilder 里是把 OpenWrt-Add 追加到末尾、借上游的
# `grep -qxF` 幂等检查挡住它抢首位。上游若改了写法（无条件 sed 1i、或换成
# 别的前置注入），这条就不再成立，自有 feed 会被挤到第二位，同版本号的
# mosdns 就可能装成 OpenWrt-Add 的无补丁构建。这里按上游跑完后的实际文件复核。
mapfile -t yun_feed_urls < <(grep -v '^[[:space:]]*#' "${ROOT_DIR}/overlay/files/etc/apk/repositories.d/yun-feed.list" |
	awk 'NF')
[ "${#yun_feed_urls[@]}" -gt 0 ] || die "yun-feed.list 里没有 feed 地址"
ib_repos="$(find "${ROOT_DIR}/build" -maxdepth 5 -path '*openwrt-imagebuilder-*/repositories' -type f | head -1)"
[ -n "${ib_repos}" ] || die "找不到 ImageBuilder repositories，无法复核 feed 顺序"
[ "$(head -n1 "${ib_repos}")" = "${yun_feed_urls[0]}" ] ||
	die "ImageBuilder repositories 首位被改成 $(head -n1 "${ib_repos}")，应为 ${yun_feed_urls[0]}"
for f in "${yun_feed_urls[@]}"; do
	grep -qxF "${f}" "${ib_repos}" || die "ImageBuilder repositories 缺少自有 feed：${f}"
done
echo "    feed 顺序复核通过：自有 feed 仍在首位"

echo "==> 6/7 缺包检查（上游默认 WARNING 跳过，这里升级为硬失败）"
skipped="$(sed -n 's/.*skipping: //p' "${IB_LOG}" | tr '\n' ' ' | sed 's/  */ /g')"
[ -z "${skipped}" ] || die "以下包在 feed 中不可用，镜像不完整：${skipped}"

echo "==> 6/7 OpenClash 看门狗门禁（防 feed 回退到坏版本）"
bash "${ROOT_DIR}/scripts/check-openclash-watchdog.sh"

echo "==> 6/7 openclash-dns-guard 门禁（overlay 进 rootfs + 开机自启）"
bash "${ROOT_DIR}/scripts/check-dns-guard.sh"

echo "==> 6/7 mosdns 配置门禁（自带配置与二进制配套、953 真能监听）"
bash "${ROOT_DIR}/scripts/check-mosdns-config.sh"

VERSION="$(sed -n 's/.*Using OpenWrt release: //p' "${IB_LOG}" | head -1)"
[ -n "${VERSION}" ] || die "无法从构建日志解析 OpenWrt 版本"
[ "${VERSION}" = "${VERSION_UP}" ] ||
	die "上游实际使用 ${VERSION}，与预置的 ${VERSION_UP} 不一致：自有 feed 可能未注入"

echo "==> 6/7 patch 基线（按实际解析出的 release）"
bash "${ROOT_DIR}/scripts/check-patch-bases.sh" "${VERSION}"

echo "==> 7/7 产物整理"
MANIFEST="$(find "${ROOT_DIR}/build" -path '*/bin/targets/x86/64/*.manifest' -type f | head -1)"
[ -n "${MANIFEST}" ] || die "找不到 manifest，构建产物不完整"

KERNEL="$(sed -n 's/^kernel - \([^ ]*\).*/\1/p' "${MANIFEST}" | head -1)"
[ -n "${KERNEL}" ] || KERNEL="unknown"

echo "==> 5b 清单核对（请求的包必须在 manifest 里，显式移除的除外）"
ALL="$(cat "${ROOT_DIR}/build/profiles/packages.common" "${ROOT_DIR}/build/profiles/packages.x86_64" |
	sed 's/[[:space:]]*#.*//' | tr -d '\r' | awk 'NF' | sort -u)"
REMOVED="$(printf '%s\n' "${ALL}" | sed -n 's/^-//p' | sort -u)"
EXPECTED="$(printf '%s\n' "${ALL}" | grep -v '^-')"
if [ -n "${REMOVED}" ]; then
	EXPECTED="$(printf '%s\n' "${EXPECTED}" | grep -vxF -f <(printf '%s\n' "${REMOVED}") || true)"
fi
missing=""
for p in ${EXPECTED}; do
	case "${p}" in
	libcurl) pattern='^(libcurl|libcurl4) - ' ;;
	*) pattern="^${p} - " ;;
	esac
	grep -qE "${pattern}" "${MANIFEST}" || missing="${missing} ${p}"
done
[ -z "${missing}" ] || die "manifest 中缺少：${missing}"

# 反向核对：显式移除的包（-pkg）必须真的不在 manifest 里。只从 EXPECTED 里划掉
# 不算验证——上游一旦不认 `-` 语法，这些包会静默留在镜像里。
removed_present=""
for p in ${REMOVED}; do
	if grep -qE "^${p} - " "${MANIFEST}"; then
		removed_present="${removed_present} ${p}"
	fi
done
[ -z "${removed_present}" ] || die "显式移除的包仍在镜像里：${removed_present}（-pkg 语法可能已失效）"

# 产物改名：上游产物固定带 YAOF 前缀
for f in "${ROOT_DIR}"/build/artifact/YAOF-*; do
	[ -e "${f}" ] || continue
	n="$(dirname "$f")/$(basename "$f" | sed 's/^YAOF-/YunWrt-/')"
	mv -f "$f" "$n"
	echo "    $(basename "$n")"
done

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

# 发布只附带一个合并校验文件；本地构建与流水线保持同一口径。
(
	cd "${ROOT_DIR}/build/artifact"
	sha256 YunWrt-*.img.gz YunWrt-*.vhdx.gz > "YunWrt-${VERSION}.sha256sum"
)
echo "    YunWrt-${VERSION}.sha256sum"

# 记录本次构建所用 feed 索引的指纹，供日后复现与溯源。
# 原来指向 qiusimons.github.io/OpenWrt-Add —— 那正是 mosdns 装错版本的来源：
# 它的 mosdns-5.3.4-r15 是无补丁构建，与 luci-app-mosdns 不配套。mosdns 现在
# 由自有 feed 提供配套版（见 docs/decisions/D15），因此改为记录自有 feed。
FEED_URL="$(grep -v '^[[:space:]]*#' "${ROOT_DIR}/overlay/files/etc/apk/repositories.d/yun-feed.list" |
	awk 'NF' | head -1)"
FEED_SHA="$(curl -fsSL --retry 3 "${FEED_URL}" 2>/dev/null | sha256 | awk '{print $1}' || true)"
ARTIFACT="$(basename "$(ls -1 "${ROOT_DIR}"/build/artifact/YunWrt-*.img.gz 2>/dev/null | head -1)")"

jq -n \
	--arg built_at "${TS}" \
	--arg yaof_commit "${SHA}" \
	--arg openwrt_version "${VERSION}" \
	--arg kernel_version "${KERNEL}" \
	--arg feed_index_sha256 "${FEED_SHA:-unavailable}" \
	--arg artifact "${ARTIFACT}" \
	--rawfile manifest "${MANIFEST}" \
	'{
    built_at: $built_at,
    yaof_commit: $yaof_commit,
    openwrt_version: $openwrt_version,
    kernel_version: $kernel_version,
    kmod_vermagic: "",
    feed_index_sha256: $feed_index_sha256,
    artifact: $artifact,
    packages: ($manifest | split("\n") | map(select(length > 0)) | map(split(" - ") | {name: .[0], version: (.[1] // "")})),
    capability_result: "not-run",
    failed_capabilities: []
  }' > "${LOG_JSON}"

echo "==> 完成 ${VERSION} / kernel ${KERNEL}"
echo "    build-log: ${LOG_JSON}"
rm -f "${IB_LOG}"
