#!/usr/bin/env bash
# 独立构建只接受自有新增文件。对包内文件的修改须经 patches 的基线校验。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ERR=0
bad() { printf '  FAIL %s\n' "$*" >&2; ERR=$((ERR + 1)); }
ok() { printf '  ok  %s\n' "$*"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL jq 不可用，无法校验 meta.json" >&2; exit 1; }

echo "==> 每个 overlay 文件必须有 .meta.json"
while IFS= read -r f; do
	rel="${f#"${ROOT_DIR}/overlay/files/"}"
	case "$rel" in .gitkeep | *.DS_Store | *.meta.json) continue ;; esac
	[ -f "${f}.meta.json" ] || bad "缺少元数据：overlay/files/${rel}.meta.json"
done < <(find "${ROOT_DIR}/overlay/files" -type f | sort)

echo "==> 逐项校验 overlay 元数据"
while IFS= read -r m; do
	rel="${m#"${ROOT_DIR}/overlay/files/"}"
	rel="${rel%.meta.json}"
	kind="$(jq -r '.kind // empty' "$m")"
	upath="$(jq -r '.upstream_path // empty' "$m")"

	[ -f "${ROOT_DIR}/overlay/files/${rel}" ] || {
		bad "${rel}: meta.json 存在但文件不存在"
		continue
	}
	[ -n "${kind}" ] && [ -n "${upath}" ] || {
		bad "${rel}: meta.json 缺 kind/upstream_path"
		continue
	}

	[ "$upath" = "$rel" ] || bad "$rel: upstream_path 与目标路径不一致"
	[ "$kind" = add ] || bad "$rel: 覆盖包内文件必须通过 patches 校验基线"
done < <(find "${ROOT_DIR}/overlay/files" -name '*.meta.json' | sort)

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
