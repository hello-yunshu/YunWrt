#!/usr/bin/env bash
# Fixtures for check_feed_ready. A stale Pages copy still lists mosdns, so only
# the buildId comparison can tell it apart from the freshly deployed feed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat >"$TMP/lock.json" <<'JSON'
{"packages":{
  "mosdns":{"packageVersion":"5.3.4"},
  "luci-app-mosdns":{"packageVersion":"1.7.15"},
  "geo2txt":{"packageVersion":"1.0.1"},
  "luci-app-cloudflare-ip":{"repository":"https://github.com/hello-yunshu/luci-app-cloudflare-ip.git","ref":"6d67f235a88203ce55eb79ce441385c9b50c97ae","packageVersion":"3.2.1"},
  "cloudflare-ip-mark-exec":{"repository":"https://github.com/hello-yunshu/luci-app-cloudflare-ip.git","ref":"6d67f235a88203ce55eb79ce441385c9b50c97ae","packageVersion":"3.2.1"}
}}
JSON
# Same shape, but without the packages the readiness check looks for.
cat >"$TMP/lock-old.json" <<'JSON'
{"packages":{"luci-app-cloudflare-ip":{"packageVersion":"2.7.0"}}}
JSON
# CFI/Mark lock entries disagree on ref: must fail even when Mark is indexed.
cat >"$TMP/lock-mismatch.json" <<'JSON'
{"packages":{
  "mosdns":{"packageVersion":"5.3.4"},
  "luci-app-mosdns":{"packageVersion":"1.7.15"},
  "luci-app-cloudflare-ip":{"repository":"https://github.com/hello-yunshu/luci-app-cloudflare-ip.git","ref":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","packageVersion":"3.2.1"},
  "cloudflare-ip-mark-exec":{"repository":"https://github.com/hello-yunshu/luci-app-cloudflare-ip.git","ref":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","packageVersion":"3.2.1"}
}}
JSON
# 25.12.7 index only has OpenWrt-Add kernel packages; 25.12.6 carries CFI/Mark.
cat >"$TMP/index-25127.txt" <<'EOF'
kmod-tcp-bbr3-6.12.122-r1.apk
vmlinux-btf-6.12.122-r10.apk
EOF
cat >"$TMP/index-25126.txt" <<'EOF'
luci-app-cloudflare-ip-3.2.1-r1.apk
cloudflare-ip-mark-exec-3.2.1-r1.apk
mosdns-5.3.4.apk
EOF
# Same index shape without any Mark package.
cat >"$TMP/index-no-mark.txt" <<'EOF'
luci-app-cloudflare-ip-3.2.1-r1.apk
mosdns-5.3.4.apk
EOF
# Missing index file (curl fails, as with a 404 on packages.adb).
printf '{"buildId":"111"}\n' >"$TMP/candidate-old.json"
printf '{"buildId":"222"}\n' >"$TMP/candidate-new.json"
# Real OpenWrt 25.12 feed indexes are apk v3 binary ADB files (ADBd...), not
# plaintext; package names are not greppable. Availability is confirmed from
# the candidate.json qualificationLevels published with the same Pages deploy.
mkdir -p "$TMP/adb/25.12.7/x86_64" "$TMP/adb/25.12.6/x86_64"
printf 'ADBd\205\131\013\164\024\125\232\056\110\310\203' >"$TMP/adb/25.12.7/x86_64/packages.adb"
printf 'ADBd\205\131\013\164\024\125\232\056\110\310\203' >"$TMP/adb/25.12.6/x86_64/packages.adb"
cat >"$TMP/candidate-adb.json" <<'JSON'
{"buildId":"222","qualificationLevels":[
  {"package":"cloudflare-ip-mark-exec","openwrtVersion":"25.12.7","packageArch":"x86_64","level":"unsupported","runtimeCheck":"not-applicable"},
  {"package":"cloudflare-ip-mark-exec","openwrtVersion":"25.12.6","packageArch":"x86_64","level":"build-verified","runtimeCheck":"pending"}
]}
JSON
cat >"$TMP/candidate-adb-no-mark.json" <<'JSON'
{"buildId":"222","qualificationLevels":[
  {"package":"cloudflare-ip-mark-exec","openwrtVersion":"25.12.7","packageArch":"x86_64","level":"unsupported","runtimeCheck":"not-applicable"}
]}
JSON
cat >"$TMP/candidate-adb-unqualified.json" <<'JSON'
{"buildId":"222","qualificationLevels":[
  {"package":"cloudflare-ip-mark-exec","openwrtVersion":"25.12.6","packageArch":"x86_64","level":"pending","runtimeCheck":"pending"}
]}
JSON

run_case() {
	local name="$1" expected="$2" lock="$3" candidate="$4" indexes="$5" want="$6" expect_text="${7:-}" rc=0
	set +e
	FEED_READY_ATTEMPTS=1 FEED_READY_INTERVAL=0 \
	FEED_EXPECTED_BUILD_ID="${expected}" \
	FEED_READY_LOCK_URL="file://${lock}" \
	FEED_READY_CANDIDATE_URL="file://${candidate}" \
	FEED_READY_INDEX_URLS="${indexes}" \
		bash "${ROOT}/scripts/build.sh" --check-feed >"${TMP}/out.log" 2>&1
	rc=$?
	set -e
	if [ "${want}" = ok ] && [ "${rc}" -ne 0 ]; then
		echo "FAIL ${name}: expected success, got rc=${rc}"
		sed -n '1,8p' "${TMP}/out.log"
		return 1
	fi
	if [ "${want}" = fail ] && [ "${rc}" -eq 0 ]; then
		echo "FAIL ${name}: expected failure, got rc=0"
		return 1
	fi
	if [ -n "${expect_text}" ] && ! grep -qF "${expect_text}" "${TMP}/out.log"; then
		echo "FAIL ${name}: expected output containing '${expect_text}'"
		sed -n '1,8p' "${TMP}/out.log"
		return 1
	fi
	echo "PASS ${name} (rc=${rc})"
}

BOTH_INDEXES="file://${TMP}/index-25127.txt file://${TMP}/index-25126.txt"
run_case "matching buildId + same-source CFI/Mark in 25.12.6 index" 222 "${TMP}/lock.json" "${TMP}/candidate-new.json" "${BOTH_INDEXES}" ok
run_case "stale buildId is rejected" 222 "${TMP}/lock.json" "${TMP}/candidate-old.json" "${BOTH_INDEXES}" fail
run_case "no expected buildId keeps legacy behaviour" "" "${TMP}/lock.json" "${TMP}/candidate-old.json" "${BOTH_INDEXES}" ok
run_case "missing package keys still fail" "" "${TMP}/lock-old.json" "${TMP}/candidate-old.json" "${BOTH_INDEXES}" fail
run_case "Mark missing from feed index fails" "" "${TMP}/lock.json" "${TMP}/candidate-new.json" "file://${TMP}/index-25127.txt file://${TMP}/index-no-mark.txt" fail "feed 未发布配套 Mark 包"
run_case "missing Mark index file fails" "" "${TMP}/lock.json" "${TMP}/candidate-new.json" "file://${TMP}/index-missing.txt" fail "feed 未发布配套 Mark 包"
run_case "CFI/Mark lock ref mismatch fails" "" "${TMP}/lock-mismatch.json" "${TMP}/candidate-new.json" "${BOTH_INDEXES}" fail "feed 未发布配套 Mark 包"

ADB_INDEXES="file://${TMP}/adb/25.12.7/x86_64/packages.adb file://${TMP}/adb/25.12.6/x86_64/packages.adb"
run_case "binary ADB index + candidate build-verified cell passes" "" "${TMP}/lock.json" "${TMP}/candidate-adb.json" "${ADB_INDEXES}" ok
run_case "binary ADB index + matching buildId passes" 222 "${TMP}/lock.json" "${TMP}/candidate-adb.json" "${ADB_INDEXES}" ok
run_case "binary ADB index without candidate mark cell fails" "" "${TMP}/lock.json" "${TMP}/candidate-adb-no-mark.json" "${ADB_INDEXES}" fail "feed 未发布配套 Mark 包"
run_case "binary ADB index with unqualified cell fails" "" "${TMP}/lock.json" "${TMP}/candidate-adb-unqualified.json" "${ADB_INDEXES}" fail "feed 未发布配套 Mark 包"
run_case "unreachable configured index fails even when another index has Mark" "" "${TMP}/lock.json" "${TMP}/candidate-adb.json" "file://${TMP}/adb/25.12.7/x86_64/packages-missing.adb file://${TMP}/adb/25.12.6/x86_64/packages.adb" fail "feed索引不可达"

# 每个 target 只保留自己声明且软件源已发布的 OpenWrt 版本目录。
assert_feed_list() {
	local target="$1" arch="$2" expected="$3" must_not="$4" out
	out="$(ROOT_DIR="${ROOT}" bash -c 'source "$1/scripts/target-env.sh"; load_target_env "$2" >/dev/null; self_feed_urls' _ "${ROOT}" "${target}")"
	if ! printf '%s\n' "${out}" | grep -qF "/${arch}/packages.adb"; then
		echo "FAIL feed list ${target}: missing arch ${arch}:
${out}"
		return 1
	fi
	if [ -n "${expected}" ] && ! printf '%s\n' "${out}" | grep -qF "${expected}"; then
		echo "FAIL feed list ${target}: missing ${expected}:
${out}"
		return 1
	fi
	if [ -n "${must_not}" ] && printf '%s\n' "${out}" | grep -qF "${must_not}"; then
		echo "FAIL feed list ${target}: unexpected ${must_not}:
${out}"
		return 1
	fi
	echo "PASS feed list ${target} -> ${out//$'\n'/, }"
}
assert_feed_list x86_64 x86_64 "25.12.7/x86_64/packages.adb" ""
assert_feed_list x86_64 x86_64 "25.12.6/x86_64/packages.adb" ""
assert_feed_list armsr-armv8 aarch64_generic "25.12.6/aarch64_generic/packages.adb" "25.12.7/"
assert_feed_list rockchip-armv8 aarch64_generic "25.12.6/aarch64_generic/packages.adb" "25.12.7/"
assert_feed_list mediatek-filogic aarch64_cortex-a53 "25.12.6/aarch64_cortex-a53/packages.adb" "25.12.7/"

# build.sh 以 --target 启动，子脚本 assemble.sh / check-packages.sh 通过
# YUNWRT_TARGET 取 target；必须随 load_target_env 一并导出，否则 ARM 构建会
# 悄悄按默认 x86_64 组装（feed 地址、包清单都错）。
for t in x86_64 armsr-armv8 rockchip-armv8 mediatek-filogic; do
	got="$(bash -c 'source "$1/scripts/target-env.sh"; load_target_env "$2" >/dev/null; bash -c "source \"$1/scripts/target-env.sh\"; load_target_env >/dev/null; printf %s \"\$YUNWRT_TARGET_ID\""' _ "${ROOT}" "${t}")"
	if [ "${got}" != "${t}" ]; then
		echo "FAIL child target propagation: expected ${t}, got ${got:-<empty>}"
		exit 1
	fi
done
echo "PASS child target propagation"

echo "all feed-readiness fixtures passed"
