#!/usr/bin/env bash
# 凭据扫描门禁：默认扫工作树（tracked 文件），--history 扫全部提交，--self-test 证明门禁能真红。
# 任何命中都以非 0 退出，供 CI 直接当门禁用。
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="tree"
case "${1:-}" in
	--history) MODE="history" ;;
	--objects) MODE="objects" ;;
	--self-test) MODE="self-test" ;;
	"") ;;
	*)
		echo "用法: $0 [--history|--objects|--self-test]" >&2
		exit 2
		;;
esac

HITS="$(mktemp)"
trap 'rm -f "${HITS}"' EXIT

# 模板/占位/GitHub Actions 的 secrets 引用不算命中
ALLOW_RE='\$\{\{|GITHUB_TOKEN|your_|example\.(com|org)|CHANGEME|placeholder|REDACTED|<[A-Za-z_-]+>'

# 知名公共 DNS 解析器的 DoT/DoH 地址是基础设施配置，不是凭据。
# 仅在带显式 scheme 时放行；裸 IP 仍然命中，避免顺带放过订阅服务器地址。
DNS_RESOLVER_ALLOW_RE='(tls|https|quic|h3)://(1\.1\.1\.1|1\.0\.0\.1|8\.8\.8\.8|8\.8\.4\.4|9\.9\.9\.9|149\.112\.112\.112|223\.5\.5\.5|223\.6\.6\.6|119\.29\.29\.29|114\.114\.114\.114)([^0-9.]|$)'

# 源码里确实以裸 IP 出现的公开 DNS/ECS 默认地址（精确匹配，仅解除公网 IPv4 规则）：
#   114DNS: 114.114.114.114 / 114.114.115.115
#   DNSPod: 119.29.29.29；阿里 DNS: 223.5.5.5 / 223.6.6.6
#   mosdns 默认公共 ECS: 110.34.181.1
# 同一行里的其他公网 IP 或凭据仍会分别命中，不放宽任何其他规则。
PUBLIC_DNS_IP_ALLOW_RE='^(114[.]114[.]114[.]114|114[.]114[.]115[.]115|119[.]29[.]29[.]29|223[.]5[.]5[.]5|223[.]6[.]6[.]6|110[.]34[.]181[.]1)$'

# 逐行例外：源码里必须以裸 IP 出现的国内公共递归（阿里/腾讯/114 那几组）没法靠
# scheme 放行，又确实不是凭据。这类行在行尾加 `# yunwrt-scan: allow-public-ip` 显式豁免。
# 注意它只解除「公网 IPv4 / IPv6」两条规则的命中；凭据赋值、私钥、订阅链接、UUID
# 等规则照旧生效——否则这个标记就成了给真凭据开后门的开关。
IP_ALLOW_MARKER_RE='yunwrt-scan:[[:space:]]*allow-public-ip'

# name | ERE
PATTERNS=(
	'私钥|-----BEGIN [A-Z ]*PRIVATE KEY-----'
	'家目录|\/(Users|home)\/[A-Za-z0-9._-]+\/'
	'代理或订阅链接|(ss|ssr|vmess|vless|trojan|hysteria2?|tuic|socks5|clash)://'
	'MAC 地址|([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}'
	'凭据赋值|(password|passwd|passphrase|secret|api[_-]?key|token|uuid|psk|private[_-]?key|wpa[_-]?key)[[:space:]]*[:=][[:space:]]*[^[:space:]]{8,}'
	'云平台 token|(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35})'
	'UUID|([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'
	'阴影口令|^[^:]+:\$[0-9a-z]\$[^:]*:'
)

hit() { printf '[%s] %s\n' "$1" "${2//$'\t'/: }" >>"${HITS}"; }

