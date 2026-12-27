#!/usr/bin/env bash
# 独立构建只接受自有新增文件。对包内文件的修改须经 patches 的基线校验。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ERR=0
bad() { printf '  FAIL %s\n' "$*" >&2; ERR=$((ERR + 1)); }
ok() { printf '  ok  %s\n' "$*"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL jq 不可用，无法校验 meta.json" >&2; exit 1; }

echo "==> 每个 overlay 文件（含符号链接）必须有 .meta.json"
# overlay/files 为公共层；overlay/files.<arch> 为单架构专属层（如 files.x86_64）。
for oroot in "${ROOT_DIR}"/overlay/files "${ROOT_DIR}"/overlay/files.*; do
	[ -d "${oroot}" ] || continue
	while IFS= read -r f; do
		rootrel="${f#"${oroot}/"}"
		case "$rootrel" in .gitkeep | *.DS_Store | *.meta.json) continue ;; esac
		[ -f "${f}.meta.json" ] || bad "缺少元数据：${f}.meta.json"
	done < <(find "${oroot}" \( -type f -o -type l \) | sort)
done

echo "==> 逐项校验 overlay 元数据"
while IFS= read -r m; do
	case "$m" in
	"${ROOT_DIR}/overlay/files/"*) oroot="${ROOT_DIR}/overlay/files" ;;
	"${ROOT_DIR}/overlay/files."*)
		rest="${m#"${ROOT_DIR}/overlay/files."}"
		oroot="${ROOT_DIR}/overlay/files.${rest%%/*}"
		;;
	*) bad "无法识别的 overlay 路径：${m}"; continue ;;
	esac
	rel="${m#"${oroot}/"}"
	rel="${rel%.meta.json}"
	kind="$(jq -r '.kind // empty' "$m")"
	upath="$(jq -r '.upstream_path // empty' "$m")"

	# overlay 里的 etc/rc.d 启停链接在仓库里是悬空链接（目标 /etc/init.d/* 来自包），
	# 所以这里同时接受普通文件与符号链接。
	if [ ! -f "${oroot}/${rel}" ] && [ ! -L "${oroot}/${rel}" ]; then
		bad "${rel}: meta.json 存在但文件不存在"
		continue
	fi
	[ -n "${kind}" ] && [ -n "${upath}" ] || {
		bad "${rel}: meta.json 缺 kind/upstream_path"
		continue
	}

	[ "$upath" = "$rel" ] || bad "$rel: upstream_path 与目标路径不一致"
	[ "$kind" = add ] || bad "$rel: 覆盖包内文件必须通过 patches 校验基线"
done < <(find "${ROOT_DIR}"/overlay/files "${ROOT_DIR}"/overlay/files.* -name '*.meta.json' 2>/dev/null | sort)

echo "==> etc/rc.d 启停链接必须是相对链接，指向 ../init.d/<服务名>"
while IFS= read -r l; do
	rel="${l#*overlay/}"
	rel="${rel#*/}"
	name="${rel##*/}"
	svc="${name#S[0-9][0-9]}"
	svc="${svc#K[0-9][0-9]}"
	tgt="$(readlink "$l")"
	if [ "$tgt" = "../init.d/${svc}" ]; then
		ok "${rel} -> ${tgt}"
	else
		bad "${rel}: 链接目标应为 ../init.d/${svc}，实际为 ${tgt}"
	fi
done < <(find "${ROOT_DIR}"/overlay/files/etc/rc.d "${ROOT_DIR}"/overlay/files.*/etc/rc.d -type l 2>/dev/null | sort)

echo "==> patch 层元数据"
shopt -s nullglob
for d in "${ROOT_DIR}"/patches/*/; do
	name="$(basename "${d}")"
	[ -f "${d}meta.json" ] || continue
	for k in kind base_sha256 upstream_path; do
		v="$(jq -r --arg k "$k" '.[$k] // empty' "${d}meta.json")"
		[ -n "${v}" ] || bad "patches/${name}: meta.json 缺 ${k}"
	done
	[ -f "${d}apply.sh" ] || bad "patches/${name}: 缺 apply.sh"
	ls "${d}"*.patch >/dev/null 2>&1 || bad "patches/${name}: 没有 .patch"
	ok "patches/${name}"
done

if [ "$ERR" -ne 0 ]; then
    echo "==> base 校验失败：$ERR 项" >&2
    exit 1
fi
echo "==> base 校验通过"