# 批量判定：$1 = 待判定文件（每行 "file:line:content"），$2 = "no-ip" 时跳过公网 IP 两条规则
judge_file() {
	local lines="$1" mode="${2:-}" pat name re
	[ -s "${lines}" ] || return 0

	for pat in "${PATTERNS[@]}"; do
		name="${pat%%|*}"
		re="${pat#*|}"
		grep -iE -- "${re}" "${lines}" | grep -vE -- "${ALLOW_RE}" |
			while IFS= read -r l; do hit "${name}" "${l}"; done
	done

	# 历史/对象扫描跳过公网 IP：这两条规则的前提是「行尾标记」和「当前工作树可改」，
	# 对已经提交过的内容两者都不成立——历史里的裸 IP 既没法回填标记（要改写历史），
	# 也不能说明现在的工作树有问题；而这个仓库的文档本来就大量引用实测 IP
	# （递归地址、traceroute、DoT 端点）。凭据类规则在历史里照旧生效，
	# 现行状态由工作树扫描（带逐行标记）负责。
	if [ "${mode}" = "no-ip" ]; then
		return 0
	fi

	# 公网 IPv4：八位组必须 ≤255（排除 6.12.94.2023 这类版本号），且非私有/保留/文档段
	awk -v allow_ip="${PUBLIC_DNS_IP_ALLOW_RE}" '
	function is_priv(ip) {
		return ip ~ /^(0\.0\.0\.0|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|169\.254\.|255\.255\.|22[4-9]\.|2[3-5][0-9]\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.)/
	}
	function octets_ok(ip,   a, i) {
		split(ip, a, ".")
		for (i = 1; i <= 4; i++) if (a[i] + 0 > 255) return 0
		return 1
	}
	{
		t = $0; sub(/^[^\t]*\t/, "", t)
		bad = 0; s = t
		while (match(s, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
			ip = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
			if (octets_ok(ip) && !is_priv(ip) && ip !~ allow_ip) { bad = 1 }
		}
		if (bad) print
	}' "${lines}" | grep -vE -- "${ALLOW_RE}" | grep -vE -- "${DNS_RESOLVER_ALLOW_RE}" |
		grep -vE -- "${IP_ALLOW_MARKER_RE}" |
		while IFS= read -r l; do hit '公网 IPv4' "${l}"; done

	# 公网 IPv6：只看 2000::/3（当前全球单播分配段），天然排除时间戳、fe80::、fc00::、ff02::
	# 2001:db8::/32 是文档段，不算真实地址
	awk '
	{
		t = $0; sub(/^[^\t]*\t/, "", t)
		bad = 0; s = t
		while (match(s, /([0-9a-fA-F]{1,4}:){2,}[0-9a-fA-F]{0,4}/)) {
			ip = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
			if (ip ~ /^[23][0-9a-fA-F]{3}:/ && ip !~ /^2001:db8:/) { bad = 1 }
		}
		if (bad) print
	}' "${lines}" | grep -vE -- "${ALLOW_RE}" | grep -vE -- "${IP_ALLOW_MARKER_RE}" |
		while IFS= read -r l; do hit '公网 IPv6' "${l}"; done
}

scan_tracked() {
	local f
	while IFS= read -r f; do
		grep -HniE -- '' "${ROOT_DIR}/${f}" 2>/dev/null |
			sed "s|^${ROOT_DIR}/||" | sed -E 's/^([^:]+):([0-9]+):/\1:\2\t/' || true
	done < <(git -C "${ROOT_DIR}" ls-files)
}

scan_history() {
	# shellcheck disable=SC2046
	git -C "${ROOT_DIR}" grep -nIiE -e '.' $(git -C "${ROOT_DIR}" rev-list --all) -- . 2>/dev/null |
		sed -E 's/^([0-9a-f]{7,40}):([^:]+):([0-9]+):/\1 \2:\3\t/' || true
}

scan_names() {
	local f
	while IFS= read -r f; do
		case "${f}" in
		*.rsa.pub | *.pub) continue ;;
		# targets/*.env 是构建目标配置（target/subtarget/架构/包清单），不是
		# dotenv 凭据文件；只需要文件内容扫描，不按 .env 文件名误报。
		targets/*.env) continue ;;
		*id_rsa* | *id_ed25519* | *.pem | *.key | *.p12 | *.pfx | *.ovpn | *.env | *credential*)
			hit '可疑文件名' "${f}"
			;;
		esac
	done < <(git -C "${ROOT_DIR}" ls-files)
}

self_test() {
	local tmp
	tmp="$(mktemp -d)"

	# 样本在运行时拼出来，避免扫描器源码自身成为命中
	local gh_sample ip4 v6
	gh_sample="$(printf '%s%s' 'ghp_' '0123456789abcdefghij0123456789abcd')"
	ip4="8.$(printf '%s' '8.8.8')"
	v6="2408:$(printf '%s' '8207:1234::1')"
	printf 'leak.txt:1\tcfg = { api_key = "%s" }\n' "${gh_sample}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if [ ! -s "${HITS}" ]; then
		echo "FAIL self-test: 注入的假 token 未被检出（门禁不会红）" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: 注入的假 token 被检出 -> $(head -1 "${HITS}")"

	printf 'clean.txt:1\t# 没有任何凭据\nclean.txt:2\tPORT=8080\nclean.txt:3\tGITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}\nclean.txt:4\tnameserver 192.168.2.1\n' >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if [ -s "${HITS}" ]; then
		echo "FAIL self-test: 干净内容被误报" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: 干净内容放行"

	# 3) IP 判定：公网要红，版本号/时间戳/内网要绿
	printf 'a:1\tupstream %s\nb:1\tversion 6.12.94.2023.05.17\nc:1\ttime 13:28:21\nd:1\tv6 %s\ne:1\tv6 fe80::1\nf:1\tns 192.168.2.1\n' "${ip4}" "${v6}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if ! grep -qF "${ip4}" "${HITS}" || ! grep -qF '2408:' "${HITS}"; then
		echo "FAIL self-test: 公网 IP 未被检出" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	if grep -qE '(6\.12\.94\.2023|13:28:21|fe80:|192\.168\.)' "${HITS}"; then
		echo "FAIL self-test: 版本号/时间戳/内网地址被误报" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: 公网 IP 命中，版本号/时间戳/内网地址放行"

	# 4) 逐行豁免只解公网 IP，不能顺带放过凭据：带标记的行里塞真 token 必须照红。
	printf 'a:1\tns %s  # yunwrt-scan: allow-public-ip\nb:1\ttoken = "%s"  # yunwrt-scan: allow-public-ip\n' \
		"${ip4}" "${gh_sample}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if grep -qF '[公网 IPv4]' "${HITS}"; then
		echo "FAIL self-test: allow-public-ip 标记没生效（带标记的公网 IP 仍被误报）" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	if ! grep -qF "${gh_sample}" "${HITS}"; then
		echo "FAIL self-test: allow-public-ip 标记顺带放过了凭据（门禁被开后门）" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: allow-public-ip 只解公网 IP，同行的 token 仍然命中"

	# 5) 历史/对象模式：公网 IP 不判，凭据照判——否则历史扫描会被文档里的实测 IP 淹没
	printf 'a:1\tns %s\nb:1\ttoken = "%s"\n' "${ip4}" "${gh_sample}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines" no-ip
	if grep -qF '[公网 IPv4]' "${HITS}"; then
		echo "FAIL self-test: no-ip 模式仍在判公网 IP" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	if ! grep -qF "${gh_sample}" "${HITS}"; then
		echo "FAIL self-test: no-ip 模式把凭据一起放过了" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: no-ip 模式跳过公网 IP，凭据仍然命中"

	# 6) 精确公开 DNS 裸 IP 白名单：仅放行清单内地址，同行其他公网 IP/凭据仍红
	printf 'a:1\tns 119.29.29.29 223.5.5.5\nb:1\tns 114.114.114.114 114.114.115.115\nc:1\tns 110.34.181.1\n' >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if [ -s "${HITS}" ]; then
		echo "FAIL self-test: 公开 DNS 白名单地址被误报" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	printf 'a:1\tns 119.29.29.29 %s\n' "${ip4}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if ! grep -qF "${ip4}" "${HITS}"; then
		echo "FAIL self-test: 公开 DNS 同行夹带其他公网 IP 未命中" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	printf 'a:1\tns 119.29.29.29 token = "%s"\n' "${gh_sample}" >"${tmp}/lines"
	: >"${HITS}"
	judge_file "${tmp}/lines"
	if ! grep -qF "${gh_sample}" "${HITS}"; then
		echo "FAIL self-test: 公开 DNS 同行凭据未命中" >&2
		cat "${HITS}" >&2
		rm -rf "${tmp}"
		return 1
	fi
	echo "ok  self-test: 精确公开 DNS 白名单只放行清单 IP，同行其他 IP/凭据仍命中"
	rm -rf "${tmp}"
}

LINES="$(mktemp)"
trap 'rm -f "${HITS}" "${LINES}"' EXIT

case "${MODE}" in
self-test)
	self_test
	exit $?
	;;
objects)
	echo "==> 全量对象扫描（含不可达 blob，不只可达提交）"
	while IFS= read -r oid; do
		git -C "${ROOT_DIR}" cat-file blob "${oid}" 2>/dev/null |
			grep -nE '' | sed -E "s|^([0-9]+):|obj:${oid}:\1\t|"
	done < <(git -C "${ROOT_DIR}" cat-file --batch-all-objects --batch-check='%(objecttype) %(objectname)' |
		awk '$1 == "blob" { print $2 }') >"${LINES}"
	echo "    待扫行数：$(wc -l <"${LINES}" | tr -d ' ')"
	echo "    规则：凭据/私钥/订阅/UUID/MAC/口令；公网 IP 不参与（历史里已公开且无法回填标记）"
	judge_file "${LINES}" no-ip
	;;
tree)
	echo "==> 工作树扫描（tracked 文件）"
	scan_tracked >"${LINES}"
	echo "    待扫行数：$(wc -l <"${LINES}" | tr -d ' ')"
	judge_file "${LINES}"
	echo "==> 文件名扫描"
	scan_names
	;;
history)
	echo "==> 全历史扫描"
	scan_history >"${LINES}"
	echo "    待扫行数：$(wc -l <"${LINES}" | tr -d ' ')"
	echo "    规则：凭据/私钥/订阅/UUID/MAC/口令；公网 IP 不参与（历史里已公开且无法回填标记）"
	judge_file "${LINES}" no-ip
	;;
esac

if [ -s "${HITS}" ]; then
	printf '\n==> 命中 %s 条：\n' "$(wc -l <"${HITS}" | tr -d ' ')" >&2
	sort -u "${HITS}" >&2
	echo "==> 失败：存在疑似凭据，禁止发布" >&2
	exit 1
fi
echo "==> 通过：未发现疑似凭据"
