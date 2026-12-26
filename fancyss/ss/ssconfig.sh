#!/bin/sh

# fancyss script for asuswrt/merlin based router with software center

export FSS_BASE_EAGER_NODE_ENV=0
export FSS_BASE_SKIP_SHUNT_SOURCE=1
source /koolshare/scripts/ss_base.sh
. /koolshare/scripts/ss_run_logged.sh
[ -f /koolshare/scripts/ss_subscribe_profile_lib.sh ] && source /koolshare/scripts/ss_subscribe_profile_lib.sh
unset FSS_BASE_EAGER_NODE_ENV
unset FSS_BASE_SKIP_SHUNT_SOURCE
NEW_PATH=$(echo $PATH|tr ':' '\n'|sed '/opt/d;/mmc/d'|awk '!a[$0]++'|tr '\n' ':'|sed '$ s/:$//')
export PATH=${NEW_PATH}
#-----------------------------------------------
# Variable definitions
THREAD=""
LOG_FILE=/tmp/upload/ss_log.txt
CONFIG_FILE=/koolshare/ss/ssr.json
LOCK_FILE=/var/lock/koolss.lock
FIREWALL_PROFILE=/var/run/fancyss_firewall_profile
RUNTIME_NODE_PROFILE="${RUNTIME_NODE_PROFILE:-/var/run/fancyss_node_runtime_profile}"
FSS_SHUNT_DNS_READY_FILE=/var/run/fss_shunt_dns_filter.ready
FSS_IPV6_RUNTIME_STATE_FILE="${FSS_IPV6_RUNTIME_STATE_FILE:-/var/run/fss_ipv6_runtime.state}"
FSS_IPV6_RECOVER_PID_FILE="${FSS_IPV6_RECOVER_PID_FILE:-/var/run/fss_ipv6_recover.pid}"
FSS_IPV6_RECOVER_DELAYS="${FSS_IPV6_RECOVER_DELAYS:-5 10 15 30 30 60}"
FSS_IPV6_RECOVER_CMD="${FSS_IPV6_RECOVER_CMD:-/koolshare/ss/ssconfig.sh}"
FSS_LAST_WAN_IP_FILE="${FSS_LAST_WAN_IP_FILE:-/var/run/fss_last_wan_ip}"
WS_PIDFILE=/var/run/fancyss-websocketd.pid
DNSC_PORT=53
ISP_DNS1=""
ISP_DNS2=""
WAN_IPADDR=""
lan_ipaddr=""
ip_prefix_hex=""
WAN_ACTION=""
NAT_ACTION=""
WEB_ACTION=""
ARG_OBFS=""
OUTBOUNDS="[]"
LINUX_VER=$(uname -r|awk -F"." '{print $1$2}')

#-----------------------------------------------

set_lock() {
	exec 1000>"$LOCK_FILE"
	flock -x 1000
}

unset_lock() {
	flock -u 1000
	rm -rf "$LOCK_FILE"
}

refresh_runtime_context() {
	local local_ver=""
	[ -n "${THREAD}" ] || THREAD=$(grep -c '^processor' /proc/cpuinfo)
	local_ver="$(cat /koolshare/ss/version 2>/dev/null)"
	if [ -n "${local_ver}" ] && [ "${ss_basic_version_local}" != "${local_ver}" ]; then
		dbus set ss_basic_version_local="${local_ver}"
		ss_basic_version_local="${local_ver}"
	fi
	local wan_dns_raw=""
	if type fss_get_active_wan_dns_raw >/dev/null 2>&1; then
		wan_dns_raw="$(fss_get_active_wan_dns_raw 2>/dev/null)"
	else
		wan_dns_raw="$(nvram get wan0_dns 2>/dev/null)"
		[ -n "${wan_dns_raw}" ] || wan_dns_raw="$(nvram get wan1_dns 2>/dev/null)"
		[ -n "${wan_dns_raw}" ] || wan_dns_raw="$(nvram get wan_dns 2>/dev/null)"
	fi
	ISP_DNS1=$(printf '%s\n' "${wan_dns_raw}" | tr ' ' '\n' | grep -v '^0\.0\.0\.0$' | grep -v '^127\.0\.0\.1$' | sed -n 1p | grep -E "([0-9]{1,3}[\.]){3}[0-9]{1,3}|:")
	ISP_DNS2=$(printf '%s\n' "${wan_dns_raw}" | tr ' ' '\n' | grep -v '^0\.0\.0\.0$' | grep -v '^127\.0\.0\.1$' | sed -n 2p | grep -E "([0-9]{1,3}[\.]){3}[0-9]{1,3}|:")
	if type fss_get_active_wan_ipaddr >/dev/null 2>&1; then
		WAN_IPADDR="$(fss_get_active_wan_ipaddr 2>/dev/null)"
	else
		WAN_IPADDR=$(nvram get wan0_ipaddr 2>/dev/null)
		if [ -z "${WAN_IPADDR}" ] || [ "${WAN_IPADDR}" = "0.0.0.0" ]; then
			WAN_IPADDR=$(nvram get wan1_ipaddr 2>/dev/null)
		fi
		[ "${WAN_IPADDR}" = "0.0.0.0" ] && WAN_IPADDR=""
	fi
	lan_ipaddr=$(nvram get lan_ipaddr)
	ip_prefix_hex=$(nvram get lan_ipaddr | awk -F "." '{printf ("0x%02x", $1)} {printf ("%02x", $2)} {printf ("%02x", $3)} {printf ("00/0xffffff00\n")}')
	WAN_ACTION=$(ps | grep /jffs/scripts/wan-start | grep -v grep)
	NAT_ACTION=$(ps | grep /jffs/scripts/nat-start | grep -v grep)
	WEB_ACTION=$(ps | grep "ss_config.sh" | grep -v grep)
}

extract_xray_outbound_server_addr() {
	local out_file="$1"
	[ -s "${out_file}" ] || return 1
	run jq -r '[.settings.vnext[]?.address, .settings.servers[]?.address, .settings.address] | map(select(type == "string" and length > 0)) | .[0] // empty' "${out_file}" 2>/dev/null
}

resolve_ipv6_exit_server_addr() {
	if [ -n "${FSS_IPV6_EXIT_SERVER_ADDR:-}" ]; then
		printf '%s\n' "${FSS_IPV6_EXIT_SERVER_ADDR}"
		return 0
	fi
	[ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-follow}" = "node" ] || return 1
	if type ipv6_proxy_runtime_mode >/dev/null 2>&1 && [ "$(ipv6_proxy_runtime_mode)" != "tproxy_v6" ]; then
		return 1
	fi
	local target_id="" out_file="" addr=""
	if type ipv6_proxy_resolve_node_id >/dev/null 2>&1; then
		target_id="$(ipv6_proxy_resolve_node_id 2>/dev/null)" || target_id=""
	else
		target_id="${ss_basic_proxy_ipv6_node:-}"
	fi
	[ -n "${target_id}" ] || return 1
	out_file="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR:-/tmp/fancyss_shunt/outbounds}/${target_id}_outbounds.json"
	addr="$(extract_xray_outbound_server_addr "${out_file}" 2>/dev/null)" || addr=""
	[ -n "${addr}" ] || return 1
	FSS_IPV6_EXIT_SERVER_ADDR="${addr}"
	printf '%s\n' "${addr}"
}

fss_shunt_ipv6_rule_server_addrs() {
	[ "${ss_basic_mode:-}" = "7" ] && [ "${ss_basic_proxy_ipv6:-0}" = "1" ] || return 0
	[ -s "${FSS_SHUNT_RUNTIME_IPV6_FILE:-}" ] || return 0
	local node_id="" addr=""
	awk -F '|' '$2 ~ /^[0-9]+$/ && !seen[$2]++ {print $2}' "${FSS_SHUNT_RUNTIME_IPV6_FILE}" |
	while IFS= read -r node_id
	do
		addr="$(extract_xray_outbound_server_addr "${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${node_id}_outbounds.json")" || continue
		case "${addr}" in ""|*[!a-fA-F0-9:.]*) continue ;; esac
		if __valid_ip_silent "${addr}"; then
			printf '%s\n' "${addr}"
		fi
	done | awk 'NF && !seen[$0]++'
}

add_wan_bypass_ips_to_ignlist() {
	local _ip=""
	local ipv6_exit_addr="${FSS_IPV6_EXIT_SERVER_ADDR:-}"
	for _ip in ${ISP_DNS1} ${ISP_DNS2}; do
		[ -n "${_ip}" ] || continue
		case "${_ip}" in
		*:*)
			ipset -! add ignlist6 "${_ip}" >/dev/null 2>&1 || true
			;;
		*)
			if printf '%s' "${_ip}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
				if ! ipset -q test router "${_ip}" >/dev/null 2>&1; then
					ipset -! add ignlist "${_ip}" >/dev/null 2>&1 || true
				fi
			fi
			;;
		esac
	done
	if [ -n "${WAN_IPADDR}" ]; then
		case "${WAN_IPADDR}" in
		*:*)
			ipset -! add ignlist6 "${WAN_IPADDR}" >/dev/null 2>&1 || true
			;;
		*)
			if printf '%s' "${WAN_IPADDR}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
				ipset -! add ignlist "${WAN_IPADDR}" >/dev/null 2>&1 || true
			fi
			;;
		esac
	fi
	if [ -z "${ipv6_exit_addr}" ] && type resolve_ipv6_exit_server_addr >/dev/null 2>&1; then
		ipv6_exit_addr="$(resolve_ipv6_exit_server_addr 2>/dev/null)" || ipv6_exit_addr=""
	fi
	if [ -n "${ipv6_exit_addr}" ]; then
		case "${ipv6_exit_addr}" in
		*:*)
			ipset -! add ignlist6 "${ipv6_exit_addr}" >/dev/null 2>&1 || true
			;;
		*)
			if printf '%s' "${ipv6_exit_addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
				ipset -! add ignlist "${ipv6_exit_addr}" >/dev/null 2>&1 || true
			fi
			;;
		esac
	fi
	if [ -n "${FSS_CHAIN_EXTRA_BYPASS_IPS:-}" ]; then
		for _ip in ${FSS_CHAIN_EXTRA_BYPASS_IPS}; do
			[ -n "${_ip}" ] || continue
			case "${_ip}" in
			*:*)
				ipset -! add ignlist6 "${_ip}" >/dev/null 2>&1 || true
				;;
			*)
				if printf '%s' "${_ip}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
					ipset -! add ignlist "${_ip}" >/dev/null 2>&1 || true
				fi
				;;
			esac
		done
	fi
	type fss_shunt_ipv6_rule_server_addrs >/dev/null 2>&1 || return 0
	for _ip in $(fss_shunt_ipv6_rule_server_addrs); do
		case "${_ip}" in
		*:*) ipset -! add ignlist6 "${_ip}" >/dev/null 2>&1 || true ;;
		*) ipset -! add ignlist "${_ip}" >/dev/null 2>&1 || true ;;
		esac
	done
}

warn_xray_allow_insecure_removed() {
	local proto_label="$1"
	local ai_val="$2"
	local pcs_val="$3"
	if [ "${ai_val}" = "1" ] || [ "${ai_val}" = "true" ]; then
		if [ -z "${pcs_val}" ]; then
			echo_date "⚠️警告：当前${proto_label}节点勾选了跳过证书验证(allowInsecure)，但未配置pinnedPeerCertSha256！"
			echo_date "⚠️Xray-core v26.6+ 已彻底移除 allowInsecure，自签/过期证书连接将直接握手失败；请改用有效证书或填写 pinnedPeerCertSha256 / verifyPeerCertByName。"
		else
			echo_date "ℹ️提示：当前${proto_label}节点已配置 pinnedPeerCertSha256，新版 Xray 将忽略 allowInsecure 并按证书指纹校验。"
		fi
	fi
}

normalize_ss2022_password() {
	[ "${ss_basic_type}" = "0" ] || return 0
	printf '%s' "${ss_basic_method}" | grep -q '^2022-' || return 0
	printf '%s' "${ss_basic_password}" | grep -q ':' && return 0

	local decoded=""
	decoded="$(printf '%s' "${ss_basic_password}" | base64_decode 2>/dev/null)"
	[ -n "${decoded}" ] || return 0
	printf '%s' "${decoded}" | grep -q ':' || return 0

	ss_basic_password="${decoded}"
}

refresh_schema2_secret_fields() {
	local current_node_id=""
	local raw_password=""

	[ "$(fss_detect_storage_schema)" = "2" ] || return 0
	current_node_id="$(fss_get_current_node_id 2>/dev/null)"
	[ -n "${current_node_id}" ] || return 0

	case "${ss_basic_type}" in
	0|1)
		raw_password="$(fss_get_node_field_plain "${current_node_id}" password 2>/dev/null)"
		if [ -n "${raw_password}" ] && [ "${raw_password}" != "${ss_basic_password}" ]; then
			ss_basic_password="${raw_password}"
		fi
		;;
	9)
		raw_password="$(fss_get_node_field_plain "${current_node_id}" anytls_pass 2>/dev/null)"
		if [ -n "${raw_password}" ] && [ "${raw_password}" != "${ss_basic_anytls_pass}" ]; then
			ss_basic_anytls_pass="${raw_password}"
		fi
		;;
	esac
}

get_model_name(){
	local ODMPID=$(nvram get odmpid)
	local PRODUCTID=$(nvram get productid)
	if [ -n "${ODMPID}" ];then
		echo "${ODMPID}"
	else
		echo "${PRODUCTID}"
	fi
}

set_skin(){
	local UI_TYPE=ASUSWRT
	local SC_SKIN=$(nvram get sc_skin)
	local TS_FLAG=$(grep -o "2ED9C3" /www/css/difference.css 2>/dev/null|head -n1)
	local ROG_FLAG=$(cat /www/form_style.css|grep -A1 ".tab_NW:hover{"|grep "background"|sed 's/,//g'|grep -o "2071044")
	local TUF_FLAG=$(cat /www/form_style.css|grep -A1 ".tab_NW:hover{"|grep "background"|sed 's/,//g'|grep -o "D0982C")
	local WRT_FLAG=$(cat /www/form_style.css|grep -A1 ".tab_NW:hover{"|grep "background"|sed 's/,//g'|grep -o "4F5B5F")
	if [ -n "${TS_FLAG}" ];then
		UI_TYPE="TS"
	else
		if [ -n "${TUF_FLAG}" ];then
			UI_TYPE="TUF"
		fi
		if [ -n "${ROG_FLAG}" ];then
			UI_TYPE="ROG"
		fi
		if [ -n "${WRT_FLAG}" ];then
			UI_TYPE="ASUSWRT"
		fi
	fi
	if [ -z "${SC_SKIN}" -o "${SC_SKIN}" != "${UI_TYPE}" ];then
		nvram set sc_skin="${UI_TYPE}"
		nvram commit
	fi
}

get_time(){
	local src="$1"
	local debug="$2"
	local url="${src}"
	local curl_tls_opt=""
	local local_now=""
	case "${url}" in
		http://*|https://*) ;;
		*) url="https://${url}" ;;
	esac
	local_now="$(date +%s 2>/dev/null || echo 0)"
	case "${local_now}" in
		''|*[!0-9]*) local_now=0 ;;
	esac
	# 路由器冷启动时钟停留在历史纪元时证书校验可能不可用，仅在时钟明显滞后时允许回退跳过校验
	nistTime=$(run curl-fancyss -4sI --connect-timeout 2 --max-time 2 "${url}" | grep -i "^Date:")
	if [ -z "${nistTime}" ] && [ "${local_now}" -lt 1700000000 ]; then
		nistTime=$(run curl-fancyss -4skI --connect-timeout 2 --max-time 2 "${url}" | grep -i "^Date:")
	fi
	if [ -z "${nistTime}" ]; then
		return 1
	fi
	dateString=$(echo $nistTime | cut -d' ' -f2-7)
	dayString=$(echo $nistTime | cut -d' ' -f2-2)
	dateValue=$(echo $nistTime | cut -d' ' -f3-3)
	monthValue=$(echo $nistTime | cut -d' ' -f4-4)
	yearValue=$(echo $nistTime | cut -d' ' -f5-5)
	timeValue=$(echo $nistTime | cut -d' ' -f6-6)
	timeZoneValue=$(echo $nistTime | cut -d' ' -f7-7)
	#echo $dateString
		case $monthValue in
			"Jan")
				monthValue="01"
			;;
		"Feb")
			monthValue="02"
			;;
		"Mar")
			monthValue="03"
			;;
		"Apr")
			monthValue="04"
			;;
		"May")
			monthValue="05"
			;;
		"Jun")
			monthValue="06"
			;;
		"Jul")
			monthValue="07"
			;;
		"Aug")
			monthValue="08"
			;;
		"Sep")
			monthValue="09"
			;;
		"Oct")
			monthValue="10"
			;;
		"Nov")
			monthValue="11"
			;;
			"Dec")
				monthValue="12"
				;;
			*)
				return 1
				;;
		esac
	local UTCTIME="$yearValue.$monthValue.$dateValue-$timeValue"
	local SERVER_TIMESTAMP=$(date +%s --utc ${UTCTIME})
	if [ -n "${debug}" ];then
		local ROUTER_TIME=$(date +'%Y-%m-%d %H:%M:%S' -d @${SERVER_TIMESTAMP})
		echo_date "实际时间：${ROUTER_TIME}，来源：${src}"
	else
		echo ${SERVER_TIMESTAMP}
	fi
}

compare_time(){
	local TIMESTAMP_SOURCE=$1
	local SERVER_TIMESTAMP=$2
	local ROUTER_TIMESTAMP=$(date +%s)
	case "${SERVER_TIMESTAMP}" in
		''|*[!0-9]*) return 1 ;;
	esac
	if [ "${SERVER_TIMESTAMP}" -lt 1700000000 ];then
		return 1
	fi
	local TIME_DIFF=$((${SERVER_TIMESTAMP} - ${ROUTER_TIMESTAMP}))
	local TIME_DIFF=${TIME_DIFF#-}
	echo_date "实际时间：$(date +'%Y-%m-%d %H:%M:%S' -d @${SERVER_TIMESTAMP})，来源：${TIMESTAMP_SOURCE}"
	echo_date "路由时间：$(date +'%Y-%m-%d %H:%M:%S' -d @${ROUTER_TIMESTAMP})，来源：$(get_model_name)"
	if [ "${TIME_DIFF}" -ge "60" ];then
		echo_date "*路由器时间和实际时间相差${TIME_DIFF}秒，重新设置路由器时间为：$(date +'%Y-%m-%d %H:%M:%S' -d @${SERVER_TIMESTAMP})！"
		date -s "@${SERVER_TIMESTAMP}" >/dev/null 2>&1
		echo_date "路由器时间更新成功！"
	elif [ "${TIME_DIFF}" -eq "0" ];then
		echo_date "路由器时间和实际时间相同，继续！"
	else
		echo_date "路由器时间和实际时间相差${TIME_DIFF}秒，在允许误差范围60秒内！"
	fi
}

test_xray_conf(){
	#uset _test_ret
	local conf=$1
	local xray_asset_dir=""
	echo_date "测试xray配置文件..."
	if [ "$(get_runtime_proxy_mode)" = "7" ] && type fss_shunt_xray_asset_dir >/dev/null 2>&1; then
		xray_asset_dir="$(fss_shunt_xray_asset_dir 2>/dev/null || true)"
	fi
	if [ -n "${xray_asset_dir}" ]; then
		local test_ret=$(run env "xray.location.asset=${xray_asset_dir}" /koolshare/bin/xray run -config="${conf}" -test 2>&1)
	else
		local test_ret=$(run /koolshare/bin/xray run -config="${conf}" -test 2>&1)
	fi
	local ret_1=$(echo "$test_ret" | grep "Configuration OK.")
	local ret_2=$(echo "$test_ret" | grep "does not support fingerprint")
	#local ret_2=$(echo $test_ret | grep "Old version of XTLS does not support fingerprint")
	if [ -n "${ret_1}" ]; then
		# test OK
		_test_ret=${ret_1}
		return 0
	elif [ -n "${ret_2}" ];then
		# fingerprint should be deleted
		_test_ret=${ret_2}
		return 2
	else
		# test faild
		_test_ret=${test_ret}
		return 1
	fi
}

check_time(){
	# 因为vmess代理协议要求本地时间和服务器时间一致才能工作，所以检测下路由器时间是否设置正确
	# 时间检测优先从worldtimeapi.org获取，如果获取成功，能同时得到公网出口ipv4地址
	# 如果所有检测方式用光了还无法获取时间，说明可能是DNS无法获取到解析通造成的
	echo_date "检测路由器本地时间是否正确..."

	# debug use
	# get_time "www.weibo.com" debug
	# get_time "www.baidu.com" debug
	# get_time "www.qq.com" debug
	# get_time "www.taobao.com" debug
	# get_time "www.zhihu.com" debug
	# get_time "www.jd.com" debug
	# get_time "https://nist.time.gov/" debug
	
	local RET=$(run curl-fancyss -4s --connect-timeout 2 --max-time 2 "https://worldtimeapi.org/api/timezone/Asia/Shanghai")
	if [ -z "${RET}" ] && [ "$(date +%s 2>/dev/null || echo 0)" -lt 1700000000 ];then
		RET=$(run curl-fancyss -4sk --connect-timeout 2 --max-time 2 "https://worldtimeapi.org/api/timezone/Asia/Shanghai")
	fi
	if [ -n "${RET}" ];then
		if [ "${ss_basic_nochnipcheck}" != "1" ];then
			REMOTE_IP_OUT_SRC="worldtimeapi.org"
			REMOTE_IP_OUT=$(echo ${RET}|run jq -r '.client_ip')
		fi
		local TIMESTAMP_SOURCE="worldtimeapi.org"
		local SERVER_TIMESTAMP=$(echo ${RET}|run jq -r '.unixtime')
		if [ "${SERVER_TIMESTAMP}" == "null" ];then
			local SERVER_TIMESTAMP=""
		fi
		compare_time "worldtimeapi.org" ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="www.weibo.com"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="www.baidu.com"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="www.qq.com"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="www.taobao.com"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="www.jd.com"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		local TIMESTAMP_SOURCE="https://nist.time.gov/"
		local SERVER_TIMESTAMP=$(get_time ${TIMESTAMP_SOURCE})
		compare_time ${TIMESTAMP_SOURCE} ${SERVER_TIMESTAMP}
	fi

	if [ -z "${SERVER_TIMESTAMP}" ];then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+            经多种方法尝试，均无法从服务器获取当前实际时间!            +"
		echo_date "+                 这可能是路由器DNS不通造成的!                      +"
		echo_date "+                请尝试更正此问题后重新启动插件!                     +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		close_in_five flag
	fi
}

# 只选固件 WAN 对应的默认路由，避免通过 VPN 或局域网接口得到假阳性。
ipv4_probe_wan_iface() {
	fss_wan_default_ipv4_ifaces | head -n 1
}

# 收集可直连的 IPv4 DNS，避免 Fail-Closed 重启期间 127.0.0.1 或 router ipset 劫持导致域名解析失败。
ipv4_probe_dns_servers() {
	local unit units="0 1" dns_file="${IPV4_PROBE_RESOLV_FILE:-/tmp/resolv.dnsmasq}"
	if type fss_wan_unit_order >/dev/null 2>&1; then
		units="$(fss_wan_unit_order 2>/dev/null)"
		[ -n "${units}" ] || units="0 1"
	fi
	{
		for unit in ${units}; do
			nvram get "wan${unit}_dns" 2>/dev/null
		done
		nvram get wan_dns 2>/dev/null
		if [ -r "${dns_file}" ]; then
			awk -F '=' '/^[[:space:]]*server=/{print $2}' "${dns_file}" 2>/dev/null
		fi
		printf '%s\n%s\n' "223.5.5.5" "119.29.29.29"
	} | tr ' \t,' '\n\n\n' | awk -v fc="${FSS_FAIL_CLOSED_RESTART:-0}" '
		{
			if ($0 ~ /\//) next
			sub(/[#@].*$/, "", $0)
			n_oct = split($0, o, ".")
			if (n_oct != 4) next
			bad = 0
			for (i = 1; i <= 4; i++) {
				if (o[i] !~ /^[0-9]+$/ || o[i] + 0 > 255) { bad = 1; break }
			}
			if (bad) next
			if ($0 == "0.0.0.0" || o[1] + 0 == 127) next
			if (fc == "1" && ($0 == "8.8.8.8" || $0 == "8.8.4.4" || $0 == "1.1.1.1" || $0 == "9.9.9.9" || $0 == "9.9.9.10" || $0 == "9.9.9.11" || $0 == "149.112.112.112" || $0 == "149.112.112.11" || $0 == "149.112.112.10")) next
			if (!seen[$0]++) {
				print $0
				if (++cnt >= 4) exit
			}
		}
	'
}

ipv4_probe_resolve_host() {
	local host="$1" dns_ip="" ip=""
	[ -n "${host}" ] || return 1
	for dns_ip in $(ipv4_probe_dns_servers); do
		ip=$(run dnsclient -4 -q -p 53 -t 1 -i 1 "@${dns_ip}" "${host}" 2>/dev/null | head -n1)
		if printf '%s\n' "${ip}" | awk '
			{
				n_oct = split($0, o, ".")
				if (n_oct != 4) exit 1
				for (i = 1; i <= 4; i++) {
					if (o[i] !~ /^[0-9]+$/ || o[i] + 0 > 255) exit 1
				}
				if ($0 == "0.0.0.0" || o[1] + 0 == 127) exit 1
				exit 0
			}
		'; then
			printf '%s\n' "${ip}"
			return 0
		fi
	done
	return 1
}

check_internet4(){
	# 开启插件之前必须检查网络，如果网络不通，则插件不予开启
	# 考虑到本插件可能的国外环境用户，最后添加8.8.8.8的检测
	echo_date "➡️ ipv4网络连通性检测..."
	if [ -z "${PING4_RET}" ];then
		local PING4_SRC="223.5.5.5"
		local PING4_RET=$(ping -c 1 -w 1 ${PING4_SRC} 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
	fi
	if [ -z "${PING4_RET}" ];then
		local PING4_SRC="119.29.29.29"
		local PING4_RET=$(ping -c 1 -w 1 ${PING4_SRC} 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
	fi
	if [ -z "${PING4_RET}" ];then
		local PING4_SRC="114.114.114.114"
		local PING4_RET=$(ping -c 1 -w 1 ${PING4_SRC} 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
	fi
	if [ -z "${PING4_RET}" ];then
		local PING4_SRC="1.2.4.8"
		local PING4_RET=$(ping -c 1 -w 1 ${PING4_SRC} 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
	fi
	if [ -z "${PING4_RET}" ];then
		local PING4_SRC="8.8.8.8"
		local PING4_RET=$(ping -c 1 -w 1 ${PING4_SRC} 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
	fi
	if [ -n "${PING4_RET}" ];then
		echo_date "✅️ 检测到路由器可以正常访问ipv4公网，检测源：${PING4_SRC}，延迟：${PING4_RET} ms，继续！"
		return 0
	fi

	echo_date "IPv4 ping 检测均未收到回应，尝试 WAN 直连 HTTP 204 检测..."
	local wan_iface url host resolved_ip status rc
	wan_iface=$(ipv4_probe_wan_iface)
	if [ -n "${wan_iface}" ]; then
		for url in http://connectivitycheck.platform.hicloud.com/generate_204 http://connect.rom.miui.com/generate_204; do
			# -q 禁用 curlrc，保持 IPv4 直连，不跟随门户重定向。
			host="${url#http://}"
			host="${host%%/*}"
			resolved_ip=$(ipv4_probe_resolve_host "${host}") || resolved_ip=""
			rc=0
			if [ -n "${resolved_ip}" ]; then
				status=$(run curl-fancyss -q -4 -s --noproxy '*' --interface "if!${wan_iface}" \
					--resolve "${host}:80:${resolved_ip}" \
					--connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			else
				status=$(run curl-fancyss -q -4 -s --noproxy '*' --interface "if!${wan_iface}" \
					--connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			fi
			if [ "${rc}" = "0" ] && [ "${status}" = "204" ]; then
				echo_date "✅️ IPv4 HTTP 检测通过（${wan_iface}，${url}，HTTP 204），继续！"
				return 0
			fi
			echo_date "IPv4 HTTP 检测失败（${wan_iface}，${url}，curl=${rc}，HTTP=${status:-000}）。"
		done
	else
		echo_date "未找到 IPv4 WAN 默认路由，无法执行 HTTP 检测。"
	fi

	echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
	echo_date "+               检测到路由器无法正常访问ipv4公网！                     +"
	echo_date "+                 请配置好你的路由器网络后重试！                     +"
	echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
	close_in_five flag
}

ipv6_probe_wan_iface() {
	local v6_svc=""
	v6_svc="$(nvram get ipv6_service 2>/dev/null)"
	ip -6 route show default 2>/dev/null | awk -v v6_svc="${v6_svc}" '
		{
			dev = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "dev" && i + 1 <= NF) {
					dev = $(i + 1)
					break
				}
			}
			if (dev == "") next
			if (dev ~ /^(lo|br[0-9]*|dummy|ifb|imq|tun|wg|tap|tailscale)/) next
			if (dev ~ /^(gre|sit|ip6)/ && v6_svc != "6in4" && v6_svc != "6to4" && v6_svc != "6rd") next
			print dev
			exit
		}
	'
}

check_wan_ipv6_ready() {
	local v6_svc="" wan6_iface="" ipv6_addr="" unit=""
	v6_svc="$(nvram get ipv6_service 2>/dev/null)"
	if [ "${v6_svc}" = "disabled" ]; then
		INTERNET6=0
		return 1
	fi
	wan6_iface="$(ipv6_probe_wan_iface)"
	if [ -z "${wan6_iface}" ]; then
		INTERNET6=0
		return 1
	fi
	ipv6_addr="$({
		printf '%s\n' "${wan6_iface}"
		for unit in 0 1; do
			nvram get "wan${unit}_gw_ifname" 2>/dev/null
			nvram get "wan${unit}_pppoe_ifname" 2>/dev/null
			nvram get "wan${unit}_ifname" 2>/dev/null
		done
		nvram get usb_modem_act_dev 2>/dev/null
		if type fss_wan_default_ipv4_ifaces >/dev/null 2>&1; then
			fss_wan_default_ipv4_ifaces 2>/dev/null
		fi
		printf 'eth0\nppp0\nbr0\n'
		printf '__FSS_IP_ADDR__\n'
		ip addr 2>/dev/null
	} | awk -v v6_svc="${v6_svc}" '
		!in_addr {
			if ($0 == "__FSS_IP_ADDR__") { in_addr = 1; next }
			if (NF == 1 && $1 != "" && $1 !~ /^(lo|dummy|ifb|imq|tun|wg|tap|tailscale)/) {
				if ($1 ~ /^(gre|sit|ip6)/ && v6_svc != "6in4" && v6_svc != "6to4" && v6_svc != "6rd") next
				cand[$1] = 1
			}
			next
		}
		/^[0-9]+:[[:space:]]+/ {
			iface = $2
			sub(/@.*$/, "", iface)
			sub(/:$/, "", iface)
			cur = iface
			next
		}
		/^[A-Za-z0-9_.-]+:/ {
			iface = $1
			sub(/@.*$/, "", iface)
			sub(/:$/, "", iface)
			cur = iface
			next
		}
		cur != "" && (cur in cand) && $1 == "inet6" && $0 ~ /scope global/ {
			addr = $2
			sub(/\/.*$/, "", addr)
			if (addr != "" && addr !~ /^[fF][cCdD]/) {
				print addr
				exit
			}
		}
	')"
	if [ -z "${ipv6_addr}" ]; then
		INTERNET6=0
		return 1
	fi
	INTERNET6=1
	return 0
}

check_internet6(){
	# 开启插件之前检查IPv6连通性；ICMPv6 被运营商或防火墙屏蔽时回退至 IPv6 HTTP/HTTPS 探测
	# 考虑到本插件可能的国外环境用户，最后添加2001:de4::101和2001:4860:4860::8888的检测
	echo_date "➡️ ipv6网络连通性检测..."
	local PING6_SRC=""
	local PING6_RET=""
	for PING6_SRC in "2400:3200::1" "2402:4e00::" "2400:7fc0:849e:200::8" "2001:de4::101" "2001:4860:4860::8888"; do
		PING6_RET=$(ping -c 1 -w 1 "${PING6_SRC}" 2>/dev/null|tail -n1|awk -F '/' '{print $4}')
		if [ -n "${PING6_RET}" ]; then
			echo_date "✅️ 检测到路由器可以正常访问ipv6公网，检测源：${PING6_SRC}，延迟：${PING6_RET} ms，继续！"
			INTERNET6=1
			return 0
		fi
	done

	echo_date "IPv6 ping 检测均未收到回应，尝试 IPv6 HTTP/HTTPS 连通性检测..."
	local wan6_iface="" url="" status="" rc=0
	if type ipv6_probe_wan_iface >/dev/null 2>&1; then
		wan6_iface="$(ipv6_probe_wan_iface)"
	fi
	for url in http://connectivitycheck.platform.hicloud.com/generate_204 http://connect.rom.miui.com/generate_204; do
		rc=0
		if [ -n "${wan6_iface}" ]; then
			if type run >/dev/null 2>&1; then
				status=$(run curl-fancyss -q -6 -s --noproxy '*' --interface "if!${wan6_iface}" --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			else
				status=$(curl-fancyss -q -6 -s --noproxy '*' --interface "if!${wan6_iface}" --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			fi
		else
			if type run >/dev/null 2>&1; then
				status=$(run curl-fancyss -q -6 -s --noproxy '*' --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			else
				status=$(curl-fancyss -q -6 -s --noproxy '*' --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			fi
		fi
		if [ "${rc}" = "0" ] && [ "${status}" = "204" ]; then
			echo_date "✅️ IPv6 HTTP 检测通过（${wan6_iface:-default}，${url}，HTTP 204），继续！"
			INTERNET6=1
			return 0
		fi
	done

	for url in "https://[2400:3200::1]/" "https://[2606:4700:4700::1111]/" "https://[2001:4860:4860::8888]/"; do
		rc=0
		if [ -n "${wan6_iface}" ]; then
			if type run >/dev/null 2>&1; then
				status=$(run curl-fancyss -q -6 -s --noproxy '*' --interface "if!${wan6_iface}" --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			else
				status=$(curl-fancyss -q -6 -s --noproxy '*' --interface "if!${wan6_iface}" --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			fi
		else
			if type run >/dev/null 2>&1; then
				status=$(run curl-fancyss -q -6 -s --noproxy '*' --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			else
				status=$(curl-fancyss -q -6 -s --noproxy '*' --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' "${url}") || rc=$?
			fi
		fi
		case "${rc}:${status}" in
		0:[1-5][0-9][0-9])
			echo_date "✅️ IPv6 HTTPS 直连检测通过（${wan6_iface:-default}，${url}，HTTP ${status}），继续！"
			INTERNET6=1
			return 0
			;;
		esac
	done

	INTERNET6=0
	return 1
}
check_internet6_pre(){
	# ipv6预检查
	if [ "$(nvram get ipv6_service 2>/dev/null)" = "disabled" ];then
		INTERNET6=0
		return 1
	fi

	local unit="" ipv6_addr=""
	ipv6_addr="$({
		for unit in 0 1; do
			nvram get "wan${unit}_gw_ifname" 2>/dev/null
			nvram get "wan${unit}_pppoe_ifname" 2>/dev/null
			nvram get "wan${unit}_ifname" 2>/dev/null
		done
		nvram get usb_modem_act_dev 2>/dev/null
		if type fss_wan_default_ipv4_ifaces >/dev/null 2>&1; then
			fss_wan_default_ipv4_ifaces 2>/dev/null
		fi
		printf 'eth0\nppp0\nbr0\n'
		printf '__FSS_IP_ADDR__\n'
		ip addr 2>/dev/null
	} | awk '
		!in_addr {
			if ($0 == "__FSS_IP_ADDR__") { in_addr = 1; next }
			if (NF == 1 && $1 != "" && $1 !~ /^(lo|dummy|ifb|imq|gre|sit|ip6|tun|wg|tap)/) {
				cand[$1] = 1
			}
			next
		}
		/^[0-9]+:[[:space:]]+/ {
			iface = $2
			sub(/@.*$/, "", iface)
			sub(/:$/, "", iface)
			cur = iface
			next
		}
		/^[A-Za-z0-9_.-]+:/ {
			iface = $1
			sub(/@.*$/, "", iface)
			sub(/:$/, "", iface)
			cur = iface
			next
		}
		cur != "" && (cur in cand) && $1 == "inet6" && $0 ~ /scope global/ {
			addr = $2
			sub(/\/.*$/, "", addr)
			if (addr != "" && addr !~ /^[fF][cCdD]/) {
				print addr
				exit
			}
		}
	')"
	if [ -z "${ipv6_addr}" ];then
		INTERNET6=0
		return 1
	fi

	INTERNET6=1
	
}

check_internet(){
	# 预先检查先ipv6开关和ip地址，用于后面的DNS解析过滤
	check_internet6_pre
	
	if [ "${ss_basic_nonetcheck}" = "1" ];then
		# 用户关闭了连通性检测
		return 1
	fi
	
	check_internet4

	if [ "${INTERNET6}" = "1" ];then
		check_internet6
	fi
}

ipv6_proxy_enabled() {
	[ "${ss_basic_proxy_ipv6}" = "1" ]
}

get_ipv6_proxy_outbound_mode() {
	case "${ss_basic_proxy_ipv6_outbound}" in
	node|reject|direct)
		echo "${ss_basic_proxy_ipv6_outbound}"
		;;
	*)
		echo "follow"
		;;
	esac
}

get_ipv6_proxy_priority_mode() {
	case "${ss_basic_proxy_ipv6_priority}" in
	fallback)
		echo "fallback"
		;;
	*)
		echo "override"
		;;
	esac
}

ipv6_proxy_core_is_xray() {
	[ "${ss_basic_mode}" = "7" ] && return 0
	case "${ss_basic_type}" in
	0|3|4|5|8)
		return 0
		;;
	esac
	[ "${ss_basic_v2ray_use_json}" = "1" ] && return 0
	[ "${ss_basic_xray_use_json}" = "1" ] && return 0
	return 1
}

ipv6_proxy_resolve_node_id() {
	fss_require_shunt_lib >/dev/null 2>&1 || return 1
	fss_shunt_resolve_ipv6_node_id
}

ipv6_proxy_has_rule_policy() {
	[ "${ss_basic_mode:-}" = "7" ] || return 1
	fss_require_shunt_lib >/dev/null 2>&1 && fss_shunt_rule_ipv6_requested
}

ipv6_rule_policy_requires_restart() {
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && ipv6_proxy_has_rule_policy; then
		return 0
	fi
	pidof fss-dns-filter >/dev/null 2>&1 ||
		grep -Eq '"ruleTag"[[:space:]]*:[[:space:]]*"fss_.*_(domain|ip)_v6"' "${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}" 2>/dev/null
}

ipv6_proxy_runtime_mode() {
	if [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] && [ -n "${FSS_IPV6_RUNTIME_MODE:-}" ]; then
		echo "${FSS_IPV6_RUNTIME_MODE}"
		return 0
	fi
	if ! ipv6_proxy_enabled; then
		echo "off"
		return 0
	fi
	if [ -n "${FSS_IPV6_RUNTIME_MODE:-}" ]; then
		echo "${FSS_IPV6_RUNTIME_MODE}"
		return 0
	fi
	local outbound="$(get_ipv6_proxy_outbound_mode)"
	case "${outbound}" in
	follow)
		if type ipv6_proxy_has_rule_policy >/dev/null 2>&1 && ipv6_proxy_has_rule_policy; then
			echo "tproxy_v6"
		else
			echo "tproxy"
		fi
		;;
	reject|direct)
		if [ "${ss_basic_mode}" = "7" ]; then
			echo "tproxy_v6"
		elif [ "${outbound}" = "reject" ]; then
			echo "reject_fw"
		else
			echo "direct_bypass"
		fi
		;;
	node)
		if ipv6_proxy_core_is_xray; then
			local target_id=""
			target_id="$(ipv6_proxy_resolve_node_id 2>/dev/null)" || target_id=""
			if [ -n "${target_id}" ]; then
				if [ "${ss_basic_mode}" != "7" ] && [ "${target_id}" = "${ssconf_basic_node}" ]; then
					echo "tproxy"
				else
					echo "tproxy_v6"
				fi
			elif type ipv6_proxy_has_rule_policy >/dev/null 2>&1 && ipv6_proxy_has_rule_policy; then
				echo "tproxy_v6"
			else
				echo "reject_fw"
			fi
		else
			echo "reject_fw"
		fi
		;;
	*)
		echo "tproxy"
		;;
	esac
}

ipv6_proxy_uses_tproxy() {
	local mode="$(ipv6_proxy_runtime_mode)"
	[ "${mode}" = "tproxy" ] || [ "${mode}" = "tproxy_v6" ]
}

ipv6_proxy_uses_dedicated_port() {
	[ "$(ipv6_proxy_runtime_mode)" = "tproxy_v6" ]
}

ipv6_proxy_uses_reject_fw() {
	[ "$(ipv6_proxy_runtime_mode)" = "reject_fw" ]
}

ipv6_proxy_uses_direct_bypass() {
	[ "$(ipv6_proxy_runtime_mode)" = "direct_bypass" ]
}

ipv6_proxy_allows_proxy_aaaa() {
	local mode="$(ipv6_proxy_runtime_mode)"
	[ "${mode}" = "tproxy" ] || [ "${mode}" = "tproxy_v6" ] || [ "${mode}" = "direct_bypass" ]
}

ipv6_proxy_supported() {
	case "${ss_basic_type}" in
	0|1|3|4|5|6|7|8|9)
		return 0
		;;
	esac

	[ "${ss_basic_v2ray_use_json}" = "1" ] && return 0
	[ "${ss_basic_xray_use_json}" = "1" ] && return 0

	return 1
}

fallback_ipv6_precheck() {
	FSS_IPV6_WAIT_STATE="ready"
	FSS_IPV6_WAIT_REASON=""
	if [ "$(get_ipv6_proxy_outbound_mode)" = "follow" ] &&
		! { type ipv6_proxy_has_rule_policy >/dev/null 2>&1 && ipv6_proxy_has_rule_policy; }; then
		disable_ipv6_proxy_runtime
		FSS_IPV6_RUNTIME_MODE="off"
		FSS_IPV6_WANT_MODE="off"
		return
	fi
	if ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
		echo_date "IPv6 防泄漏拦截不可用，中止启动并保留出口配置。"
		return 1
	fi
	FSS_IPV6_RUNTIME_MODE="reject_fw"
	FSS_IPV6_WANT_MODE="reject_fw"
	echo_date "本次使用 IPv6 防火墙拦截，下次启动重新检查出口。"
}

fallback_ipv6_transient_wait() {
	local reason="${1:-wan_not_ready}"
	local want_mode="${2:-}"
	if ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
		echo_date "错误：IPv6 防泄漏拦截不可用（缺少 ip6tables filter 表），中止启动并保留现有配置。"
		return 1
	fi
	FSS_IPV6_RUNTIME_MODE="reject_fw"
	FSS_IPV6_WAIT_STATE="waiting"
	FSS_IPV6_WAIT_REASON="${reason}"
	FSS_IPV6_WANT_MODE="${want_mode}"
	echo_date "⏳ WAN IPv6 暂未就绪（原因：${reason}），保留【IPv6透明代理】持久开关，本次临时启用 IPv6 防泄漏保护并等待恢复。"
	return 0
}

ipv6_runtime_config_version() {
	local cfg_ipv6="${ss_basic_proxy_ipv6:-0}" config_ts=""
	local node_ref="${ss_basic_proxy_ipv6_node:-}" resolved=""
	# dbus export ss 不包含 Schema 2 的 fss_node_config_ts。所有入口使用同一读取方式。
	config_ts="$(fss_get_node_config_ts)" || return 1
	# Resolve the identity on both sides of the comparison, including fresh NAT/ACL processes.
	if [ "${ss_basic_proxy_ipv6_outbound:-follow}" = "node" ]; then
		if resolved="$(ipv6_proxy_resolve_node_id 2>/dev/null)" && [ -n "${resolved}" ]; then
			node_ref="${resolved}"
		else
			# An unavailable identity is never equivalent to a previously resolved ID.
			node_ref="unresolved:${node_ref}"
		fi
	fi
	[ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] && cfg_ipv6="1"
	printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
		"${ss_basic_enable:-0}" \
		"${ss_basic_mode:-}" \
		"${ssconf_basic_node:-}" \
		"${cfg_ipv6}" \
		"${ss_basic_proxy_ipv6_outbound:-follow}" \
		"${node_ref}" \
		"${ss_basic_proxy_ipv6_priority:-override}" \
		"${ss_basic_shunt_rule_ts:-}" \
		"${config_ts}"
}

preflight_ipv6_runtime_state() {
	# Exercise the same directory and rename operation without replacing live state.
	local file="${FSS_IPV6_RUNTIME_STATE_FILE:-/var/run/fss_ipv6_runtime.state}"
	local probe="${file}.probe.$$" dir=""
	[ ! -e "${file}" ] || [ -f "${file}" ] || return 1
	dir="$(dirname "${file}")" || return 1
	[ -d "${dir}" ] || mkdir -p "${dir}" || return 1
	if ! (umask 077; set -C; printf '%s\n' "$$" > "${probe}") ||
		! mv -f "${probe}" "${probe}.new"; then
		rm -f "${probe}" "${probe}.new" >/dev/null 2>&1
		return 1
	fi
	rm -f "${probe}.new"
}

write_ipv6_runtime_state() {
	local state_file="${FSS_IPV6_RUNTIME_STATE_FILE:-/var/run/fss_ipv6_runtime.state}"
	local state_dir="" tmp_file="" rt_mode="" wait_state="" wait_reason="" want_mode="" cfg_ver="" now_ts="" gen=""
	[ ! -d "${state_file}" ] || return 1
	state_dir="$(dirname "${state_file}")"
	[ -d "${state_dir}" ] || mkdir -p "${state_dir}" >/dev/null 2>&1 || return 1
	rt_mode="$(ipv6_proxy_runtime_mode)" || return 1
	wait_state="${FSS_IPV6_WAIT_STATE:-ready}"
	[ "${wait_state}" = "waiting" ] || wait_state="ready"
	wait_reason="${FSS_IPV6_WAIT_REASON:-}"
	[ "${wait_state}" = "waiting" ] || wait_reason=""
	want_mode="${FSS_IPV6_WANT_MODE:-${rt_mode}}"
	cfg_ver="$(ipv6_runtime_config_version)" || return 1
	now_ts="$(date +%s 2>/dev/null || echo 0)"
	gen="${now_ts}.$$"
	# A retry that lost connectivity again still belongs to the same bounded watcher.
	if [ "${wait_state}" = "waiting" ] && [ -n "${FSS_IPV6_RETRY_GENERATION:-}" ] &&
		[ "${cfg_ver}" = "${FSS_IPV6_RETRY_CONFIG_VER:-}" ]; then
		gen="${FSS_IPV6_RETRY_GENERATION}"
	fi
	tmp_file="${state_file}.tmp.$$"
	{
		printf '%s\n' "RUNTIME_MODE=${rt_mode}" "WAIT_STATE=${wait_state}" \
			"WAIT_REASON=${wait_reason}" "WANT_MODE=${want_mode}" \
			"SHUNT_INGRESS=${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-0}" \
			"NODE_IPV4_ONLY=${ss_basic_node_ipv4_only:-0}" \
			"CONFIG_VER=${cfg_ver}" "GENERATION=${gen}" "UPDATED_AT=${now_ts}"
	} > "${tmp_file}" 2>/dev/null && mv -f "${tmp_file}" "${state_file}" 2>/dev/null || {
		rm -f "${tmp_file}" >/dev/null 2>&1 || true
		return 1
	}
	FSS_IPV6_RUNTIME_GENERATION="${gen}"
	FSS_IPV6_RUNTIME_CONFIG_VER="${cfg_ver}"
}

publish_ipv6_runtime_state() {
	if ! write_ipv6_runtime_state; then
		# Only an active retry that still enforces the same rejection can reuse its state.
		if [ "${FSS_IPV6_WAIT_STATE:-ready}" != waiting ] ||
			[ "${FSS_IPV6_IN_RECOVER_WATCHER:-0}" != 1 ] ||
			[ -z "${FSS_IPV6_RETRY_GENERATION:-}" ] || ! read_ipv6_runtime_state ||
			[ "${FSS_IPV6_STATE_WAIT_STATE}" != waiting ] ||
			[ "${FSS_IPV6_STATE_GENERATION}" != "${FSS_IPV6_RETRY_GENERATION}" ] ||
			[ "${FSS_IPV6_STATE_CONFIG_VER}" != "${FSS_IPV6_RETRY_CONFIG_VER:-}" ]; then
			clear_ipv6_runtime_state
		fi
		echo_date "错误：无法保存 IPv6 运行状态，保留已安装的防火墙规则。"
		return 1
	fi
	if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
		schedule_ipv6_delayed_recovery
	else
		stop_ipv6_delayed_recovery
	fi
}

read_ipv6_runtime_state() {
	local state_file="${FSS_IPV6_RUNTIME_STATE_FILE:-/var/run/fss_ipv6_runtime.state}"
	local key="" val=""
	FSS_IPV6_STATE_RUNTIME_MODE=""
	FSS_IPV6_STATE_WAIT_STATE=""
	FSS_IPV6_STATE_WAIT_REASON=""
	FSS_IPV6_STATE_WANT_MODE=""
	FSS_IPV6_STATE_SHUNT_INGRESS=""
	FSS_IPV6_STATE_NODE_IPV4_ONLY="0"
	FSS_IPV6_STATE_CONFIG_VER=""
	FSS_IPV6_STATE_GENERATION=""
	FSS_IPV6_STATE_UPDATED_AT=""
	[ -f "${state_file}" ] && [ -r "${state_file}" ] || return 1
	while IFS='=' read -r key val; do
		case "${key}" in
		RUNTIME_MODE) FSS_IPV6_STATE_RUNTIME_MODE="${val}" ;;
		WAIT_STATE) FSS_IPV6_STATE_WAIT_STATE="${val}" ;;
		WAIT_REASON) FSS_IPV6_STATE_WAIT_REASON="${val}" ;;
		WANT_MODE) FSS_IPV6_STATE_WANT_MODE="${val}" ;;
		SHUNT_INGRESS) FSS_IPV6_STATE_SHUNT_INGRESS="${val}" ;;
		NODE_IPV4_ONLY) FSS_IPV6_STATE_NODE_IPV4_ONLY="${val}" ;;
		CONFIG_VER) FSS_IPV6_STATE_CONFIG_VER="${val}" ;;
		GENERATION) FSS_IPV6_STATE_GENERATION="${val}" ;;
		UPDATED_AT) FSS_IPV6_STATE_UPDATED_AT="${val}" ;;
		esac
	done < "${state_file}"
	case "${FSS_IPV6_STATE_RUNTIME_MODE}" in
	off|tproxy|tproxy_v6|reject_fw|direct_bypass) return 0 ;;
	*) return 1 ;;
	esac
}

clear_ipv6_runtime_state() {
	local state_file="${FSS_IPV6_RUNTIME_STATE_FILE:-/var/run/fss_ipv6_runtime.state}"
	rm -f "${state_file}" "${state_file}".tmp.* >/dev/null 2>&1 || true
}

stop_ipv6_delayed_recovery() {
	local pid_file="${FSS_IPV6_RECOVER_PID_FILE:-/var/run/fss_ipv6_recover.pid}"
	local pid=""
	if [ -r "${pid_file}" ]; then
		read -r pid < "${pid_file}" 2>/dev/null || pid=""
		case "${pid}" in
		''|*[!0-9]*) pid="" ;;
		esac
		if [ -n "${pid}" ] && [ "${pid}" != "$$" ] && [ "${pid}" != "${FSS_IPV6_RECOVER_WATCHER_PID:-}" ] && kill -0 "${pid}" >/dev/null 2>&1; then
			kill "${pid}" >/dev/null 2>&1 || true
		fi
	fi
	if [ -z "${FSS_IPV6_RECOVER_WATCHER_PID:-}" ] || [ "${pid}" != "${FSS_IPV6_RECOVER_WATCHER_PID:-}" ]; then
		rm -f "${pid_file}" >/dev/null 2>&1 || true
	fi
}

schedule_ipv6_delayed_recovery() {
	[ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ] || return 0
	[ "${FSS_IPV6_IN_RECOVER_WATCHER:-0}" = "1" ] && return 0
	local pid_file="${FSS_IPV6_RECOVER_PID_FILE:-/var/run/fss_ipv6_recover.pid}"
	local pid_dir=""
	local delays="${FSS_IPV6_RECOVER_DELAYS:-5 10 15 30 30 60}"
	local recover_cmd="${FSS_IPV6_RECOVER_CMD:-/koolshare/ss/ssconfig.sh}"
	local expected_gen="${FSS_IPV6_RUNTIME_GENERATION:-}"
	local expected_ver="${FSS_IPV6_RUNTIME_CONFIG_VER:-}"
	[ -n "${expected_ver}" ] || expected_ver="$(ipv6_runtime_config_version)" || return 1
	local bg_pid=""
	pid_dir="$(dirname "${pid_file}")"
	[ -d "${pid_dir}" ] || mkdir -p "${pid_dir}" >/dev/null 2>&1 || true
	stop_ipv6_delayed_recovery
	sh -c '
		pid_file="$1"
		delays="$2"
		recover_cmd="$3"
		expected_gen="$4"
		expected_ver="$5"
		sleep_pid=""
		trap '\''[ -n "${sleep_pid:-}" ] && kill "${sleep_pid}" >/dev/null 2>&1; exit 0'\'' TERM INT
		for delay in ${delays}; do
			sleep "${delay}" &
			sleep_pid=$!
			wait "${sleep_pid}" || exit 0
			sleep_pid=""
			rc=0
			FSS_IPV6_IN_RECOVER_WATCHER=1 FSS_IPV6_RECOVER_WATCHER_PID="$$" \
				sh "${recover_cmd}" recover_ipv6 "${expected_gen}" "${expected_ver}" >/dev/null 2>&1 || rc=$?
			if [ "${rc}" = "0" ] || [ "${rc}" = "2" ]; then
				break
			fi
		done
		cur_pid=""
		[ -r "${pid_file}" ] && read -r cur_pid < "${pid_file}" 2>/dev/null || cur_pid=""
		if [ "${cur_pid}" = "$$" ]; then
			rm -f "${pid_file}" >/dev/null 2>&1 || true
		fi
	' _ "${pid_file}" "${delays}" "${recover_cmd}" "${expected_gen}" "${expected_ver}" </dev/null >/dev/null 2>&1 1000>&- &
	bg_pid=$!
	printf '%s\n' "${bg_pid}" > "${pid_file}" 2>/dev/null || true
	if ! kill -0 "${bg_pid}" >/dev/null 2>&1; then
		local _chk_pid=""
		[ -r "${pid_file}" ] && read -r _chk_pid < "${pid_file}" 2>/dev/null || _chk_pid=""
		[ "${_chk_pid}" = "${bg_pid}" ] && rm -f "${pid_file}" >/dev/null 2>&1 || true
	fi
}

check_ipv6_proxy_prerequisites() {
	FSS_IPV6_RUNTIME_MODE=""
	FSS_IPV6_WAIT_STATE="ready"
	FSS_IPV6_WAIT_REASON=""
	FSS_IPV6_WANT_MODE=""
	FSS_IPV6_EXIT_SERVER_ADDR=""
	ipv6_proxy_enabled || {
		FSS_IPV6_RUNTIME_MODE="off"
		FSS_IPV6_WANT_MODE="off"
		return 0
	}
	echo_date "➡️ IPv6透明代理预检查..."
	local outbound="$(get_ipv6_proxy_outbound_mode)"
	local priority="$(get_ipv6_proxy_priority_mode)"

	if [ "$(nvram get ipv6_service)" = "disabled" ];then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+ 检测到路由器系统未开启IPv6，请先到【高级设置】-【IPv6】完成配置！ +"
		echo_date "+ 页面路径：/Advanced_IPv6_Content.asp                          +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fallback_ipv6_precheck
		return
	fi

	if [ "${outbound}" = "node" ]; then
		if ! ipv6_proxy_core_is_xray; then
			echo_date "⚠️当前主节点核心不支持独立IPv6出口节点转发，已自动回退为【拦截并回退IPv4（reject）】以防止IPv6泄漏。"
			FSS_IPV6_RUNTIME_MODE="reject_fw"
		else
			local ipv6_target=""
			ipv6_target="$(ipv6_proxy_resolve_node_id 2>/dev/null)" || ipv6_target=""
			if [ -z "${ipv6_target}" ] && ipv6_proxy_has_rule_policy; then
				echo_date "⚠️全局 IPv6 出口不可用，已配置单独出口的分流规则继续生效，其余 IPv6 出口按拦截处理。"
				FSS_IPV6_RUNTIME_MODE="tproxy_v6"
			elif [ -z "${ipv6_target}" ]; then
				echo_date "⚠️指定的IPv6出口节点[${ss_basic_proxy_ipv6_node:-空}]不存在或不支持Xray，已自动回退为【拦截并回退IPv4（reject）】以防止IPv6泄漏。"
				FSS_IPV6_RUNTIME_MODE="reject_fw"
			elif [ "${ss_basic_mode}" != "7" ] && [ "${ipv6_target}" = "${ssconf_basic_node}" ]; then
				echo_date "ℹ️指定的IPv6出口节点[#${ipv6_target}]与当前主节点一致，直接复用主节点透明代理通道。"
				FSS_IPV6_RUNTIME_MODE="tproxy"
			else
				ss_basic_proxy_ipv6_node="${ipv6_target}"
				FSS_IPV6_RUNTIME_MODE="tproxy_v6"
			fi
		fi
	fi

	local rt_mode="$(ipv6_proxy_runtime_mode)"
	FSS_IPV6_WANT_MODE="${rt_mode}"

	if [ "${rt_mode}" = "direct_bypass" ]; then
		FSS_IPV6_RUNTIME_MODE="direct_bypass"
		echo_date "✅️ IPv6出口策略为【直连（direct）】，不劫持IPv6流量并保留AAAA解析。"
		return 0
	fi

	if [ "${rt_mode}" = "reject_fw" ]; then
		if ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
			echo_date "错误：当前系统不支持ip6tables filter表，无法启用IPv6防泄漏拦截！"
			return 1
		fi
		FSS_IPV6_RUNTIME_MODE="reject_fw"
		echo_date "✅️ IPv6防泄漏拦截模式（reject）预检查通过，将拦截命中代理链的IPv6流量以快速回退IPv4！"
		return 0
	fi

	if ! ipv6_proxy_supported; then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+ 当前节点类型暂不支持IPv6透明代理，本次将自动回退到IPv4模式！ +"
		echo_date "+ 并强制开启代理域名IPv6过滤，避免代理域名解析到IPv6后直连。 +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fallback_ipv6_precheck
		return
	fi

	if [ ! -f "${FSS_IP6T_REDIRECT_SO:-/usr/lib/xtables/libip6t_REDIRECT.so}" ];then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+ 当前固件iptables缺少libip6t_REDIRECT扩展，无法启用ipv6代理！ +"
		echo_date "+           请尝试将固件升级到最新版本后再启用此功能！         +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fallback_ipv6_precheck
		return
	fi

	if ! ip6tables -t nat -L PREROUTING >/dev/null 2>&1; then
		echo_date "错误：当前系统不支持ip6tables nat表，无法开启IPv6透明代理！"
		fallback_ipv6_precheck
		return
	fi
	if ! ip6tables -t mangle -L PREROUTING >/dev/null 2>&1; then
		echo_date "错误：当前系统不支持ip6tables mangle表，无法开启IPv6透明代理！"
		fallback_ipv6_precheck
		return
	fi
	if ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
		echo_date "错误：当前系统不支持ip6tables filter表，无法开启IPv6透明代理！"
		fallback_ipv6_precheck
		return
	fi

	if type check_wan_ipv6_ready >/dev/null 2>&1; then
		check_wan_ipv6_ready
	else
		check_internet6_pre
	fi
	if [ "${INTERNET6}" != "1" ];then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+ 检测到路由器 WAN 尚未获取可用 IPv6 地址或默认路由，进入临时保护等待！ +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fallback_ipv6_transient_wait "wan_not_ready" "${rt_mode}"
		return
	fi

	check_internet6
	if [ "${INTERNET6}" != "1" ];then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+ 检测到路由器当前暂时无法访问 IPv6 公网，进入临时保护等待恢复！ +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fallback_ipv6_transient_wait "probe_failed" "${rt_mode}"
		return
	fi

	if [ "${rt_mode}" = "tproxy_v6" ]; then
		echo_date "✅️ IPv6透明代理预检查通过（独立出口模式：${outbound}，优先级：${priority}，端口：3334），继续！"
	else
		echo_date "✅️ IPv6透明代理预检查通过，继续！"
	fi
}

sync_dns_ipv6_policy() {
	set_default "ss_basic_dns_plan" "1"
	set_default "ss_basic_chng_ipv6_drop_proxy" "1"
	if [ "${ss_basic_dns_plan}" = "1" ];then
		if ipv6_proxy_allows_proxy_aaaa; then
			return 0
		fi
		if [ "${ss_basic_chng_ipv6_drop_proxy}" != "1" ];then
			if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
				echo_date "ℹ️WAN IPv6 延迟等待中（原因：${FSS_IPV6_WAIT_REASON:-wan_not_ready}），本次运行临时启用 chinadns-ng【过滤代理】AAAA（不改写持久化配置）。"
				ss_basic_chng_ipv6_drop_proxy="1"
				return 0
			fi
			if ipv6_proxy_uses_reject_fw; then
				echo_date "ℹ️检测到当前IPv6出口策略为【拦截并回退IPv4（reject）】，自动启用chinadns-ng【过滤代理】AAAA。"
			else
				echo_date "⚠️检测到当前使用chinadns-ng且未开启IPv6代理，但【过滤代理】未勾选。"
				echo_date "🔁为避免代理域名解析到IPv6地址后直连访问，本次自动启用【过滤代理】。"
			fi
			ss_basic_chng_ipv6_drop_proxy="1"
			dbus set ss_basic_chng_ipv6_drop_proxy="1"
		fi
		return 0
	fi

	if [ "${ss_basic_dns_plan}" = "2" ];then
		if ipv6_proxy_allows_proxy_aaaa; then
			echo_date "ℹ️检测到当前使用smartdns且已开启IPv6代理，SmartDNS将保留代理域名的AAAA解析。"
		elif [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
			echo_date "ℹ️WAN IPv6 延迟等待中（原因：${FSS_IPV6_WAIT_REASON:-wan_not_ready}），SmartDNS 将临时抑制代理域名 AAAA 解析，就绪后自动恢复。"
		elif ipv6_proxy_uses_reject_fw; then
			echo_date "ℹ️检测到当前使用smartdns且IPv6出口策略为【拦截并回退IPv4（reject）】，SmartDNS将同步抑制代理域名的AAAA解析。"
		else
			echo_date "ℹ️检测到当前使用smartdns且未开启IPv6代理，SmartDNS将按当前代理模式动态抑制需要代理域名的AAAA解析。"
		fi
	fi
}

detect_chn_public_ip_url(){
	local url="$1" timeout="${2:-5}" wan_iface="${3:-}"
	local port="80" host="" resolved_ip="" out="" ip=""
	case "${url}" in
	https://*)
		port="443"
		host="${url#https://}"
		;;
	http://*)
		port="80"
		host="${url#http://}"
		;;
	*)
		host="${url}"
		;;
	esac
	host="${host%%/*}"
	host="${host%%:*}"

	if type ipv4_probe_resolve_host >/dev/null 2>&1; then
		resolved_ip="$(ipv4_probe_resolve_host "${host}" 2>/dev/null)" || resolved_ip=""
	fi

	if [ -n "${wan_iface}" ] && [ -n "${resolved_ip}" ]; then
		out="$(run curl-fancyss -q -4 -s -k --noproxy '*' --interface "if!${wan_iface}" \
			--resolve "${host}:${port}:${resolved_ip}" \
			--connect-timeout 2 -m "${timeout}" "${url}" 2>&1)"
	elif [ -n "${resolved_ip}" ]; then
		out="$(run curl-fancyss -q -4 -s -k --noproxy '*' \
			--resolve "${host}:${port}:${resolved_ip}" \
			--connect-timeout 2 -m "${timeout}" "${url}" 2>&1)"
	elif [ -n "${wan_iface}" ]; then
		out="$(run curl-fancyss -q -4 -s -k --noproxy '*' --interface "if!${wan_iface}" \
			--connect-timeout 2 -m "${timeout}" "${url}" 2>&1)"
	else
		out="$(run curl-fancyss -q -4 -s -k --noproxy '*' \
			--connect-timeout 2 -m "${timeout}" "${url}" 2>&1)"
	fi

	ip="$(printf '%s\n' "${out}" | grep -v "Terminated" | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1)"
	if type fss_is_valid_wan_ipv4 >/dev/null 2>&1; then
		fss_is_valid_wan_ipv4 "${ip}" && printf '%s\n' "${ip}"
	elif type __valid_ip >/dev/null 2>&1; then
		ip="$(__valid_ip "${ip}")"
		[ -n "${ip}" ] && [ "${ip}" != "0.0.0.0" ] && printf '%s\n' "${ip}"
	elif [ -n "${ip}" ] && [ "${ip}" != "0.0.0.0" ]; then
		printf '%s\n' "${ip}"
	fi
}

check_chn_public_ip(){
	echo_date "检测[公网出口IPV4地址]和[路由器WAN口IPV4地址]..."
	local realip_pair="" wan_iface="" probe_url="" wan_pair=""
	local ROUTER_IP_WAN="${ROUTER_IP_WAN:-}" ROUTER_IP_WAN_SRC=""

	# 5.1 检测路由器公网出口IPV4地址
	if ! fss_is_valid_wan_ipv4 "${REMOTE_IP_OUT}"; then
		REMOTE_IP_OUT=""
		realip_pair="$(fss_get_active_wan_realip_with_src)" && {
			REMOTE_IP_OUT="${realip_pair%%|*}"
			REMOTE_IP_OUT_SRC="${realip_pair#*|}"
		}
	fi

	if [ -z "${REMOTE_IP_OUT}" ];then
		if type ipv4_probe_wan_iface >/dev/null 2>&1; then
			wan_iface="$(ipv4_probe_wan_iface 2>/dev/null)" || wan_iface=""
		fi
		for probe_url in https://ip.clang.cn http://whatismyip.akamai.com http://ip.ddnsto.com http://api.myip.com; do
			if [ -z "${REMOTE_IP_OUT_SRC}" ] || [ "${REMOTE_IP_OUT_SRC#nvram:}" != "${REMOTE_IP_OUT_SRC}" ]; then
				echo_date "↪ 本地未获取到公网出口IPV4，尝试在线检测：${probe_url}"
			else
				echo_date "↪ 切换在线检测源：${probe_url}"
			fi
			REMOTE_IP_OUT_SRC="${probe_url}"
			REMOTE_IP_OUT="$(detect_chn_public_ip_url "${probe_url}" 5 "${wan_iface}")"
			[ -n "${REMOTE_IP_OUT}" ] && break
		done
	fi

	if [ -z "${REMOTE_IP_OUT}" ];then
		if [ "${FSS_FAIL_CLOSED_RESTART:-0}" = "1" ];then
			echo_date "⚠️ Fail-Closed 重启期间无法获取国内公网出口IPV4，跳过本次归属检查并继续重启以避免锁定。"
			return 0
		fi
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+            经多种方法尝试，均无法检测到本机国内出口IP!               +"
		echo_date "+                 这可能是路由器DNS不通造成的!                      +"
		echo_date "+                请尝试更正此问题后重新启动插件！                    +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		close_in_five flag
	fi

	# 5.2 检测路由器WAN口IPV4地址
	if [ -z "${ROUTER_IP_WAN}" ] || [ "${ROUTER_IP_WAN}" = "0.0.0.0" ];then
		if type fss_get_active_wan_ipaddr_with_src >/dev/null 2>&1; then
			wan_pair="$(fss_get_active_wan_ipaddr_with_src 2>/dev/null)" || wan_pair=""
			if [ -n "${wan_pair}" ]; then
				ROUTER_IP_WAN="${wan_pair%%|*}"
				ROUTER_IP_WAN_SRC="${wan_pair#*|}"
			fi
		else
			ROUTER_IP_WAN="$(nvram get wan0_ipaddr 2>/dev/null)"
			ROUTER_IP_WAN_SRC="nvram get wan0_ipaddr"
			if [ -z "${ROUTER_IP_WAN}" ] || [ "${ROUTER_IP_WAN}" = "0.0.0.0" ]; then
				ROUTER_IP_WAN="$(nvram get wan1_ipaddr 2>/dev/null)"
				ROUTER_IP_WAN_SRC="nvram get wan1_ipaddr"
			fi
			[ "${ROUTER_IP_WAN}" = "0.0.0.0" ] && ROUTER_IP_WAN=""
		fi
	fi

	if [ -z "${ROUTER_IP_WAN}" ];then
		if [ "${FSS_FAIL_CLOSED_RESTART:-0}" = "1" ];then
			echo_date "⚠️ Fail-Closed 重启期间无法获取路由器WAN口IPV4，跳过本次归属检查并继续重启。"
			return 0
		fi
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+             经多种方法尝试，均无法检测到本机WAN口IP!                +"
		echo_date "+                请尝试更正此问题后重新启动插件!                     +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		close_in_five flag
	fi
	
	# 5.3 判断
	local ISCHN_OUT=$(awk -F'[./]' -v ip=${REMOTE_IP_OUT} '{for (i=1;i<=int($NF/8);i++){a=a$i"."} if (index(ip, a)==1){split( ip, A, ".");b=int($NF/8);if (A[b+1]<($(NF+b-4)+2^(8-$NF%8))&&A[b+1]>=$(NF+b-4)) print ip,"belongs to",$0} a=""}' /koolshare/ss/rules/chnroute.txt)
	if [ -n "${ISCHN_OUT}" ];then
		# 大陆地址
		echo_date "公网出口IPV4地址：${REMOTE_IP_OUT}，属地：大陆，来源：${REMOTE_IP_OUT_SRC}"
	else
		# 海外地址
		# 为日志输出标准，此处属地海外表示的是：中国外且包含港澳台地址，后同，并没有任何分裂国家的表达意思。
		echo_date "公网出口IPV4地址：${REMOTE_IP_OUT}，属地：海外，来源：${REMOTE_IP_OUT_SRC}"
	fi

	if [ "${ROUTER_IP_WAN}" == "${REMOTE_IP_OUT}" ];then
		if [ -z "${ISCHN_OUT}" ];then
			echo_date "路由WAN IPV4地址：${ROUTER_IP_WAN}，和公网出口地址相同，为海外公网IPV4地址！"
			if [ "${ss_basic_mode}" != "6" ];then
				echo_date "检测到路由器公网出口IPV4地址为海外地址，可能是以下情况："
				echo_date "-------------------------------"
				echo_date "1. 检测到路由器使用环境在海外，如果确实是这种情况，建议使用回国代理 + 回国模式"
				echo_date "2. 可能你身在大陆，但是chnroute.txt没有收录你的公网出口IPV4地址，你可以自行将该IPV4地址加入到IP/CIDR黑名单"
				echo_date "-------------------------------"
			fi
		else
			echo_date "路由WAN IPV4地址：${ROUTER_IP_WAN}，和公网出口地址相同，为大陆公网IPV4地址！"
		fi
	else
		echo_date "路由WAN IPV4地址：${ROUTER_IP_WAN}，和公网出口地址不同，为私网（局域网）IPV4地址"
		if [ -z "${ISCHN_OUT}" ];then
			if [ "${ss_basic_mode}" != "6" ];then
				echo_date "检测到路由器公网出口IPV4地址为海外地址，可能是以下情况："
				echo_date "-------------------------------"
				echo_date "1. 可能你身在大陆，但是你的网络经过了多层代理，请检查是否有上游路由器开启了代理，特别是全局代理"
				echo_date "2. 可能你身在海外，如果是这种情况，建议使用回国代理 + 回国模式"
				echo_date "3. 可能你身在大陆，但是chnroute.txt没有收录你的公网出口IPV4地址，你可以自行将该IPV4地址加入到IP/CIDR黑名单"
				echo_date "-------------------------------"
			fi
		fi
	fi
}

init_protocol_config_paths() {
	if [ "${ss_basic_type}" == "0" ];then
		SS_CONFIG_TEMP="/tmp/xray_tmp.json"
		SS_CONFIG_FILE="/koolshare/ss/xray.json"
	fi
	if [ "${ss_basic_type}" == "3" ];then
		VCORE_NAME=Xray
		VMESS_CONFIG_TEMP="/tmp/xray_tmp.json"
		VMESS_CONFIG_FILE="/koolshare/ss/xray.json"
	fi
	if [ "${ss_basic_type}" == "4" ];then
		VLESS_CONFIG_TEMP="/tmp/xray_tmp.json"
		VLESS_CONFIG_FILE="/koolshare/ss/xray.json"
	fi
	if [ "${ss_basic_type}" == "5" ];then
		TROJAN_CONFIG_TEMP="/tmp/xray_tmp.json"
		TROJAN_CONFIG_FILE="/koolshare/ss/xray.json"
	fi
	if [ "${ss_basic_type}" == "8" ];then
		HY2_CONFIG_TEMP="/tmp/xray_tmp.json"
		HY2_CONFIG_FILE="/koolshare/ss/xray.json"
	fi
}

prepare_system() {
	# prepare system
	echo_date "🛠️ 一些准备工作，请稍后..."
	refresh_runtime_context
	init_protocol_config_paths
	normalize_ss2022_password
	# Default enabled in UI: block QUIC to avoid HTTP/3 direct-connect bypassing TCP-only proxy.
	set_default "ss_basic_block_quic" "1"
	set_default "ss_basic_proxy_ipv6" "0"
	set_default "ss_basic_proxy_ipv6_outbound" "follow"
	set_default "ss_basic_proxy_ipv6_node" ""
	set_default "ss_basic_proxy_ipv6_priority" "override"
	set_default "ss_basic_block_webrtc" "0"
	set_default "ss_basic_block_webrtc_action" "reject"
	set_default "ss_basic_block_webrtc_node" ""
	set_default "ss_basic_block_webrtc_ports" "common"
	set_default "ss_basic_block_webrtc_ipv6" "1"
	set_default "ss_basic_node_ipv4_only" "0"
	set_default "ss_basic_fw_batch_restore" "0"
	set_default "ss_basic_fp_reuse_dnsmasq" "0"
	set_default "ss_basic_fp_reuse_chnroute" "0"
	set_default "ss_basic_fp_reuse_xray" "0"
	set_default "ss_basic_fp_reuse_airport_dns" "0"
	set_default "ss_basic_xray_node_hot_switch" "0"
	normalize_server_resolv_mode
	
	# 0. set skin, 不管是否能启动成功，都检测下皮肤是否正确，如果不对，则设置下皮肤
	set_skin
	
	# 1. 检测是否是路由模式，科学上网插件工作方式为透明代理 + NAT（iptables），而非路由模式是没有NAT的，所以无法工作！
	local ROUTER_MODE=$(nvram get sw_mode)
	if [ "$(nvram get sw_mode)" != "1" ]; then
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date "+          无法启用插件，因为当前路由器工作在非无线路由器模式下          +"
		echo_date "+     科学上网插件工作方式为透明代理，需要在NAT下，即路由模式下才能工作    +"
		echo_date "+            请前往【系统管理】- 【系统设置】去切换路由模式！           +"
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		close_in_five
	fi
	
	# 2. 检测jffs2_script是否开启，如果没有开启，将会影响插件的自启和DNS部分（dnsmasq.postconf）
	# 判断为非官改固件的，即merlin固件，需要开启jffs2_scripts，官改固件不需要开启
	if [ -z "$(nvram get extendno | grep koolshare)" ]; then
		if [ "$(nvram get jffs2_scripts)" != "1" ]; then
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
			echo_date "+     发现你未开启Enable JFFS custom scripts and configs选项！     +"
			echo_date "+    【软件中心】和【科学上网】插件都需要此项开启才能正常使用！！         +"
			echo_date "+     请前往【系统管理】- 【系统设置】去开启，并重启路由器后重试！！      +"
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
			close_in_five
		fi
	fi

	# 3. use different xtables libdir
	if [ -d "/tmp/.xt" ];then
		export XTABLES_LIBDIR=/tmp/.xt
	fi

	# 兼容，仅chatgpt删除掉了（3.4.13），ss_basic_udpoff和ss_basic_udpall必须有一个等于1
	if [ "${ss_basic_udpoff}" != "1" -a "${ss_basic_udpall}" != "1" ];then
		ss_basic_udpoff=1
		ss_basic_udpall=0
		dbus set ss_basic_udpoff=1
		dbus set ss_basic_udpall=0
	fi
	
	# 检查端口占用情况
	# 3333 3334 23456 7913 1051 1052 1055-1070 2055 2056 1091 1092 1093
	echo_date "准备工作：检查冲突端口占用..."
	kill_used_port

	# 3. internet detect
	echo_date "准备工作：检测基础网络连通性..."
	check_internet
	echo_date "准备工作：同步DNS与IPv6策略..."
	check_ipv6_proxy_prerequisites || return 1
	sync_dns_ipv6_policy

	# 4. 检测路由器时间是否正确，只有vmess协议节点需要检测时间正确否
	if [ "${ss_basic_type}" == "3" ];then
		if [ "${ss_basic_v2ray_use_json}" == "0" ];then
			check_time
		elif [ "${ss_basic_v2ray_use_json}" == "1" ];then
			local _ret_vmess=$(echo "$ss_basic_v2ray_json" | base64_decode | grep protocol | grep -Eo "vmess")
			if [ -n "${_ret_vmess}" ];then
				check_time
			fi
		fi
	fi

	if [ "${ss_basic_type}" == "4" ];then
		if [ "${ss_basic_xray_use_json}" == "1" ];then
			local _ret_vmess=$(echo "$ss_basic_xray_json" | base64_decode | grep protocol | grep -Eo "vmess")
			if [ -n "${_ret_vmess}" ];then
				check_time
			fi
		fi
	fi
	
	# 检测路由器公网出口IPV4地址
	if [ "${ss_basic_nochnipcheck}" != "1" ];then
		echo_date "准备工作：检查公网出口与WAN口地址..."
		check_chn_public_ip
	fi
	
	# 6. set_ulimit
	ulimit -n 16384

	# 7. clean mem
	echo 1 >/proc/sys/vm/overcommit_memory

	# 8. more entropy
	# use command `cat /proc/sys/kernel/random/entropy_avail` to check current entropy
	# few scenario should be noticed below:
	# 1. from merlin fw 386.2, jitterentropy-rngd has been intergrated into fw, so haveged form fancyss should not be used
	# 2. from merlin fw 386.4, jitterentropy-rngd was replaced by haveged, so havege form fancyss should not be used
	# 3. newer asus fw or asus_ks_mod fw like GT-AX6000 use jitterentropy-rngd, so havege form fancyss should not be used
	# 4. older merlin or asus_ks_mod fw do not have jitterentropy-rngd or haveged, so havege form fancyss should be used
	case "${LINUX_VER}" in
	26|41)
		if [ -z "$(pidof jitterentropy-rngd)" -a -z "$(pidof haveged)" -a -f "/koolshare/bin/haveged" ];then
			# run haveged form fancyss when there are not entropy software running
			echo_date "启动haveged，为系统提供更多的可用熵！"
			run /koolshare/bin/haveged -w 1024 >/dev/null 2>&1
		fi
		;;
	esac

	# 9. 用户自定义的dns不需要，新固件这里已经不管用了
	if [ -n "$(nvram get dhcp_dns1_x)" ]; then
		nvram unset dhcp_dns1_x
		nvram commit
	fi
	if [ -n "$(nvram get dhcp_dns2_x)" ]; then
		nvram unset dhcp_dns2_x
		nvram commit
	fi
	# 这些值，如果等1，则重设置为0
	if [ "$(nvram get dns_fwd_local)" == "1" ]; then
		nvram set dns_fwd_local=0
		nvram commit
	fi
	if [ "$(nvram get dns_norebind)" == "1" ]; then
		nvram set dns_norebind=0
		nvram commit
	fi
	if [ "$(nvram get dnssec_enable)" == "1" ]; then
		nvram set dnssec_enable=0
		nvram commit
	fi
	if [ "$(nvram get dnspriv_enable)" == "1" ]; then
		nvram set dnspriv_enable=0
		nvram commit
	fi

	init_protocol_config_paths
	[ "${ss_basic_type}" == "0" ] && echo_date "ℹ️使用Xray-core运行ss协议节点..."
	[ "${ss_basic_type}" == "3" ] && echo_date "ℹ️使用Xray-core运行vmess协议节点..."
	[ "${ss_basic_type}" == "5" ] && echo_date "ℹ️使用Xray-core运行trojan协议节点..."
	[ "${ss_basic_type}" == "8" ] && echo_date "ℹ️使用Xray-core运行hysteia2协议节点..."

	if ! proxy_core_supports_udp && [ "${ss_basic_mode}" == "3" ];then
		echo_date "$(proxy_core_udp_unsupported_name)不支持udp代理，因此不支持游戏模式，自动切换为大陆白名单模式！"
		ss_basic_mode="2"
		fss_set_current_node_field_plain mode "2"
	fi

	# 把当前节点名写入文件，下次启动进行对比就知道是否更换了节点
	if [ -f "/tmp/upload/fancyss_node_name.txt" ];then
		last_node_name=$(cat /tmp/upload/fancyss_node_name.txt | sed -n '1p' | base64_decode | tr -d '\r')
		last_node_hash=$(cat /tmp/upload/fancyss_node_name.txt | sed -n '2p')
		last_node_indx=$(cat /tmp/upload/fancyss_node_name.txt | sed -n '3p')
		last_node_index=$(cat /tmp/upload/fancyss_node_name.txt | sed -n '4p')
	else
		last_node_name=""
		last_node_hash=""
		last_node_indx=""
		last_node_index=""
	fi
	curr_node_name=$(printf "%s" "${ss_basic_name}" | tr -d '\r')
	curr_node_hash=$(printf "%s" "${curr_node_name}" | md5sum | awk '{print $1}')
	curr_node_index="${ssconf_basic_node}"

	local _same_node="0"
	if [ -n "${last_node_index}" -a "${last_node_index}" = "${curr_node_index}" ];then
		_same_node="1"
	elif [ "${curr_node_hash}" = "${last_node_hash}" ];then
		_same_node="1"
	elif [ -n "${last_node_name}" -a "${curr_node_name}" = "${last_node_name}" ];then
		_same_node="1"
	fi

	if [ "${_same_node}" = "1" ];then
		if [ "${ss_basic_status}" == "1" ];then
			echo_date "🟠重启节点：【${ss_basic_name}】"
		else
			echo_date "🟠继续使用节点：【${ss_basic_name}】"
		fi
		_node_change_status="0"
	else
		if [ -n "${last_node_name}" ];then
			echo_date "🟠切换节点：【${last_node_name}】 ---→ 【${ss_basic_name}】"
			_node_change_status="1"
		else
			echo_date "🟠启用节点：【${ss_basic_name}】"
			_node_change_status="2"
		fi
	fi
	
	echo "${ss_basic_name}" | base64_encode | sed 's/$/\n/' >/tmp/upload/fancyss_node_name.txt
	echo "${curr_node_hash}" >>/tmp/upload/fancyss_node_name.txt
	echo "${ss_basic_smrt}" >>/tmp/upload/fancyss_node_name.txt
	echo "${curr_node_index}" >>/tmp/upload/fancyss_node_name.txt
}

get_lan_cidr() {
	local netmask=$(nvram get lan_netmask)
	local x=${netmask##*255.}
	set -- 0^^^128^192^224^240^248^252^254^ $(((${#netmask} - ${#x}) * 2)) ${x%%.*}
	x=${1%%$3*}
	suffix=$(($2 + (${#x} / 4)))
	#prefix=`nvram get lan_ipaddr | cut -d "." -f1,2,3`
	echo $lan_ipaddr/$suffix
}

get_wan0_cidr() {
	local netmask="" prefix=""
	if type fss_get_active_wan_netmask >/dev/null 2>&1; then
		netmask="$(fss_get_active_wan_netmask 2>/dev/null)"
	else
		netmask=$(nvram get wan0_netmask 2>/dev/null)
		[ -n "${netmask}" ] && [ "${netmask}" != "0.0.0.0" ] || netmask=$(nvram get wan1_netmask 2>/dev/null)
	fi
	if type fss_get_active_wan_ipaddr >/dev/null 2>&1; then
		prefix="$(fss_get_active_wan_ipaddr 2>/dev/null)"
	else
		prefix=$(nvram get wan0_ipaddr 2>/dev/null)
		[ -n "${prefix}" ] && [ "${prefix}" != "0.0.0.0" ] || prefix=$(nvram get wan1_ipaddr 2>/dev/null)
	fi
	if [ -n "$prefix" ] && [ "$prefix" != "0.0.0.0" ] && [ -n "$netmask" ] && [ "$netmask" != "0.0.0.0" ]; then
		local x=${netmask##*255.}
		set -- 0^^^128^192^224^240^248^252^254^ $(((${#netmask} - ${#x}) * 2)) ${x%%.*}
		x=${1%%$3*}
		local suffix=$(($2 + (${#x} / 4)))
		echo $prefix/$suffix
	else
		echo ""
	fi
}

__get_type_abbr_name() {
	case "${ss_basic_type}" in
	0)
		echo "SS"
		;;
	1)
		echo "SSR"
		;;
	3)
		echo "Vmess"
		;;
	4)
		echo "Vless"
		;;
	5)
		echo "Trojan"
		;;
	6)
		echo "Naïve"
		;;
	7)
		echo "Tuic"
		;;
	8)
		echo "Hysteria2"
		;;
	9)
		echo "AnyTLS"
		;;
	esac
}

get_tproxy_port4() {
	echo "3333"
}

get_tproxy_port6() {
	if ipv6_proxy_uses_dedicated_port; then
		echo "3334"
	else
		echo "3333"
	fi
}

proxy_core_supports_udp() {
	local bin="${KSROOT:-/koolshare}/bin/anytls-zig"
	local raw="" ver="" major="" minor="" patch=""
	case "${ss_basic_type}" in
	6)
		return 1
		;;
	9)
		if type fss_anytls_supports_udp >/dev/null 2>&1; then
			fss_anytls_supports_udp
			return $?
		fi
		[ -x "${bin}" ] || return 1
		if type run >/dev/null 2>&1; then
			raw="$(run "${bin}" --version 2>/dev/null)" || return 1
		else
			raw="$(env -i PATH="${PATH:-/usr/bin:/bin}" "${bin}" --version 2>/dev/null)" || return 1
		fi
		raw="$(printf '%s\n' "${raw}" | head -n 1 | tr -d ' \t\r')"
		case "${raw}" in
		''|anytls-go*)
			return 1
			;;
		esac
		ver="${raw#v}"
		case "${ver}" in
		[0-9]*.[0-9]*.[0-9]*)
			major="${ver%%.*}"
			minor="${ver#*.}"
			patch="${minor#*.}"
			minor="${minor%%.*}"
			;;
		*)
			return 1
			;;
		esac
		case "${major}" in ''|*[!0-9]*) return 1 ;; esac
		case "${minor}" in ''|*[!0-9]*) return 1 ;; esac
		case "${patch}" in ''|*[!0-9]*) return 1 ;; esac
		if [ "${major}" -gt 0 ]; then
			return 0
		fi
		if [ "${minor}" -gt 1 ]; then
			return 0
		fi
		[ "${minor}" -eq 1 ] && [ "${patch}" -ge 10 ]
		return $?
		;;
	esac
	return 0
}

proxy_core_supports_udp_dns_relay() {
	proxy_core_supports_udp || return 1
	# AnyTLS (type 9) uses ipt2socks:3333 + anytls-zig:23456 and does not start
	# a local 127.0.0.1:1055+ UDP DNS relay inbound (unlike Xray / shunt mode 7).
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_type}" = "9" ]; then
		return 1
	fi
	return 0
}

sync_anytls_udp_capability_dbus() {
	local want="0"
	local cur=""
	if type fss_anytls_supports_udp >/dev/null 2>&1; then
		fss_anytls_supports_udp && want="1"
	elif [ "${ss_basic_type}" = "9" ]; then
		proxy_core_supports_udp && want="1"
	fi
	if type dbus >/dev/null 2>&1; then
		cur="$(dbus get ss_basic_anytls_udp 2>/dev/null || true)"
		[ "${cur}" = "${want}" ] || dbus set ss_basic_anytls_udp="${want}" >/dev/null 2>&1 || true
	fi
}

proxy_core_udp_unsupported_name() {
	case "${ss_basic_type}" in
	6)
		echo "NaïveProxy"
		;;
	9)
		echo "AnyTLS"
		;;
	*)
		get_type_name "${ss_basic_type}"
		;;
	esac
}

normalize_server_resolv_mode() {
	ss_basic_server_resolv_mode="1"
	dbus set ss_basic_server_resolv_mode="1"
	dbus remove ss_basic_server_resolv
	dbus remove ss_basic_server_resolv_user
	dbus remove ss_basic_lastru
}

server_resolv_mode_is_dynamic() {
	return 0
}

clear_current_node_server_ip() {
	unset CURRENT_NODE_SERVER_RESOLVED_IP
	unset CURRENT_NODE_SERVER_RESOLVED_HOST
	unset ss_basic_server_ip
	unset ss_basic_server_ip_host
	dbus remove ss_basic_server_ip
	dbus remove ss_basic_server_ip_host
}

record_current_node_server_ip() {
	local server_ip="$1"
	[ -n "${server_ip}" ] || {
		clear_current_node_server_ip
		return 1
	}
	CURRENT_NODE_SERVER_RESOLVED_IP="${server_ip}"
	if [ -n "${ss_basic_server_orig}" ];then
		CURRENT_NODE_SERVER_RESOLVED_HOST="${ss_basic_server_orig}"
	fi
	return 0
}

extract_tuic_server_host_port() {
	local tuic_server_raw="$1"
	local tuic_server=""
	local tuic_port=""

	case "${tuic_server_raw}" in
	\[*\]:*)
		tuic_server="${tuic_server_raw#\[}"
		tuic_server="${tuic_server%\]:*}"
		tuic_port="${tuic_server_raw##*\]:}"
		;;
	\[*\])
		tuic_server="${tuic_server_raw#\[}"
		tuic_server="${tuic_server%\]}"
		;;
	*:* )
		tuic_server="${tuic_server_raw%:*}"
		tuic_port="${tuic_server_raw##*:}"
		;;
	*)
		tuic_server="${tuic_server_raw}"
		;;
	esac

	printf '%s\n%s\n' "${tuic_server}" "${tuic_port}"
}

extract_xray_like_server_field_from_json_text() {
	local json_text="$1"
	local field="$2"

	printf '%s' "${json_text}" | run jq -r --arg field "${field}" '
		(.outbound // (.outbounds[0] // {})) as $ob
		| ($ob.protocol // "") as $protocol
		| if ($protocol == "vmess" or $protocol == "vless") then
			if $field == "host" then
				($ob.settings.vnext[0].address // "")
			else
				(($ob.settings.vnext[0].port // "") | tostring)
			end
		elif ($protocol == "socks" or $protocol == "shadowsocks" or $protocol == "trojan") then
			if $field == "host" then
				($ob.settings.servers[0].address // "")
			else
				(($ob.settings.servers[0].port // "") | tostring)
			end
		else
			""
		end
	' 2>/dev/null
}

resolve_current_node_server_meta() {
	local host="" port="" json_text="" relay_server=""

	case "${ss_basic_type}" in
	0|1|5)
		host="${ss_basic_server}"
		port="${ss_basic_port}"
		;;
	3)
		if [ "${ss_basic_v2ray_use_json}" = "1" ]; then
			json_text="$(printf '%s' "${ss_basic_v2ray_json}" | base64_decode 2>/dev/null)"
			host="$(extract_xray_like_server_field_from_json_text "${json_text}" host)"
			port="$(extract_xray_like_server_field_from_json_text "${json_text}" port)"
		else
			host="${ss_basic_server}"
			port="${ss_basic_port}"
		fi
		;;
	4)
		if [ "${ss_basic_xray_use_json}" = "1" ]; then
			json_text="$(printf '%s' "${ss_basic_xray_json}" | base64_decode 2>/dev/null)"
			host="$(extract_xray_like_server_field_from_json_text "${json_text}" host)"
			port="$(extract_xray_like_server_field_from_json_text "${json_text}" port)"
		else
			host="${ss_basic_server}"
			port="${ss_basic_port}"
		fi
		;;
	6)
		host="${ss_basic_naive_server}"
		port="${ss_basic_naive_port}"
		;;
	7)
		json_text="$(printf '%s' "${ss_basic_tuic_json}" | base64_decode 2>/dev/null)"
		relay_server="$(printf '%s' "${json_text}" | run jq -r '.relay.server // empty' 2>/dev/null)"
		{
			read -r host
			read -r port
		} <<-EOF
		$(extract_tuic_server_host_port "${relay_server}")
		EOF
		;;
	8)
		host="${ss_basic_hy2_server}"
		port="${ss_basic_hy2_port}"
		;;
	9)
		host="${ss_basic_anytls_server}"
		port="${ss_basic_anytls_port}"
		;;
	*)
		host="${ss_basic_server}"
		port="${ss_basic_port}"
		;;
	esac

	CURRENT_NODE_SERVER_HOST="${host}"
	CURRENT_NODE_SERVER_PORT="${port}"
	__valid_ip46 "${host}" >/dev/null 2>&1
	CURRENT_NODE_SERVER_IS_IP="$?"
}

current_node_server_is_domain_target() {
	resolve_current_node_server_meta
	[ -n "${CURRENT_NODE_SERVER_HOST}" ] || return 1
	[ -n "$(is_domain "${CURRENT_NODE_SERVER_HOST}")" ]
}

refresh_node_direct_domain_file() {
	fss_require_base_dns >/dev/null 2>&1 || true
	fss_refresh_node_direct_cache
	fss_airport_dns_override_load >/dev/null 2>&1 || true
	if [ "${AIRPORT_DNS_ACTIVE}" = "1" ];then
		if [ -s "${FSS_NODE_DIRECT_RUNTIME_OTHER_FILE}" ];then
			cp -f "${FSS_NODE_DIRECT_RUNTIME_OTHER_FILE}" "${FSS_NODE_DIRECT_RUNTIME_FILE}"
		else
			rm -f "${FSS_NODE_DIRECT_RUNTIME_FILE}"
		fi
	else
		rm -f "${FSS_NODE_DIRECT_RUNTIME_AIRPORT_FILE}" "${FSS_NODE_DIRECT_RUNTIME_OTHER_FILE}" "${FSS_NODE_DIRECT_RUNTIME_AIRPORT_DNS_FILE}" >/dev/null 2>&1
		fss_sync_node_direct_runtime
	fi
}

refresh_node_direct_dns() {
	local FSS_DETECT_RETURN_ONLY=1
	local snap_dir=""
	ulimit -n 16384 >/dev/null 2>&1 || true
	refresh_node_direct_domain_file || return 1
	[ "${ss_basic_enable}" = "1" ] || return 0
	case "${ss_basic_dns_plan}" in
	1|2)
		;;
	*)
		return 0
		;;
	esac
	if type fss_dns_reload_snapshot >/dev/null 2>&1; then
		if ! snap_dir="$(fss_dns_reload_snapshot)" || [ -z "${snap_dir}" ] || [ ! -d "${snap_dir}" ]; then
			echo_date "[dns-reload] 创建回滚快照失败，保留当前运行中的解析服务。"
			return 1
		fi
	fi
	stop_dns_process
	if ! restart_dnsmasq || ! start_dns_x; then
		if [ -n "${snap_dir}" ] && type fss_dns_reload_restore >/dev/null 2>&1; then
			if fss_dns_reload_restore "${snap_dir}"; then
				type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
			else
				echo_date "[dns-reload] 回滚未完成，已保留快照目录：${snap_dir}"
			fi
		else
			[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
		fi
		return 1
	fi
	[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
	return 0
}

node_domain_ipv4_only_enabled() {
	[ "${ss_basic_node_ipv4_only:-0}" = "1" ]
}

refresh_current_node_server_ip_runtime() {
	local resolved_ip=""
	local dns_family_flag="-46"
	local valid_rc=2
	[ -n "${ss_basic_server_orig}" ] || return 1
	[ -n "$(is_domain "${ss_basic_server_orig}")" ] || return 1

	if node_domain_ipv4_only_enabled; then
		dns_family_flag="-4"
	fi

	if [ "${CURRENT_NODE_SERVER_RESOLVED_HOST}" = "${ss_basic_server_orig}" ] && [ -n "${CURRENT_NODE_SERVER_RESOLVED_IP}" ];then
		__valid_ip46 "${CURRENT_NODE_SERVER_RESOLVED_IP}" >/dev/null 2>&1
		valid_rc=$?
		if node_domain_ipv4_only_enabled; then
			if [ "${valid_rc}" = "0" ];then
				echo_date "节点服务器域名运行时解析复用IPv4缓存：${ss_basic_server_orig} -> ${CURRENT_NODE_SERVER_RESOLVED_IP}"
				return 0
			fi
			echo_date "已开启「节点域名仅解析 IPv4」，丢弃旧 IPv6 解析缓存：${ss_basic_server_orig} -> ${CURRENT_NODE_SERVER_RESOLVED_IP}"
			if type clear_current_node_server_ip >/dev/null 2>&1; then
				clear_current_node_server_ip
			else
				CURRENT_NODE_SERVER_RESOLVED_IP=""
				CURRENT_NODE_SERVER_RESOLVED_HOST=""
				ss_basic_server_ip=""
			fi
		elif [ "${valid_rc}" = "0" -o "${valid_rc}" = "1" ];then
			echo_date "节点服务器域名运行时解析复用缓存：${ss_basic_server_orig} -> ${CURRENT_NODE_SERVER_RESOLVED_IP}"
			return 0
		fi
	fi

	resolved_ip=$(run dnsclient ${dns_family_flag} -p 53 -t 1 -i 1 @127.0.0.1 "${ss_basic_server_orig}" 2>/dev/null | head -n1)
	__valid_ip46 "${resolved_ip}" >/dev/null 2>&1
	valid_rc=$?
	if node_domain_ipv4_only_enabled; then
		if [ "${valid_rc}" != "0" ]; then
			echo_date "⚠️节点服务器域名【${ss_basic_server_orig}】已开启「节点域名仅解析 IPv4」，未获取到 IPv4(A) 记录（原始结果：${resolved_ip:-空}），拒绝回退 IPv6 或直连。"
			return 1
		fi
	else
		[ "${valid_rc}" = "0" -o "${valid_rc}" = "1" ] || resolved_ip=""
	fi
	[ -n "${resolved_ip}" ] || return 1
	record_current_node_server_ip "${resolved_ip}" || return 1
	echo_date "节点服务器域名运行时解析成功：${ss_basic_server_orig} -> ${resolved_ip}"
	return 0
}

should_bootstrap_dns_before_proxy() {
	[ -n "${ss_basic_server_orig}" ] || return 1
	[ -n "$(is_domain "${ss_basic_server_orig}")" ] || return 1
	return 0
}

rewrite_xray_like_outbound_server() {
	local config_file="$1"
	local target_addr="$2"
	local tmp_file="${config_file}.server"
	local protocol=""

	[ -f "${config_file}" ] || return 1
	[ -n "${target_addr}" ] || return 0

	protocol=$(cat "${config_file}" | run jq -r '.outbounds[0].protocol // empty' 2>/dev/null)
	case "${protocol}" in
	vmess|vless)
		cat "${config_file}" | run jq --arg addr "${target_addr}" '.outbounds[0].settings.vnext[0].address = $addr' > "${tmp_file}" || return 1
		;;
	socks|shadowsocks|trojan)
		cat "${config_file}" | run jq --arg addr "${target_addr}" '.outbounds[0].settings.servers[0].address = $addr' > "${tmp_file}" || return 1
		;;
	*)
		return 0
		;;
	esac

	mv -f "${tmp_file}" "${config_file}"
}

# ================================= ss stop ===============================

restore_conf() {
	echo_date "删除fancyss相关的名单配置文件..."
	rm -f /jffs/configs/dnsmasq.d/custom.conf
	rm -f /jffs/configs/dnsmasq.d/ss_host.conf
	rm -f /jffs/configs/dnsmasq.d/ss_server.conf
	rm -f /jffs/configs/dnsmasq.d/ss_domain.conf
	rm -f /jffs/scripts/dnsmasq.postconf
	rm -f /jffs/scripts/dnsmasq-sdn.postconf
	rm -f /tmp/custom.conf
	rm -f /tmp/ss_host.conf
	rm -f /tmp/gfwlist.txt
	rm -f /tmp/chnlist.txt
	rm -f /tmp/ss_node_domains.txt
	rm -f /tmp/black_list.txt
	rm -f /tmp/white_list.txt
	rm -f /tmp/block_list.txt

	if [ -z "${WEB_ACTION}" ]; then
		if [ -n "${WAN_ACTION}" ]; then
			return 0
		fi
	else
		rm -f /koolshare/ss/xray.json
		rm -f /koolshare/ss/v2ray.json
		rm -f /koolshare/ss/ssr.json
		rm -f /koolshare/ss/tuic.json
		rm -f /koolshare/ss/start-obfs.sh
	fi
}

kill_process() {
	local v2ray_process=$(pidof v2ray)
	if [ -n "$v2ray_process" ]; then
		echo_date "关闭V2Ray进程..."
		# 有时候killall杀不了v2ray进程，所以用不同方式杀两次
		killall v2ray >/dev/null 2>&1
		kill -9 "$v2ray_process" >/dev/null 2>&1
	fi

	local xray_process=$(pidof xray)
	if [ -n "$xray_process" ]; then
		echo_date "关闭xray进程..."
		if [ -d "/koolshare/perp/xray" ];then
			perpctl d xray >/dev/null 2>&1
			rm -rf /koolshare/perp/xray >/dev/null 2>&1
		fi
		killall xray >/dev/null 2>&1
		kill -9 "$xray_process" >/dev/null 2>&1
	fi

	local rssredir=$(pidof rss-redir)
	if [ -n "$rssredir" ]; then
		echo_date "关闭ssr-redir进程..."
		killall rss-redir >/dev/null 2>&1
	fi

	local ssrlocal=$(ps | grep -w rss-local | grep -v "grep" | grep -w "23456" | awk '{print $1}')
	if [ -n "$ssrlocal" ]; then
		echo_date "关闭ssr-local进程:23456端口..."
		kill $ssrlocal >/dev/null 2>&1
	fi

	local sstunnel=$(pidof ss-tunnel)
	if [ -n "$sstunnel" ]; then
		echo_date "关闭进程..."
		killall ss-tunnel >/dev/null 2>&1
	fi

	killall fss-dns-filter >/dev/null 2>&1 || true
	local CHNG_PID=$(pidof chinadns-ng)
	if [ -n "${CHNG_PID}" ];then
		echo_date "关闭chinadns-ng进程..."
		if [ -d "/koolshare/perp/chinadns-ng" ];then
			perpctl d chinadns-ng >/dev/null 2>&1
			rm -rf /koolshare/perp/chinadns-ng >/dev/null 2>&1
		fi
		killall chinadns-ng >/dev/null 2>&1
		kill -9 ${CHNG_PID} >/dev/null 2>&1
	fi

	local smartdns_process=$(pidof smartdns)
	if [ -n "$smartdns_process" ]; then
		echo_date "关闭smartdns进程..."
		killall smartdns >/dev/null 2>&1
	fi

	# only close haveged form fancyss, not haveged from system
	local haveged_pid=$(ps |grep "/koolshare/bin/haveged"|grep -v grep|awk '{print $1}')
	if [ -n "${haveged_pid}" ]; then
		echo_date "关闭haveged进程..."
		kill -9 ${haveged_pid} >/dev/null 2>&1
	fi

	local SOCAT_PID=$(ps | grep -E "socat" | grep -E "2055|2056" | awk '{print $1}')
	if [ -n "${SOCAT_PID}" ];then
		echo_date "关闭socat进程..."
		kill -9 ${SOCAT_PID}
	fi

	local IPT2SOCKS_PID=$(ps | grep "ipt2socks" | grep -v grep | awk '{print $1}')
	if [ -n "${IPT2SOCKS_PID}" ];then
		echo_date "关闭ipt2socks进程..."
		killall ipt2socks
	fi	

	local NAIVE_PID=$(ps | grep "naive" | grep -v grep | awk '{print $1}')
	if [ -n "${NAIVE_PID}" ];then
		echo_date "关闭naive进程..."
		killall naive
	fi

	local TUIC_PID=$(ps | grep "tuic-client" | grep -v grep | awk '{print $1}')
	if [ -n "${TUIC_PID}" ];then
		echo_date "关闭tuic-client进程..."
		killall tuic-client
	fi

	local ANYTLS_PID=$(ps | grep "anytls-zig" | grep -v grep | awk '{print $1}')
	if [ -n "${ANYTLS_PID}" ];then
		echo_date "关闭anytls-zig进程..."
		killall anytls-zig
	fi

	local OBFSLOCAL_PID=$(ps | grep "obfs-local" | grep -v grep | awk '{print $1}')
	if [ -n "${OBFSLOCAL_PID}" ];then
		echo_date "关闭obfs-local进程..."
		killall obfs-local
	fi
	if [ "${ACTION}" = "stop" ] || [ "${ss_basic_enable}" != "1" ] || [ "${ss_basic_mode}" = "7" ] || [ "${ss_basic_type}" != "0" ] || [ "${ss_basic_ss_obfs}" != "tls" ]; then
		rm -f /koolshare/ss/start-obfs.sh >/dev/null 2>&1
	fi
	
	# close tcp_fastopen
	if [ "${LINUX_VER}" != "26" ]; then
		echo 1 >/proc/sys/net/ipv4/tcp_fastopen
	fi
	type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray || true
}

kill_proxy_only() {
	local v2ray_process=$(pidof v2ray)
	if [ -n "$v2ray_process" ]; then
		echo_date "关闭V2Ray进程..."
		killall v2ray >/dev/null 2>&1
		kill -9 "$v2ray_process" >/dev/null 2>&1
	fi

	local xray_process=$(pidof xray)
	if [ -n "$xray_process" ]; then
		echo_date "关闭xray进程..."
		if [ -d "/koolshare/perp/xray" ];then
			perpctl d xray >/dev/null 2>&1
			rm -rf /koolshare/perp/xray >/dev/null 2>&1
		fi
		killall xray >/dev/null 2>&1
		kill -9 "$xray_process" >/dev/null 2>&1
	fi

	local rssredir=$(pidof rss-redir)
	if [ -n "$rssredir" ]; then
		echo_date "关闭ssr-redir进程..."
		killall rss-redir >/dev/null 2>&1
	fi

	local ssrlocal=$(ps | grep -w rss-local | grep -v "grep" | grep -w "23456" | awk '{print $1}')
	if [ -n "$ssrlocal" ]; then
		echo_date "关闭ssr-local进程:23456端口..."
		kill $ssrlocal >/dev/null 2>&1
	fi

	local IPT2SOCKS_PID=$(ps | grep "ipt2socks" | grep -v grep | awk '{print $1}')
	if [ -n "${IPT2SOCKS_PID}" ];then
		echo_date "关闭ipt2socks进程..."
		killall ipt2socks >/dev/null 2>&1
	fi

	local NAIVE_PID=$(ps | grep "naive" | grep -v grep | awk '{print $1}')
	if [ -n "${NAIVE_PID}" ];then
		echo_date "关闭naive进程..."
		killall naive >/dev/null 2>&1
	fi

	local TUIC_PID=$(ps | grep "tuic-client" | grep -v grep | awk '{print $1}')
	if [ -n "${TUIC_PID}" ];then
		echo_date "关闭tuic-client进程..."
		killall tuic-client >/dev/null 2>&1
	fi

	local ANYTLS_PID=$(ps | grep "anytls-zig" | grep -v grep | awk '{print $1}')
	if [ -n "${ANYTLS_PID}" ];then
		echo_date "关闭anytls-zig进程..."
		killall anytls-zig >/dev/null 2>&1
	fi

	local OBFSLOCAL_PID=$(ps | grep "obfs-local" | grep -v grep | awk '{print $1}')
	if [ -n "${OBFSLOCAL_PID}" ];then
		echo_date "关闭obfs-local进程..."
		killall obfs-local >/dev/null 2>&1
	fi
	type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray || true
}

add_current_server_ip_to_ignlist() {
	local ip="${1:-${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}}"
	if [ -z "${ip}" ] && [ -n "${ss_basic_server}" ]; then
		case "${ss_basic_server}" in
		*[!0-9.:]*|"")
			;;
		*)
			ip="${ss_basic_server}"
			;;
		esac
	fi
	[ -n "${ip}" ] || return 0
	case "${ip}" in
	*:*)
		ipset -! add ignlist6 "${ip}" >/dev/null 2>&1 || true
		;;
	*)
		ipset -! add ignlist "${ip}" >/dev/null 2>&1 || true
		;;
	esac
}

fail_closed_guard_has_mode() {
	local mode="$1" acl="" acl_mode="" rows=""
	[ "${ss_basic_mode}" = "${mode}" ] && return 0
	[ "${ss_basic_mode}" = "7" ] && [ "${ss_basic_shunt_ingress_mode}" = "${mode}" ] && return 0
	[ "${ss_acl_default_mode}" = "${mode}" ] && return 0
	if [ -n "${acl_nu}" ]; then
		for acl in ${acl_nu}; do
			eval "acl_mode=\${ss_acl_mode_${acl}}"
			[ "${acl_mode}" = "${mode}" ] && return 0
		done
	else
		rows="$(dbus list ss_acl_mode_ 2>/dev/null)" || return 0
		printf '%s\n' "${rows}" | grep -Eq "^ss_acl_mode_[0-9]+=${mode}$" && return 0
	fi
	return 1
}

install_fail_closed_guard_chain_hook() {
	local cmd="$1"
	local hook="$2"
	local chain="$3"
	local tmp_chain="${chain}_TMP"

	if ! ${cmd} -t filter -I "${hook}" 1 -j "${tmp_chain}" >/dev/null 2>&1; then
		${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
		return 1
	fi

	if ${cmd} -t filter -L "${chain}" >/dev/null 2>&1; then
		while ${cmd} -t filter -C "${hook}" -j "${chain}" >/dev/null 2>&1; do
			${cmd} -t filter -D "${hook}" -j "${chain}" >/dev/null 2>&1 || break
		done
		${cmd} -t filter -F "${chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${chain}" >/dev/null 2>&1 || true
	fi
	${cmd} -t filter -E "${tmp_chain}" "${chain}" >/dev/null 2>&1 || true
	return 0
}

install_fail_closed_guard_family() {
	local cmd="$1"
	local chain="$2"
	local sfx="$3"
	local tmp_chain="${chain}_TMP"
	local out_chain="${chain}_OUT"
	local out_tmp_chain="${out_chain}_TMP"
	local allow_china="1"

	if fail_closed_guard_has_mode 5 || fail_closed_guard_has_mode 6; then
		allow_china="0"
	fi

	# 1) 构建 FORWARD 临时保护链（绝不先对上一代 ${chain} 执行 -F 或删除）
	if ${cmd} -t filter -L "${tmp_chain}" >/dev/null 2>&1; then
		while ${cmd} -t filter -C FORWARD -j "${tmp_chain}" >/dev/null 2>&1; do
			${cmd} -t filter -D FORWARD -j "${tmp_chain}" >/dev/null 2>&1 || return 1
		done
		${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || return 1
		${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || return 1
	fi

	${cmd} -t filter -N "${tmp_chain}" >/dev/null 2>&1 || return 1
	if ! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "ignlist${sfx}" dst -j RETURN >/dev/null 2>&1 ||
		! ( ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "black_static${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "black_static${sfx}" dst -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "black_list${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "black_list${sfx}" dst -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "gfwlist${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "gfwlist${sfx}" dst -j DROP >/dev/null 2>&1 ); then
		${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
		return 1
	fi

	# Keep explicit IPv6 policies ahead of domestic and white-list returns during the switch.
	if [ "${sfx}" = "6" ] && [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ]; then
		local ingress_set=""
		for ingress_set in fss_shunt_rule6 fss_shunt_dns_net6; do
			if ! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "${ingress_set}" dst -j DROP >/dev/null 2>&1; then
				${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
				${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
				return 1
			fi
		done
	fi

	# 全局或回国策略可接管大陆地址，保护链需覆盖所有启用的客户端策略。
	if [ "${allow_china}" = "1" ]; then
		if ! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "chnlist${sfx}" dst -j RETURN >/dev/null 2>&1 ||
			! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "chnroute${sfx}" dst -j RETURN >/dev/null 2>&1; then
			${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
			${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
			return 1
		fi
	fi

	if ! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "white_static${sfx}" dst -j RETURN >/dev/null 2>&1 ||
		! ${cmd} -t filter -A "${tmp_chain}" -m set --match-set "white_list${sfx}" dst -j RETURN >/dev/null 2>&1 ||
		! ( ${cmd} -t filter -A "${tmp_chain}" -p tcp -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || ${cmd} -t filter -A "${tmp_chain}" -p tcp -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${tmp_chain}" -p udp -j REJECT --reject-with icmp-port-unreachable >/dev/null 2>&1 || ${cmd} -t filter -A "${tmp_chain}" -p udp -j DROP >/dev/null 2>&1 ); then
		${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
		return 1
	fi

	# 2) 构建路由器本机 OUTPUT 临时保护链（防止 flush_iptables 清除 OUTPUT 后 router/DNS 标记流量直出 WAN）
	if ${cmd} -t filter -L "${out_tmp_chain}" >/dev/null 2>&1; then
		while ${cmd} -t filter -C OUTPUT -j "${out_tmp_chain}" >/dev/null 2>&1; do
			${cmd} -t filter -D OUTPUT -j "${out_tmp_chain}" >/dev/null 2>&1 || {
				${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
				${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
				return 1
			}
		done
		${cmd} -t filter -F "${out_tmp_chain}" >/dev/null 2>&1 || return 1
		${cmd} -t filter -X "${out_tmp_chain}" >/dev/null 2>&1 || return 1
	fi

	if ! ${cmd} -t filter -N "${out_tmp_chain}" >/dev/null 2>&1 ||
		! ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "ignlist${sfx}" dst -j RETURN >/dev/null 2>&1 ||
		! ( ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "router${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "router${sfx}" dst -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "black_static${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "black_static${sfx}" dst -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "black_list${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "black_list${sfx}" dst -j DROP >/dev/null 2>&1 ) ||
		! ( ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "gfwlist${sfx}" dst -j REJECT >/dev/null 2>&1 || ${cmd} -t filter -A "${out_tmp_chain}" -m set --match-set "gfwlist${sfx}" dst -j DROP >/dev/null 2>&1 ); then
		${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -F "${out_tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${out_tmp_chain}" >/dev/null 2>&1 || true
		return 1
	fi
	if [ -z "${sfx}" ] && [ -n "${ip_prefix_hex}" ]; then
		# refresh_runtime_context 生成的 ip_prefix_hex 已包含 /0xffffff00 掩码，直接使用，严禁重复拼接
		if ! ( ${cmd} -t filter -A "${out_tmp_chain}" -p tcp -m mark --mark "${ip_prefix_hex}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || ${cmd} -t filter -A "${out_tmp_chain}" -p tcp -m mark --mark "${ip_prefix_hex}" -j DROP >/dev/null 2>&1 ); then
			${cmd} -t filter -F "${tmp_chain}" >/dev/null 2>&1 || true
			${cmd} -t filter -X "${tmp_chain}" >/dev/null 2>&1 || true
			${cmd} -t filter -F "${out_tmp_chain}" >/dev/null 2>&1 || true
			${cmd} -t filter -X "${out_tmp_chain}" >/dev/null 2>&1 || true
			return 1
		fi
	fi

	# 3) 两条保护链均构建完毕后一次性挂载并原子替换旧链
	if ! install_fail_closed_guard_chain_hook "${cmd}" FORWARD "${chain}"; then
		${cmd} -t filter -F "${out_tmp_chain}" >/dev/null 2>&1 || true
		${cmd} -t filter -X "${out_tmp_chain}" >/dev/null 2>&1 || true
		return 1
	fi
	if ! install_fail_closed_guard_chain_hook "${cmd}" OUTPUT "${out_chain}"; then
		return 1
	fi
	return 0
}

remove_fail_closed_guard_chain_hook() {
	local cmd="$1"
	local hook="$2"
	local chain="$3"
	local target=""
	local rc=0

	for target in "${chain}" "${chain}_TMP"; do
		while ${cmd} -t filter -C "${hook}" -j "${target}" >/dev/null 2>&1; do
			${cmd} -t filter -D "${hook}" -j "${target}" >/dev/null 2>&1 || { rc=1; break; }
		done
		if ${cmd} -t filter -L "${target}" >/dev/null 2>&1; then
			${cmd} -t filter -F "${target}" >/dev/null 2>&1 || rc=1
			${cmd} -t filter -X "${target}" >/dev/null 2>&1 || rc=1
		fi
		if ${cmd} -t filter -C "${hook}" -j "${target}" >/dev/null 2>&1 || ${cmd} -t filter -L "${target}" >/dev/null 2>&1; then
			rc=1
		fi
	done
	return "${rc}"
}

remove_fail_closed_guard_family() {
	local cmd="$1"
	local chain="$2"
	local rc=0

	remove_fail_closed_guard_chain_hook "${cmd}" FORWARD "${chain}" || rc=1
	remove_fail_closed_guard_chain_hook "${cmd}" OUTPUT "${chain}_OUT" || rc=1
	return "${rc}"
}

verify_proxy_ingress_rules() {
	# 卸载临时保护链前，不仅核验 PREROUTING 入口存在，还要核验当前活动业务链中实际存在 REDIRECT 动作，
	# 防止出现“PREROUTING 入口存在但目标链缺少最终 REDIRECT 规则”时误卸载保护链！
	local active_mode="${ss_basic_mode}"
	local active_chain=""
	local chain_rules=""

	iptables -t nat -C PREROUTING -p tcp -j SHADOWSOCKS >/dev/null 2>&1 || return 1
	if type get_action_chain >/dev/null 2>&1; then
		if type resolve_acl_default_mode >/dev/null 2>&1; then
			active_mode="$(resolve_acl_default_mode "$(if [ -n "${acl_nu}" ]; then echo 1; else echo 0; fi)" 2>/dev/null || echo "${ss_basic_mode}")"
		fi
		active_chain="$(get_action_chain "${active_mode}" 2>/dev/null)"
	fi
	if [ -n "${active_chain}" ] && [ "${active_chain}" != "RETURN" ]; then
		chain_rules="$(iptables -t nat -S "${active_chain}" 2>/dev/null)" || return 1
		printf '%s\n' "${chain_rules}" | grep -q -- '-j REDIRECT' || return 1
	fi
	if fail_closed_guard_has_mode 5; then
		chain_rules="$(iptables -t nat -S SHADOWSOCKS_GLO 2>/dev/null)" || return 1
		printf '%s\n' "${chain_rules}" | grep -q -- '-j REDIRECT' || return 1
	fi

	local v6_tproxy="0"
	local v6_reject="0"
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
		ipv6_proxy_uses_tproxy && v6_tproxy="1"
		ipv6_proxy_uses_reject_fw && v6_reject="1"
	elif [ "${ss_basic_proxy_ipv6}" = "1" ]; then
		v6_tproxy="1"
	fi
	if [ "${v6_tproxy}" = "1" ]; then
		ip6tables -t nat -C PREROUTING -p tcp -j SHADOWSOCKS6 >/dev/null 2>&1 || return 1
		if [ -n "${active_chain}" ] && [ "${active_chain}" != "RETURN" ]; then
			local active_chain6="SHADOWSOCKS6_${active_chain#SHADOWSOCKS_}"
			chain_rules="$(ip6tables -t nat -S "${active_chain6}" 2>/dev/null)" || return 1
			printf '%s\n' "${chain_rules}" | grep -q -- '-j REDIRECT' || return 1
		fi
	fi
	if [ "${v6_reject}" = "1" ] || { [ "${v6_tproxy}" = "1" ] && [ "${ss_basic_mode}" = "7" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "reject" ]; }; then
		ip6tables -t filter -L SHADOWSOCKS6_BLOCK >/dev/null 2>&1 || return 1
		ip6tables -t filter -C FORWARD -i br+ -j SHADOWSOCKS6_BLOCK >/dev/null 2>&1 || return 1
		if [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] && [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ]; then
			local ingress_set=""
			for ingress_set in fss_shunt_rule6 fss_shunt_dns_net6; do
				ip6tables -t filter -C SHADOWSOCKS6_BLOCK_SHU -m set --match-set "${ingress_set}" dst -j SHADOWSOCKS6_BLOCK_ACT >/dev/null 2>&1 || return 1
			done
		fi
	fi
	return 0
}

install_fail_closed_guard() {
	# 在 filter/FORWARD 顶部挂载临时 Fail-Closed 保护链（不含 SHADOWSOCKS/3333 字样，不受 flush_iptables 影响）。
	# 任一关键步骤失败立即中止并返回非零（不破坏上一代既有保护链），调用方禁止继续 flush_iptables。
	local had_v4_prev="0"
	iptables -t filter -L FSS_FC_GUARD >/dev/null 2>&1 && had_v4_prev="1"

	if ! install_fail_closed_guard_family iptables FSS_FC_GUARD ""; then
		return 1
	fi
	if [ "${ss_basic_proxy_ipv6}" = "1" ] || ip6tables -t mangle -L SHADOWSOCKS6 >/dev/null 2>&1 || ip6tables -t filter -L SHADOWSOCKS6 >/dev/null 2>&1 || ip6tables -t filter -L SHADOWSOCKS6_BLOCK >/dev/null 2>&1; then
		if ! install_fail_closed_guard_family ip6tables FSS_FC_GUARD6 "6"; then
			[ "${had_v4_prev}" = "1" ] || remove_fail_closed_guard_family iptables FSS_FC_GUARD >/dev/null 2>&1 || true
			return 1
		fi
	fi
	return 0
}

remove_fail_closed_guard() {
	local rc=0
	remove_fail_closed_guard_family iptables FSS_FC_GUARD || rc=1
	remove_fail_closed_guard_family ip6tables FSS_FC_GUARD6 || rc=1
	return "${rc}"
}

fss_static_ignlist_v4() {
	printf '%s\n' \
		0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 \
		169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 192.18.0.0/15 \
		224.0.0.0/4 240.0.0.0/4 \
		223.5.5.5 223.6.6.6 114.114.114.114 114.114.115.115 \
		1.2.4.8 210.2.4.8 117.50.11.11 117.50.22.22 \
		180.76.76.76 119.29.29.29
}

fss_static_ignlist_v6() {
	printf '%s\n' ::1/128 fc00::/7 fe80::/10
}

fss_decode_static_ip_list() {
	local mode="b64"
	if [ "${1:-}" = "--plain" ]; then
		mode="plain"
		shift
	fi
	local raw="${1:-}"
	local label="${2:-静态IP/CIDR名单}"
	local quiet="${3:-0}"
	[ -n "${raw}" ] || return 0
	if [ "${mode}" != "plain" ]; then
		raw="$(printf '%s' "${raw}" | base64_decode 2>/dev/null)" || return 1
	fi
	raw="$(printf '%s' "${raw}" | tr '\r' '\n')" || return 1
	awk -v label="${label}" -v quiet="${quiet}" '
		function is_uint(s) {
			return (s ~ /^[0-9]+$/)
		}
		function is_ipv4(addr,    n, p, i, v) {
			n = split(addr, p, ".")
			if (n != 4) return 0
			for (i = 1; i <= 4; i++) {
				if (p[i] !~ /^[0-9]+$/) return 0
				if (length(p[i]) > 1 && substr(p[i], 1, 1) == "0") return 0
				if (length(p[i]) > 3) return 0
				v = p[i] + 0
				if (v < 0 || v > 255) return 0
			}
			return 1
		}
		function is_hex_group(s) {
			return (length(s) >= 1 && length(s) <= 4 && s ~ /^[0-9a-fA-F]+$/)
		}
		function is_ipv6(addr,    dbl, left, right, ln, rn, lp, rp, i, groups, has_v4) {
			if (addr == "" || index(addr, ":") == 0) return 0
			if (index(addr, "%") > 0 || index(addr, ":::") > 0) return 0
			dbl = index(addr, "::")
			if (dbl > 0) {
				left = substr(addr, 1, dbl - 1)
				right = substr(addr, dbl + 2)
				if (index(right, "::") > 0) return 0
				if (left != "" && substr(left, 1, 1) == ":") return 0
				if (right != "" && substr(right, length(right), 1) == ":") return 0
				ln = (left == "") ? 0 : split(left, lp, ":")
				rn = (right == "") ? 0 : split(right, rp, ":")
				for (i = 1; i <= ln; i++) {
					if (!is_hex_group(lp[i])) return 0
				}
				has_v4 = 0
				for (i = 1; i <= rn; i++) {
					if (i == rn && index(rp[i], ".") > 0) {
						if (!is_ipv4(rp[i])) return 0
						has_v4 = 1
					} else if (!is_hex_group(rp[i])) {
						return 0
					}
				}
				groups = ln + rn + (has_v4 ? 1 : 0)
				return (groups < 8)
			} else {
				if (substr(addr, 1, 1) == ":" || substr(addr, length(addr), 1) == ":") return 0
				ln = split(addr, lp, ":")
				has_v4 = 0
				for (i = 1; i <= ln; i++) {
					if (i == ln && index(lp[i], ".") > 0) {
						if (!is_ipv4(lp[i])) return 0
						has_v4 = 1
					} else if (!is_hex_group(lp[i])) {
						return 0
					}
				}
				groups = ln + (has_v4 ? 1 : 0)
				return (groups == 8)
			}
		}
		function valid_ip_cidr(tok,    s, addr, mask, mv) {
			if (tok == "" || tok ~ /[[:space:]]/) return 0
			s = index(tok, "/")
			if (s > 0) {
				addr = substr(tok, 1, s - 1)
				mask = substr(tok, s + 1)
				if (index(mask, "/") > 0 || !is_uint(mask)) return 0
				if (length(mask) > 1 && substr(mask, 1, 1) == "0") return 0
				if (length(mask) > 3) return 0
				mv = mask + 0
				if (index(addr, ":") > 0) {
					return (is_ipv6(addr) && mv >= 1 && mv <= 128)
				} else {
					return (is_ipv4(addr) && mv >= 1 && mv <= 32)
				}
			} else {
				if (index(tok, ":") > 0) return is_ipv6(tok)
				return is_ipv4(tok)
			}
		}
		{
			sub(/#.*/, "")
			# Match the UI for ideographic spaces (U+3000) and NBSP (U+00A0).
			gsub(/　| /, " ")
			for (i = 1; i <= NF; i++) {
				tok = $i
				if (valid_ip_cidr(tok)) {
					norm = (index(tok, ":") > 0) ? tolower(tok) : tok
					if (!seen[norm]++) {
						print norm
					}
				} else if (quiet != "1") {
					printf "⚠️[%s] 第%d行包含非法IP/CIDR条目，已忽略：%s\n", label, NR, tok > "/dev/stderr"
				}
			}
		}
	' <<EOF
${raw}
EOF
}

fss_collect_current_static_ip_lists() {
	local out_black_v4="$1"
	local out_black_v6="$2"
	local out_white_v4="$3"
	local out_white_v6="$4"
	local provided_node_ips="${5:-}"
	local has_provided_nodes="${6:-0}"
	local ip=""
	local black_ips=""
	local white_ips=""
	local node_ips=""
	local raw_black=""
	local raw_white=""

	: > "${out_black_v4}" || return 1
	: > "${out_black_v6}" || return 1
	: > "${out_white_v4}" || return 1
	: > "${out_white_v6}" || return 1

	if [ "${ss_basic_mode}" != "6" ]; then
		for ip in 149.154.0.0/16 91.108.4.0/22 91.108.56.0/24 109.239.140.0/24 67.198.55.0/24; do
			raw_black="${raw_black}
${ip}"
		done
	fi
	if [ -n "${ss_wan_black_ip}" ]; then
		black_ips="$(fss_decode_static_ip_list "${ss_wan_black_ip}" "IP/CIDR黑名单")" || return 1
		raw_black="${raw_black}
${black_ips}"
	fi
	black_ips="$(fss_decode_static_ip_list --plain "${raw_black}" "IP/CIDR黑名单" "1")" || return 1
	for ip in ${black_ips}; do
		case "${ip}" in
		*:*) printf '%s\n' "${ip}" >> "${out_black_v6}" || return 1 ;;
		*) printf '%s\n' "${ip}" >> "${out_black_v4}" || return 1 ;;
		esac
	done

	# 按地址族分流 ISP DNS、手填白名单及节点服务器 IP，全部校验去重后再写入静态集合
	for ip in "${ISP_DNS1}" "${ISP_DNS2}"; do
		[ -n "${ip}" ] || continue
		raw_white="${raw_white}
${ip}"
	done
	if [ -n "${ss_wan_white_ip}" ]; then
		white_ips="$(fss_decode_static_ip_list "${ss_wan_white_ip}" "IP/CIDR白名单")" || return 1
		raw_white="${raw_white}
${white_ips}"
	fi
	if [ "${has_provided_nodes}" = "1" ]; then
		node_ips="${provided_node_ips}"
	else
		node_ips="$(fss_list_node_server_ips)" || return 1
	fi
	raw_white="${raw_white}
${node_ips}"
	white_ips="$(fss_decode_static_ip_list --plain "${raw_white}" "IP/CIDR白名单" "1")" || return 1
	for ip in ${white_ips}; do
		case "${ip}" in
		*:*) printf '%s\n' "${ip}" >> "${out_white_v6}" || return 1 ;;
		*) printf '%s\n' "${ip}" >> "${out_white_v4}" || return 1 ;;
		esac
	done

	sort -u -o "${out_black_v4}" "${out_black_v4}" || return 1
	sort -u -o "${out_black_v6}" "${out_black_v6}" || return 1
	sort -u -o "${out_white_v4}" "${out_white_v4}" || return 1
	sort -u -o "${out_white_v6}" "${out_white_v6}" || return 1
}

# Render the complete restore file first. A failed producer must never feed a partial batch to ipset.
fss_stage_static_set() {
	local live="$1" stage="$2" file="$3" family=""
	case "${live}" in *6) family=" family inet6" ;; esac
	printf 'create %s nethash%s -exist\ncreate %s nethash%s -exist\nflush %s\n' \
		"${live}" "${family}" "${stage}" "${family}" "${stage}" || return 1
	sed -e '/^$/d' -e "s/^/add ${stage} /" "${file}"
}

# ipset restore commits swaps individually. Keep every old set until all swaps succeed.
# Arguments after the restore file are live:stage pairs in commit order.
fss_commit_staged_ipsets() {
	local restore="$1" pair="" swapped="" keep="" stage="" rc=0
	local names="" name="" backups="" backup="" slot=0
	local owners="${FSS_IPSET_BACKUP_DIR:-/var/run/fancyss_ipset_backups}"
	shift
	# A previous rollback may have left the only copy of the old contents
	# in a stage. Move it out of reach of both restore's flush and cleanup.
	names="$(ipset list -name 2>/dev/null)" || {
		printf '错误：无法列出 ipset，保留旧集合并中止交换。\n' >&2
		return 1
	}
	for pair in "$@"; do
		stage="${pair#*:}"
		while IFS= read -r name; do
			case "${name}" in
			"${stage}")
				slot=1
				while printf '%s\n' "${names}" | grep -Fxq "${stage}_bak${slot}"; do
					slot=$((slot + 1))
				done
				backup="${stage}_bak${slot}"
				(umask 077; mkdir -p "${owners}") || return 1
				if ! ipset rename "${stage}" "${backup}" </dev/null >/dev/null 2>&1; then
					printf '错误：无法保留旧集合 %s，中止交换。\n' "${stage}" >&2
					return 1
				fi
				printf '上次回滚保留的 %s 已移至 %s。\n' "${stage}" "${backup}" >&2
				# Record ownership only after a successful rename. If recording
				# fails, leave the backup untouched for manual recovery.
				if ! (umask 077; printf '%s\n' "${stage}" > "${owners}/${backup}"); then
					printf '错误：无法记录备份 %s，保留集合并中止交换。\n' "${backup}" >&2
					return 1
				fi
				backups="${backups} ${backup}"
				;;
			"${stage}_bak"*)
				case "${name#"${stage}_bak"}" in ''|*[!0-9]*) continue ;; esac
				[ -f "${owners}/${name}" ] && [ "$(cat "${owners}/${name}")" = "${stage}" ] || continue
				backups="${backups} ${name}"
				;;
			esac
		done <<EOF
${names}
EOF
	done
	ipset -R -! < "${restore}" >/dev/null 2>&1 || rc=1
	if [ "${rc}" = "0" ]; then
		for pair in "$@"; do
			if ! ipset swap "${pair%:*}" "${pair#*:}" </dev/null >/dev/null 2>&1; then
				printf '错误：交换 %s 失败，正在回滚。\n' "${pair%:*}" >&2
				rc=1
				break
			fi
			swapped="${pair} ${swapped}"
		done
	fi
	if [ "${rc}" != "0" ]; then
		for pair in ${swapped}; do
			if ! ipset swap "${pair%:*}" "${pair#*:}" </dev/null >/dev/null 2>&1; then
				keep="${keep} ${pair#*:}"
				printf '错误：%s 回滚失败，旧集合保留在 %s，需检查运行状态。\n' "${pair%:*}" "${pair#*:}" >&2
			fi
		done
	fi
	for pair in "$@"; do
		stage="${pair#*:}"
		case " ${keep} " in *" ${stage} "*) continue ;; esac
		ipset destroy "${stage}" </dev/null >/dev/null 2>&1 || true
	done
	if [ "${rc}" = "0" ]; then
		for backup in ${backups}; do
			# Revoke ownership before freeing the name for reuse.
			if ! rm -f "${owners}/${backup}"; then
				printf '警告：无法撤销备份记录，保留 %s。\n' "${backup}" >&2
			elif ! ipset destroy "${backup}" </dev/null >/dev/null 2>&1; then
				printf '警告：未能清理旧备份 %s，请手动检查。\n' "${backup}" >&2
			fi
		done
	fi
	return "${rc}"
}

fss_apply_static_ipsets_atomic() {
	# 仅原子交换 black_static / black_static6 / white_static / white_static6，
	# 绝不清空或替换 DNS 动态学习集合（black_list* / white_list*）。
	# 两阶段提交：阶段 1 准备全部 4 个临时集合；阶段 2 逐个交换并在中途失败时回滚已交换集合。
	local provided_node_ips="${1:-}"
	local has_provided_nodes="${2:-0}"
	local tmp_dir=""
	local cur_black_v4="" cur_black_v6="" cur_white_v4="" cur_white_v6=""
	local rc=0

	tmp_dir="$(fss_mktemp_dir fss_static_swap /tmp)" || return 1
	cur_black_v4="${tmp_dir}/black.v4"
	cur_black_v6="${tmp_dir}/black.v6"
	cur_white_v4="${tmp_dir}/white.v4"
	cur_white_v6="${tmp_dir}/white.v6"

	if ! fss_collect_current_static_ip_lists "${cur_black_v4}" "${cur_black_v6}" "${cur_white_v4}" "${cur_white_v6}" "${provided_node_ips}" "${has_provided_nodes}"; then
		rm -rf "${tmp_dir}" >/dev/null 2>&1 || true
		return 1
	fi

	# 阶段 1：仅准备并填充临时集合（不触碰任何运行中集合）
	if ! (
		fss_stage_static_set black_static black_static_tmp "${cur_black_v4}" || exit 1
		fss_stage_static_set black_static6 black_static6_tmp "${cur_black_v6}" || exit 1
		fss_stage_static_set white_static white_static_tmp "${cur_white_v4}" || exit 1
		fss_stage_static_set white_static6 white_static6_tmp "${cur_white_v6}" || exit 1
		echo "COMMIT"
	) > "${tmp_dir}/restore"; then
		rm -rf "${tmp_dir}"
		return 1
	fi
	fss_commit_staged_ipsets "${tmp_dir}/restore" \
		black_static:black_static_tmp black_static6:black_static6_tmp \
		white_static:white_static_tmp white_static6:white_static6_tmp || rc=1
	rm -rf "${tmp_dir}" >/dev/null 2>&1 || true
	return "${rc}"
}

fss_white_domain_sig() {
	local wf="$1" sorted="$2"
	[ -f "${wf}" ] && [ -r "${wf}" ] || return 1
	if [ -s "${wf}" ]; then
		LC_ALL=C sort -u "${wf}" > "${sorted}" || return 1
		fss_content_signature < "${sorted}"
	else
		echo "empty"
	fi
}

fss_record_white_domain_baseline() {
	local sig_file="${FSS_WHITE_DOMAIN_SIG_FILE:-/tmp/fss_white_domain.sig}"
	local work="" rc=0
	work="$(fss_mktemp_dir fss_white_sig "$(dirname "${sig_file}")")" || return 1
	fss_white_domain_sig "$1" "${work}/sorted" > "${work}/signature" &&
		mv -f "${work}/signature" "${sig_file}" || rc=1
	rm -rf "${work}"
	return "${rc}"
}

reconcile_fail_closed_ipsets() {
	# 彻底解耦静态来源与 ChinaDNS 动态域名来源：
	# 1) 纯静态集合 ignlist* / black_static* / white_static* 全部通过临时集合 + ipset swap 原子重建：
	#    手填黑/白名单 IP 删除或节点切换后 100% 立即生效，绝不误删 black_list* 中同名 IP 的 ChinaDNS 动态映射；
	# 2) 动态白名单集合 white_list*（仅归 ChinaDNS 白名单域名写入）：跟踪 /tmp/white_list.txt 内容签名，
	#    若白名单域名发生变化（例如删除某白名单域名），在 FSS_FC_GUARD 保护下原子 swap 清空动态 white_list*，
	#    清除已删除白名单域名的残留 IP（Fail-Closed 方向，不伤静态 white_static* 且不放行直连）；
	# 3) 动态黑名单 black_list* 及 gfwlist* / chnlist* / router* 保持不断档，不因静态变更清空；
	# 4) 任一步骤失败立即返回非零，保留保护链并中止后续步骤。
	local rule_exit_addrs=""
	if type fss_shunt_ipv6_rule_server_addrs >/dev/null 2>&1; then
		rule_exit_addrs="$(fss_shunt_ipv6_rule_server_addrs)" || return 1
	fi
	local white_domain_file="${FSS_WHITE_DOMAIN_FILE:-/tmp/white_list.txt}"
	local white_sig_file="${FSS_WHITE_DOMAIN_SIG_FILE:-/tmp/fss_white_domain.sig}"
	local tmp_dir=""
	tmp_dir="$(fss_mktemp_dir fss_reconcile "$(dirname "${white_sig_file}")")" || return 1
	local cur_black_v4="${tmp_dir}/black.v4"
	local cur_black_v6="${tmp_dir}/black.v6"
	local cur_white_v4="${tmp_dir}/white.v4"
	local cur_white_v6="${tmp_dir}/white.v6"
	local prev_white_sig=""
	local cur_white_sig=""
	local reset_dynamic_white="0"

	fss_collect_current_static_ip_lists "${cur_black_v4}" "${cur_black_v6}" "${cur_white_v4}" "${cur_white_v6}" || {
		rm -rf "${tmp_dir}"
		return 1
	}

	fss_white_domain_sig "${white_domain_file}" "${tmp_dir}/sorted" > "${tmp_dir}/signature" &&
		read -r cur_white_sig < "${tmp_dir}/signature" && [ -n "${cur_white_sig}" ] || {
		rm -rf "${tmp_dir}"
		return 1
	}
	[ -f "${white_sig_file}" ] && prev_white_sig="$(sed -n '1p' "${white_sig_file}" 2>/dev/null)"
	local legacy_white4="${FSS_STATIC_WHITE_SNAP_V4:-/tmp/fss_static_white_ips.v4}"
	local legacy_white6="${FSS_STATIC_WHITE_SNAP_V6:-/tmp/fss_static_white_ips.v6}"
	if [ -f "${legacy_white4}" ] || [ -f "${legacy_white6}" ]; then
		reset_dynamic_white="1"
	fi
	if [ "${prev_white_sig}" != "${cur_white_sig}" ]; then
		reset_dynamic_white="1"
	fi

	if ! (
		ign4="$(fss_static_ignlist_v4)" || exit 1
		ign6="$(fss_static_ignlist_v6)" || exit 1
		fss_decode_static_ip_list --plain "${ign4}
${ign6}
${rule_exit_addrs}" "ignlist" "1" > "${tmp_dir}/ign" || exit 1
		sed '/:/d' "${tmp_dir}/ign" > "${tmp_dir}/ign4" || exit 1
		sed '/:/!d' "${tmp_dir}/ign" > "${tmp_dir}/ign6" || exit 1
		fss_stage_static_set ignlist ignlist_fc_tmp "${tmp_dir}/ign4" || exit 1
		fss_stage_static_set ignlist6 ignlist6_fc_tmp "${tmp_dir}/ign6" || exit 1
		fss_stage_static_set black_static black_static_fc_tmp "${cur_black_v4}" || exit 1
		fss_stage_static_set black_static6 black_static6_fc_tmp "${cur_black_v6}" || exit 1
		fss_stage_static_set white_static white_static_fc_tmp "${cur_white_v4}" || exit 1
		fss_stage_static_set white_static6 white_static6_fc_tmp "${cur_white_v6}" || exit 1
		if [ "${reset_dynamic_white}" = "1" ]; then
			echo "create white_list nethash -exist" || exit 1
			echo "create white_list_dyn_tmp nethash -exist" || exit 1
			echo "flush white_list_dyn_tmp" || exit 1

			echo "create white_list6 nethash family inet6 -exist" || exit 1
			echo "create white_list6_dyn_tmp nethash family inet6 -exist" || exit 1
			echo "flush white_list6_dyn_tmp" || exit 1
		fi

		echo "COMMIT" || exit 1
	) > "${tmp_dir}/restore"; then
		rm -rf "${tmp_dir}"
		return 1
	fi
	set -- ignlist:ignlist_fc_tmp ignlist6:ignlist6_fc_tmp \
		black_static:black_static_fc_tmp black_static6:black_static6_fc_tmp \
		white_static:white_static_fc_tmp white_static6:white_static6_fc_tmp
	if [ "${reset_dynamic_white}" = "1" ]; then
		set -- "$@" white_list:white_list_dyn_tmp white_list6:white_list6_dyn_tmp
	fi
	if ! fss_commit_staged_ipsets "${tmp_dir}/restore" "$@"; then
		rm -rf "${tmp_dir}" >/dev/null 2>&1 || true
		return 1
	fi

	rm -f "${legacy_white4}" "${legacy_white6}" || return 1
	mv -f "${tmp_dir}/signature" "${white_sig_file}" || { rm -rf "${tmp_dir}"; return 1; }
	rm -rf "${tmp_dir}" >/dev/null 2>&1 || true

	if type add_wan_bypass_ips_to_ignlist >/dev/null 2>&1; then
		add_wan_bypass_ips_to_ignlist || return 1
	fi
	add_current_server_ip_to_ignlist "${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}" || return 1
	return 0
}

shunt_hot_restart_eligible() {
	[ "${ss_basic_status}" = "1" ] || return 1
	[ "${ss_basic_mode}" = "7" ] || return 1
	[ "${ss_basic_shunt_hot_reload}" = "1" ] || return 1
	[ -x "/koolshare/scripts/ss_shunt_hot_reload.sh" ] || return 1
	[ -s "/koolshare/ss/xray.json" ] || return 1
	ipv6_rule_policy_requires_restart && return 1
	# 节点保留域名时，切换解析策略不会改变 xray.json，已有连接仍沿用旧地址。
	read_ipv6_runtime_state || return 1
	[ "${FSS_IPV6_STATE_NODE_IPV4_ONLY}" = "${ss_basic_node_ipv4_only:-0}" ] || return 1
	pidof xray >/dev/null 2>&1 || return 1
	return 0
}

shunt_configs_equivalent() {
	local old_file="$1"
	local new_file="$2"
	local jq_bin=""
	local old_norm=""
	local new_norm=""

	[ -s "${old_file}" ] || return 1
	[ -s "${new_file}" ] || return 1
	if type fss_pick_jq_bin >/dev/null 2>&1; then
		jq_bin="$(fss_pick_jq_bin 2>/dev/null)"
	fi
	[ -n "${jq_bin}" ] || jq_bin="$(which jq 2>/dev/null)"
	if [ -n "${jq_bin}" ]; then
		old_norm="${old_file}.norm.$$"
		new_norm="${new_file}.norm.$$"
		"${jq_bin}" -S . "${old_file}" > "${old_norm}" 2>/dev/null || {
			rm -f "${old_norm}" "${new_norm}" >/dev/null 2>&1
			return 1
		}
		"${jq_bin}" -S . "${new_file}" > "${new_norm}" 2>/dev/null || {
			rm -f "${old_norm}" "${new_norm}" >/dev/null 2>&1
			return 1
		}
		cmp -s "${old_norm}" "${new_norm}"
		local ret=$?
		rm -f "${old_norm}" "${new_norm}" >/dev/null 2>&1
		return "${ret}"
	fi
	cmp -s "${old_file}" "${new_file}"
}

# ================================= ss start ==============================

init_current_node_server_state() {
	normalize_server_resolv_mode
	clear_current_node_server_ip
	resolve_current_node_server_meta
	fss_require_base_dns >/dev/null 2>&1 || true
	fss_airport_dns_override_load

	ss_basic_server_orig="${CURRENT_NODE_SERVER_HOST}"
	ss_basic_server="${CURRENT_NODE_SERVER_HOST}"

	if [ -n "${CURRENT_NODE_SERVER_HOST}" ]; then
		case "${ss_basic_type}_${ss_basic_v2ray_use_json}_${ss_basic_xray_use_json}" in
		3_1_*|4_*_1)
			fss_set_current_node_field_plain server "${CURRENT_NODE_SERVER_HOST}"
			;;
		esac
	fi

	case "${CURRENT_NODE_SERVER_IS_IP}" in
	0|1)
		CURRENT_NODE_SERVER_RESOLVED_IP="${CURRENT_NODE_SERVER_HOST}"
		CURRENT_NODE_SERVER_RESOLVED_HOST="${CURRENT_NODE_SERVER_HOST}"
		;;
	esac

	return 0
}

resolv_server_ip() {
	init_current_node_server_state
	refresh_node_direct_domain_file

	if [ -z "${ss_basic_server_orig}" ]; then
		return 1
	fi

	case "${CURRENT_NODE_SERVER_IS_IP}" in
	0|1)
		echo_date "检测到你的$(__get_type_abbr_name)服务器已经是IP格式：${ss_basic_server_orig}，跳过解析... "
		return 0
		;;
	esac

	echo_date "检测到你的$(__get_type_abbr_name)服务器：【${ss_basic_server_orig}】不是ip格式！"
	echo_date "当前使用【动态解析】模式，保留域名写入配置，并交由DNS方案中的直连上游解析。"
	return 0
}

# create shadowsocks config file...
creat_ssr_json() {
	if [ -z "${WEB_ACTION}" ]; then
		if [ -n "${WAN_ACTION}" ]; then
			echo_date "检测到网络拨号/开机触发启动，不创建$(__get_type_abbr_name)配置文件，使用上次的配置文件！"
			return 0
		fi
	else
		echo_date "创建$(__get_type_abbr_name)配置文件到${CONFIG_FILE}"
	fi

	cat >${CONFIG_FILE} <<-EOF
		{
		    "server":"${ss_basic_server}",
		    "server_port":${ss_basic_port},
		    "local_address":"$(if ipv6_proxy_enabled; then echo '::'; else echo '0.0.0.0'; fi)",
		    "local_port":3333,
		    "password":"${ss_basic_password}",
		    "timeout":600,
		    "protocol":"$ss_basic_rss_protocol",
		    "protocol_param":"$ss_basic_rss_protocol_param",
		    "obfs":"$ss_basic_rss_obfs",
		    "obfs_param":"$ss_basic_rss_obfs_param",
		    "method":"$ss_basic_method"
		}
	EOF
}

get_proxy_server_ip(){
	# 获取代理服务器ip地址
	# 在代理程序启动前获取，不一定是真实的代理服务器ip，比如中转节点
	if [ -n "${ss_real_server_ip}" ]; then
		return
	fi

	if [ -n "${CURRENT_NODE_SERVER_RESOLVED_IP}" ]; then
		__valid_ip46 "${CURRENT_NODE_SERVER_RESOLVED_IP}"
		if [ "$?" == "0" ]; then
			# ipv4
			ipset test chnroute ${CURRENT_NODE_SERVER_RESOLVED_IP} >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# ss服务器是国外IP
				ss_real_server_ip="${CURRENT_NODE_SERVER_RESOLVED_IP}"
				echo_date "检测到节点服务器的ip地址为：${CURRENT_NODE_SERVER_RESOLVED_IP}，是国外IP"
			else
				# ss服务器是国内ip （可能用了国内中转）
				ss_real_server_ip=""
				echo_date "检测到代理服务器的ip地址为：${CURRENT_NODE_SERVER_RESOLVED_IP}，是国内IP，可能是国内中转节点！"
			fi
		elif [ "$?" == "1" ]; then
			# ipv6
			ipset test chnroute6 ${CURRENT_NODE_SERVER_RESOLVED_IP} >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# ss服务器是国外IP
				ss_real_server_ip="${CURRENT_NODE_SERVER_RESOLVED_IP}"
				echo_date "检测到节点服务器的ip地址为：${CURRENT_NODE_SERVER_RESOLVED_IP}，是国外IP"
			else
				# ss服务器是国内ip （可能用了国内中转）
				ss_real_server_ip=""
				echo_date "检测到代理服务器的ip地址为：${CURRENT_NODE_SERVER_RESOLVED_IP}，是国内IP，可能是国内中转节点！"
			fi
		else
			# 不是ip
			ss_real_server_ip=""
		fi
	else
		# ss服务器可能是域名且没有正确解析
		ss_real_server_ip=""
	fi
}

start_ssr_local() {
	if [ -n "$(ps|grep rss-local|grep 23456)" ];then
		return
	fi

	echo_date "开启ssr-local，提供socks5代理端口：23456"
	run_bg rss-local -b 127.0.0.1 -l 23456 -c ${CONFIG_FILE} -u -f /var/run/ssrlocal.pid
	detect_running_status rss-local "/var/run/ssrlocal.pid"
}

dbus_dset(){
	# set key when value exist, delete when empty
	if [ -n "$2" ];then
		dbus set $1=$2
	else
		dbus remove $1
	fi
}

dbus_eset(){
	# set key when value exist
	if [ -n "$2" ];then
		dbus set $1=$2
	fi
}

prepare_shunt_ipv6_ingress() {
	FSS_SHUNT_IPV6_INGRESS_ACTIVE=""
	[ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ -s "${FSS_SHUNT_RUNTIME_IPV6_FILE:-}" ] || return 0
	# Waiting still needs the explicit CIDRs and cached AAAA addresses in the reject chain.
	[ "${FSS_IPV6_RUNTIME_MODE:-}" != "reject_fw" ] || [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] || return 0
	local stage="${FSS_SHUNT_RUNTIME_DIR}/ingress6.restore.$$"
	(
		printf '%s\n' 'create fss_shunt_rule6 hash:net family inet6' 'create fss_shunt_rule6_tmp hash:net family inet6' 'flush fss_shunt_rule6_tmp'
		fss_shunt_emit_ipv6_ingress_cidrs || exit 1
		printf '%s\n' 'create fss_shunt_dns_net6 hash:net family inet6 timeout 300'
		# Preserve cached addresses from the earlier hash:ip set until the firewall switches over.
		ipset save fss_shunt_dns6 2>/dev/null | awk '
			$1 == "add" && $2 == "fss_shunt_dns6" && $4 == "timeout" && $5 ~ /^[0-9]+$/ {
				printf "add fss_shunt_dns_net6 %s timeout %d\n", $3, ($5 > 0 ? $5 : 1)
			}'
		printf '%s\n' 'COMMIT'
	) > "${stage}" && ipset -R -! < "${stage}" >/dev/null 2>&1
	local result=$?
	rm -f "${stage}"
	[ "${result}" = "0" ] || return 1
	FSS_SHUNT_IPV6_INGRESS_ACTIVE=1
}

commit_shunt_ipv6_ingress() {
	printf '%s\n' 'swap fss_shunt_rule6_tmp fss_shunt_rule6' 'destroy fss_shunt_rule6_tmp' 'COMMIT' |
		ipset -R >/dev/null 2>&1 || return 1
	ipset -X fss_shunt_dns6 >/dev/null 2>&1 || true
}

prepare_shunt_ipv6_dns_filter() {
	FSS_SHUNT_DNS_FILTER_ACTIVE=""
	FSS_SHUNT_DNS_UPSTREAM_PORT=""
	[ "${ss_basic_mode:-}" = "7" ] && [ "${ss_basic_proxy_ipv6:-0}" = "1" ] || return 0
	fss_require_shunt_lib >/dev/null 2>&1 || return 1
	# Consume the policy generated with the installed Xray configuration.
	[ -s "${FSS_SHUNT_DNS_IPV6_FILE}" ] || return 0
	[ "${FSS_IPV6_RUNTIME_MODE:-}" != "reject_fw" ] || [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] || return 0
	if ! run fss-dns-filter -rules "${FSS_SHUNT_DNS_IPV6_FILE}" -check; then
		echo_date "错误：无法加载分流 IPv6 DNS 过滤规则。"
		return 1
	fi
	# Reserve the public DNS and proxy listeners even before they have started.
	FSS_SHUNT_DNS_UPSTREAM_PORT="$(get_avail_ports 10 | awk '$1 >= 2000 && $1 <= 65000 && $1 !~ /^(2051|2052|2055|2056|3333|3334|7913|10085|23456)$/ {print; exit}')"
	if [ -z "${FSS_SHUNT_DNS_UPSTREAM_PORT}" ]; then
		echo_date "错误：无法为分流 IPv6 DNS 上游选择空闲端口。"
		return 1
	fi
	FSS_SHUNT_DNS_FILTER_ACTIVE=1
}

start_shunt_ipv6_dns_filter() {
	[ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-}" = "1" ] || return 0
	local port=7913
	[ "${ss_basic_dns_serverx}" = "1" ] && port=53
	run_bg fss-dns-filter -rules "${FSS_SHUNT_DNS_IPV6_FILE}" -listen "[::]:${port}" \
		-upstream "127.0.0.1:${FSS_SHUNT_DNS_UPSTREAM_PORT}" -ingress-ready "${FSS_SHUNT_DNS_READY_FILE}"
	if ! detect_running_status3 "fss-dns-filter" "${port}" "0" "1" "both" "::" "return"; then
		killall fss-dns-filter >/dev/null 2>&1 || true
		return 1
	fi
}

fss_fp_dir() {
	printf '%s\n' "${FSS_FP_DIR:-/var/run/fss_fp}"
}

fss_fp_hash_stdin() {
	local sig=""
	if type fss_content_signature >/dev/null 2>&1; then
		sig="$(fss_content_signature 2>/dev/null)" || sig=""
	elif type cksum >/dev/null 2>&1; then
		sig="$(cksum 2>/dev/null | awk 'NF>=2 {print $1 ":" $2}')" || sig=""
	elif type md5sum >/dev/null 2>&1; then
		sig="$(md5sum 2>/dev/null | awk 'NF>=1 {print "md5:" $1}')" || sig=""
	else
		return 1
	fi
	[ -n "${sig}" ] || return 1
	printf '%s\n' "${sig}"
}

fss_fp_file_sig() {
	local path="$1"
	if [ ! -f "${path}" ] || [ ! -r "${path}" ]; then
		printf 'missing\n'
		return 0
	fi
	fss_fp_hash_stdin < "${path}"
}

fss_fp_read() {
	local name="$1"
	local fp_file="$(fss_fp_dir)/${name}.fp"
	[ -s "${fp_file}" ] || return 1
	local val=""
	IFS= read -r val < "${fp_file}" 2>/dev/null || return 1
	[ -n "${val}" ] || return 1
	printf '%s\n' "${val}"
}

fss_fp_matches() {
	local cand="$1"
	local prev="$2"
	[ -n "${cand}" ] && [ -n "${prev}" ] && [ "${cand}" = "${prev}" ]
}

fss_fp_publish() {
	local name="$1"
	local sig="$2"
	[ -n "${name}" ] && [ -n "${sig}" ] || return 1
	local dir="$(fss_fp_dir)"
	local tmp_dir=""
	mkdir -p "${dir}" >/dev/null 2>&1 || return 1
	if type fss_fw_batch_mktemp_dir >/dev/null 2>&1; then
		tmp_dir="$(fss_fw_batch_mktemp_dir)" || return 1
	elif type fss_mktemp_dir >/dev/null 2>&1; then
		tmp_dir="$(fss_mktemp_dir fss_fp)" || return 1
	else
		tmp_dir="${dir}/.tmp.$$"
		(umask 077 && mkdir -p "${tmp_dir}") >/dev/null 2>&1 || return 1
	fi
	if ! printf '%s\n' "${sig}" > "${tmp_dir}/${name}.fp" 2>/dev/null || ! mv -f "${tmp_dir}/${name}.fp" "${dir}/${name}.fp" 2>/dev/null; then
		rm -rf "${tmp_dir}" >/dev/null 2>&1 || true
		return 1
	fi
	rm -rf "${tmp_dir}" >/dev/null 2>&1 || true
	return 0
}

fss_fp_clear() {
	local name="$1"
	rm -f "$(fss_fp_dir)/${name}.fp" >/dev/null 2>&1 || true
}

fss_fp_clear_all() {
	rm -rf "$(fss_fp_dir)" >/dev/null 2>&1 || true
}

fss_fp_dnsmasq_main_sig() {
	local etc_conf="${FSS_ETC_DNSMASQ_CONF:-/etc/dnsmasq.conf}"
	local postconf_src="${FSS_DNSMASQ_POSTCONF_SRC:-/koolshare/ss/rules/dnsmasq.postconf}"
	local custom_conf="${FSS_DNSMASQ_CUSTOM_CONF:-/tmp/custom.conf}"
	local conf_add="${FSS_DNSMASQ_CONF_ADD:-/jffs/configs/dnsmasq.conf.add}"
	local postconf_link="${FSS_DNSMASQ_POSTCONF_LINK:-/jffs/scripts/dnsmasq.postconf}"
	local sdn_link="${FSS_DNSMASQ_SDN_POSTCONF_LINK:-/jffs/scripts/dnsmasq-sdn.postconf}"
	local custom_link="${FSS_DNSMASQ_CUSTOM_LINK:-/jffs/configs/dnsmasq.d/custom.conf}"
	local conf_dir="${FSS_DNSMASQ_CONF_DIR:-/jffs/configs/dnsmasq.d}"
	local s_main="" s_post="" s_cust="" s_add="" s_dir="missing"
	s_main="$(fss_fp_file_sig "${etc_conf}")" || return 1
	s_post="$(fss_fp_file_sig "${postconf_src}")" || return 1
	s_cust="$(fss_fp_file_sig "${custom_conf}")" || return 1
	s_add="$(fss_fp_file_sig "${conf_add}")" || return 1
	if [ -d "${conf_dir}" ]; then
		local _d_ent="" _d_sig=""
		s_dir="$(
			for _d_ent in "${conf_dir}"/*; do
				[ -f "${_d_ent}" ] || continue
				_d_sig="$(fss_fp_file_sig "${_d_ent}")" || exit 1
				printf '%s=%s\n' "${_d_ent##*/}" "${_d_sig}"
			done | LC_ALL=C sort | fss_fp_hash_stdin
		)" || return 1
	fi
	{
		printf 'v=1\n'
		printf 'dns_serverx=%s\n' "${ss_basic_dns_serverx:-0}"
		printf 'dns_plan=%s\n' "${ss_basic_dns_plan:-1}"
		printf 'dns_local_cache=%s\n' "$(nvram get dns_local_cache 2>/dev/null || true)"
		printf 'main=%s\n' "${s_main}"
		printf 'postconf=%s\n' "${s_post}"
		printf 'custom=%s\n' "${s_cust}"
		printf 'conf_add=%s\n' "${s_add}"
		printf 'conf_dir=%s\n' "${s_dir}"
		printf 'postconf_link=%s\n' "$([ -e "${postconf_link}" ] && echo 1 || echo 0)"
		printf 'sdn_link=%s\n' "$([ -e "${sdn_link}" ] && echo 1 || echo 0)"
		printf 'custom_link=%s\n' "$([ -e "${custom_link}" ] && echo 1 || echo 0)"
	} | fss_fp_hash_stdin
}

fss_fp_dnsmasq_hosts_sig() {
	local h1="${FSS_ETC_HOSTS:-/etc/hosts}"
	local h2="${FSS_ETC_HOSTS_DNSMASQ:-/etc/hosts.dnsmasq}"
	local s_h1="" s_h2=""
	s_h1="$(fss_fp_file_sig "${h1}")" || return 1
	s_h2="$(fss_fp_file_sig "${h2}")" || return 1
	printf 'hosts=%s\nhosts_dnsmasq=%s\n' "${s_h1}" "${s_h2}" | fss_fp_hash_stdin
}

fss_fp_dnsmasq_runtime_ok() {
	local max_tries="${1:-1}"
	local postconf_link="${FSS_DNSMASQ_POSTCONF_LINK:-/jffs/scripts/dnsmasq.postconf}"
	local resolv_conf="${FSS_ETC_RESOLV_CONF:-/etc/resolv.conf}"
	case "${max_tries}" in
	''|*[!0-9]*|0) max_tries=1 ;;
	esac
	if [ "${max_tries}" -gt 5 ] && ! type usleep >/dev/null 2>&1; then
		max_tries=5
	fi
	local _try=0 _ok=0
	while [ "${_try}" -lt "${max_tries}" ]; do
		_ok=1
		[ -n "$(pidof dnsmasq 2>/dev/null)" ] || _ok=0
		[ "${_ok}" = "1" ] && { [ -e "${postconf_link}" ] || _ok=0; }
		[ "${_ok}" = "1" ] && { grep -Fq "127.0.0.1" "${resolv_conf}" 2>/dev/null || _ok=0; }
		if [ "${_ok}" = "1" ] && [ "${ss_basic_dns_serverx:-0}" = "0" ]; then
			if type detect_running_status3 >/dev/null 2>&1; then
				detect_running_status3 dnsmasq 53 0 1 udp "" "return" >/dev/null 2>&1 || _ok=0
			elif type netstat >/dev/null 2>&1; then
				netstat -nlp 2>/dev/null | grep -E '^udp[6]?[[:space:]].*:53[[:space:]]' | grep -Fq "dnsmasq" || _ok=0
			fi
		fi
		[ "${_ok}" = "1" ] && return 0
		_try=$((_try + 1))
		[ "${_try}" -lt "${max_tries}" ] && { usleep 250000 2>/dev/null || sleep 1; }
	done
	return 1
}

fss_fp_chnroute_sig() {
	local family="$1"
	local src_file="$2"
	local rules_json="${FSS_RULES_JSON_FILE:-/koolshare/ss/rules/rules.json.js}"
	[ -r "${src_file}" ] || return 1
	local s_rules="" s_src="" cnt=""
	s_rules="$(fss_fp_file_sig "${rules_json}")" || return 1
	s_src="$(fss_fp_file_sig "${src_file}")" || return 1
	cnt="$(wc -l < "${src_file}" 2>/dev/null | tr -d ' ')" || cnt="0"
	{
		printf 'v=1\n'
		printf 'family=%s\n' "${family}"
		printf 'mode=%s\n' "${ss_basic_mode:-2}"
		printf 'src_path=%s\n' "${src_file}"
		printf 'rules_json=%s\n' "${s_rules}"
		printf 'src_sig=%s\n' "${s_src}"
		printf 'lines=%s\n' "${cnt}"
	} | fss_fp_hash_stdin
}

fss_fp_chnroute_members_sig() {
	local set_name="$1"
	local raw=""
	if raw="$(ipset save "${set_name}" </dev/null 2>/dev/null)" && [ -n "${raw}" ]; then
		printf '%s\n' "${raw}" | awk '$1 == "add" && NF >= 3 {sub(/\r$/, "", $3); print $3}' | LC_ALL=C sort -u | fss_fp_hash_stdin
		return $?
	fi
	if raw="$(ipset list "${set_name}" </dev/null 2>/dev/null)" && [ -n "${raw}" ]; then
		printf '%s\n' "${raw}" | awk 'in_m && $1 != "" {sub(/\r$/, "", $1); print $1} /^Members:/ {in_m=1}' | LC_ALL=C sort -u | fss_fp_hash_stdin
		return $?
	fi
	return 1
}

fss_fp_chnroute_runtime_ok() {
	local set_name="$1"
	local family="$2"
	local expected_entries="$3"
	local expected_members_sig="$4"
	local meta="" actual_entries="" actual_msig=""
	[ -n "${expected_entries}" ] && [ -n "${expected_members_sig}" ] || return 1
	case "${expected_entries}" in
	''|*[!0-9]*) return 1 ;;
	esac
	meta="$(ipset list -t "${set_name}" </dev/null 2>/dev/null)" || return 1
	printf '%s\n' "${meta}" | grep -Eq '^Type: (hash:net|nethash)$' || return 1
	printf '%s\n' "${meta}" | grep -Eq "^Header:.*family ${family}([[:space:]]|$)" || return 1
	actual_entries="$(printf '%s\n' "${meta}" | awk '/^Number of entries:/ {print $4; exit}')"
	case "${actual_entries}" in
	''|*[!0-9]*) return 1 ;;
	esac
	[ "${actual_entries}" -gt 0 ] || return 1
	[ "${actual_entries}" = "${expected_entries}" ] || return 1
	actual_msig="$(fss_fp_chnroute_members_sig "${set_name}" 2>/dev/null)" || return 1
	fss_fp_matches "${actual_msig}" "${expected_members_sig}" || return 1
	return 0
}

fss_fp_clear_xray() {
	fss_fp_clear xray
	fss_fp_clear xray_json
	fss_fp_clear xray_proc_id
}

fss_fp_proc_identity() {
	local pid="$1"
	local proc_root="${FSS_PROC_ROOT:-/proc}"
	[ -n "${pid}" ] || return 1
	case "${pid}" in
	''|*[!0-9]*) return 1 ;;
	esac
	local st_val="" cmd_sig=""
	if [ -r "${proc_root}/${pid}/stat" ]; then
		st_val="$(awk -F')' '{split($NF, a, " "); print a[20]}' "${proc_root}/${pid}/stat" 2>/dev/null || true)"
	fi
	if [ -r "${proc_root}/${pid}/cmdline" ]; then
		cmd_sig="$(tr '\0' ' ' < "${proc_root}/${pid}/cmdline" 2>/dev/null | fss_fp_hash_stdin 2>/dev/null || true)"
	fi
	printf '%s:%s:%s\n' "${pid}" "${st_val}" "${cmd_sig}"
}

fss_fp_xray_input_sig() {
	local xray_json="${1:-${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}}"
	local xray_bin="${XRAY_BIN:-/koolshare/bin/xray}"
	local obfs_script="${FSS_OBFS_START_SCRIPT:-/koolshare/ss/start-obfs.sh}"
	[ -s "${xray_json}" ] || return 1
	local s_json="" s_obfs="" xver="" relays="" memlim="" asset_dir=""
	s_json="$(fss_fp_file_sig "${xray_json}")" || return 1
	s_obfs="$(fss_fp_file_sig "${obfs_script}")" || return 1
	if [ -x "${xray_bin}" ]; then
		xver="$("${xray_bin}" version 2>/dev/null | head -n1 || true)"
	fi
	if type iter_dns_udp_relay_targets >/dev/null 2>&1; then
		relays="$(iter_dns_udp_relay_targets 2>/dev/null | tr '\n' ',' || true)"
	fi
	if type fss_xray_gomemlimit >/dev/null 2>&1; then
		memlim="$(fss_xray_gomemlimit 2>/dev/null || true)"
	fi
	if [ "${ss_basic_mode:-2}" = "7" ] && type fss_shunt_xray_asset_dir >/dev/null 2>&1; then
		asset_dir="$(fss_shunt_xray_asset_dir 2>/dev/null || true)"
	fi
	{
		printf 'v=1\n'
		printf 'xray_ver=%s\n' "${xver}"
		printf 'mode=%s\n' "${ss_basic_mode:-2}"
		printf 'type=%s\n' "${ss_basic_type:-4}"
		printf 'node=%s\n' "${ssconf_basic_node:-}"
		printf 'tfo=%s\n' "${ss_basic_tfo:-0}"
		printf 'udp=%s:%s\n' "${ss_basic_udpall:-0}" "${ss_basic_udpoff:-1}"
		printf 'ss_obfs=%s:%s:%s\n' "${ss_basic_ss_obfs:-0}" "${ss_basic_ss_obfs_host:-}" "${s_obfs}"
		printf 'node_ipv4_only=%s\n' "${ss_basic_node_ipv4_only:-0}"
		printf 'proxy_ipv6=%s\n' "${ss_basic_proxy_ipv6:-0}"
		printf 'ipv6_rt=%s\n' "${FSS_IPV6_RUNTIME_MODE:-disabled}"
		printf 'ipv6_out=%s\n' "${ss_basic_proxy_ipv6_outbound:-follow}"
		printf 'ipv6_prio=%s\n' "${ss_basic_proxy_ipv6_priority:-override}"
		printf 'shunt_ingress=%s\n' "${ss_basic_shunt_ingress_mode:-}"
		printf 'webrtc=%s:%s\n' "${ss_basic_block_webrtc:-0}" "${ss_basic_block_webrtc_action:-reject}"
		printf 'wan_ip=%s\n' "${WAN_IPADDR:-}"
		printf 'relays=%s\n' "${relays}"
		printf 'memlim=%s\n' "${memlim}"
		printf 'asset_dir=%s\n' "${asset_dir}"
		printf 'hot_switch=%s\n' "${ss_basic_xray_node_hot_switch:-0}"
		printf 'json_sig=%s\n' "${s_json}"
	} | fss_fp_hash_stdin
}

fss_fp_xray_ports_ok() {
	local _fp_x_conf="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
	[ -n "$(pidof xray 2>/dev/null || true)" ] || return 1
	if [ "${ss_basic_mode:-2}" != "7" ] && [ "${ss_basic_type:-4}" = "0" ] && [ "${ss_basic_ss_obfs:-0}" = "tls" ]; then
		[ -n "$(pidof obfs-local 2>/dev/null)" ] || return 1
	fi
	if type detect_running_status3 >/dev/null 2>&1; then
		detect_running_status3 xray 23456 0 1 tcp "" "return" >/dev/null 2>&1 || return 1
		detect_running_status3 xray 3333 0 1 tcp "" "return" >/dev/null 2>&1 || return 1
		if [ -s "${_fp_x_conf}" ] && grep -q '"tag"[[:space:]]*:[[:space:]]*"api-in"' "${_fp_x_conf}" 2>/dev/null; then
			local _fp_api_check_ok="1"
			if type jq >/dev/null 2>&1; then
				jq -e 'any(.inbounds[]?; .tag == "api-in" and .port == 10085)' "${_fp_x_conf}" >/dev/null 2>&1 || _fp_api_check_ok="0"
			fi
			if [ "${_fp_api_check_ok}" = "1" ]; then
				detect_running_status3 xray 10085 0 1 tcp "" "return" >/dev/null 2>&1 || return 1
			fi
		fi
		if type ipv6_proxy_uses_dedicated_port >/dev/null 2>&1 && ipv6_proxy_uses_dedicated_port; then
			detect_running_status3 xray 3334 0 1 tcp "" "return" >/dev/null 2>&1 || return 1
		fi
	fi
	return 0
}

fss_fp_xray_runtime_ok() {
	local xray_json="${1:-${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}}"
	local xpids="" xpid="" cur_proc="" pub_proc=""
	xpids="$(pidof xray 2>/dev/null || true)"
	xpid="$(printf '%s\n' "${xpids}" | awk 'NF == 1 {print $1}')"
	[ -n "${xpid}" ] || return 1
	[ -s "${xray_json}" ] || return 1
	cur_proc="$(fss_fp_proc_identity "${xpid}" 2>/dev/null)" || return 1
	pub_proc="$(fss_fp_read xray_proc_id 2>/dev/null)" || return 1
	fss_fp_matches "${cur_proc}" "${pub_proc}" || return 1
	local cur_jsig="" pub_jsig=""
	cur_jsig="$(fss_fp_file_sig "${xray_json}")" || return 1
	pub_jsig="$(fss_fp_read xray_json)" || return 1
	fss_fp_matches "${cur_jsig}" "${pub_jsig}" || return 1
	fss_fp_xray_ports_ok || return 1
	return 0
}

fss_fp_airport_dns_sig() {
	local dns_plan_runtime="$1"
	local ap_sigs="" ap_id="" ap_f="" udp_relay_ok="0"
	if type proxy_core_supports_udp_dns_relay >/dev/null 2>&1; then
		proxy_core_supports_udp_dns_relay && udp_relay_ok="1"
	elif type proxy_core_supports_udp >/dev/null 2>&1; then
		proxy_core_supports_udp && udp_relay_ok="1"
	fi
	if type fss_airport_special_iter_active_tsv >/dev/null 2>&1; then
		while IFS="$(printf '\037')" read -r ap_id _ap_lbl _ap_plan; do
			[ -n "${ap_id}" ] || continue
			local c_sig="missing" d_sig="missing" h_sig="missing"
			if type fss_airport_special_conf_signature >/dev/null 2>&1; then
				c_sig="$(fss_airport_special_conf_signature "${ap_id}" 2>/dev/null || echo missing)"
			fi
			if type fss_airport_special_runtime_domain_file >/dev/null 2>&1; then
				ap_f="$(fss_airport_special_runtime_domain_file "${ap_id}" 2>/dev/null || true)"
				[ -n "${ap_f}" ] && d_sig="$(fss_fp_file_sig "${ap_f}" || echo err)"
			fi
			if type fss_airport_special_runtime_dns_file >/dev/null 2>&1; then
				ap_f="$(fss_airport_special_runtime_dns_file "${ap_id}" 2>/dev/null || true)"
				[ -n "${ap_f}" ] && h_sig="$(fss_fp_file_sig "${ap_f}" || echo err)"
			fi
			ap_sigs="${ap_sigs}${ap_id}=${c_sig}:${d_sig}:${h_sig};"
		done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
		EOF
	fi
	local s_nd="" s_noip="" s_hosts="" s_hdns="" s_chn="" s_gfw="" s_wl="" s_bl="" s_fpol="" s_rot="" s_shunt_p="" s_blk_tmp="" s_blk_rule="" s_wl_ip=""
	s_nd="$(fss_fp_file_sig "${FSS_NODE_DOMAINS_FILE:-/tmp/ss_node_domains.txt}")" || return 1
	s_noip="$(fss_fp_file_sig "${FSS_SMARTDNS_NOIPSET_FILE:-/tmp/smartdns_chnlist_noipset.txt}")" || return 1
	s_hosts="$(fss_fp_file_sig "${FSS_ETC_HOSTS:-/etc/hosts}")" || return 1
	s_hdns="$(fss_fp_file_sig "${FSS_ETC_HOSTS_DNSMASQ:-/etc/hosts.dnsmasq}")" || return 1
	s_chn="$(fss_fp_file_sig "${FSS_TMP_CHNLIST_FILE:-/tmp/chnlist.txt}")" || return 1
	s_gfw="$(fss_fp_file_sig "${FSS_TMP_GFWLIST_FILE:-/tmp/gfwlist.txt}")" || return 1
	s_wl="$(fss_fp_file_sig "${FSS_TMP_WHITELIST_FILE:-/tmp/white_list.txt}")" || return 1
	s_bl="$(fss_fp_file_sig "${FSS_TMP_BLACKLIST_FILE:-/tmp/black_list.txt}")" || return 1
	s_fpol="$(fss_fp_file_sig "${FSS_SHUNT_DNS_IPV6_FILE:-/tmp/fss_shunt_dns_ipv6.rules}")" || return 1
	s_rot="$(fss_fp_file_sig "${FSS_DNS_RULES_DIR:-/koolshare/ss/rules}/rotlist.txt")" || return 1
	s_shunt_p="$(fss_fp_file_sig "${FSS_SHUNT_RUNTIME_PROXY_DOMAINS_FILE:-/tmp/fss_shunt_proxy_domains.txt}")" || return 1
	s_blk_tmp="$(fss_fp_file_sig "${FSS_TMP_BLOCKLIST_FILE:-/tmp/block_list.txt}")" || return 1
	s_blk_rule="$(fss_fp_file_sig "${FSS_DNS_RULES_DIR:-/koolshare/ss/rules}/block_list.txt")" || return 1
	s_wl_ip="$(fss_fp_file_sig "${FSS_TMP_WHITELIST_IP_FILE:-/tmp/whitelist_ip.txt}")" || return 1
	local rt_mode="${ss_basic_mode:-2}"
	type get_runtime_proxy_mode >/dev/null 2>&1 && rt_mode="$(get_runtime_proxy_mode 2>/dev/null || echo "${ss_basic_mode:-2}")"
	local s_chn_r4="skip" s_chn_r6="skip"
	if [ "${dns_plan_runtime}" = "2" ] && [ "${rt_mode}" = "3" ]; then
		s_chn_r4="$(fss_fp_file_sig "${FSS_CHNROUTE4_FILE:-/koolshare/ss/rules/chnroute.txt}")" || return 1
		s_chn_r6="$(fss_fp_file_sig "${FSS_CHNROUTE6_FILE:-/koolshare/ss/rules/chnroute6.txt}")" || return 1
	fi
	local v6_allow_aaaa="0" v6_reject_fw="0"
	type ipv6_proxy_allows_proxy_aaaa >/dev/null 2>&1 && ipv6_proxy_allows_proxy_aaaa && v6_allow_aaaa="1"
	type ipv6_proxy_uses_reject_fw >/dev/null 2>&1 && ipv6_proxy_uses_reject_fw && v6_reject_fw="1"
	{
		printf 'v=1\n'
		printf 'plan=%s\n' "${dns_plan_runtime}"
		printf 'serverx=%s\n' "${ss_basic_dns_serverx:-0}"
		printf 'mode=%s:%s\n' "${ss_basic_mode:-2}" "${rt_mode}"
		printf 'type=%s\n' "${ss_basic_type:-4}"
		printf 'udp_relay=%s\n' "${udp_relay_ok}"
		printf 'node_ipv4_only=%s\n' "${ss_basic_node_ipv4_only:-0}"
		printf 'ipv6_rt=%s:%s:%s:%s:%s\n' "${FSS_IPV6_RUNTIME_MODE:-disabled}" "${FSS_IPV6_WAIT_STATE:-}" "${INTERNET6:-0}" "${v6_allow_aaaa}" "${v6_reject_fw}"
		printf 'block_resov=%s\n' "${ss_basic_block_resov:-0}"
		printf 'filter=%s:%s\n' "${FSS_SHUNT_DNS_FILTER_ACTIVE:-0}" "${s_fpol}"
		printf 'ap_cur=%s:%s:%s\n' "${AIRPORT_DNS_CURRENT_MATCHED:-0}" "${AIRPORT_DNS_AIRPORT_IDENTITY:-}" "${AIRPORT_DNS_PREFERRED_PLAN:-}"
		printf 'ap_sigs=%s\n' "${ap_sigs}"
		printf 'nd=%s\nnoip=%s\nhosts=%s\nhdns=%s\n' "${s_nd}" "${s_noip}" "${s_hosts}" "${s_hdns}"
		printf 'lists=%s:%s:%s:%s:%s:%s:%s:%s:%s:%s:%s\n' "${s_chn}" "${s_gfw}" "${s_wl}" "${s_bl}" "${s_rot}" "${s_shunt_p}" "${s_blk_tmp}" "${s_blk_rule}" "${s_wl_ip}" "${s_chn_r4}" "${s_chn_r6}"
		set | grep -E '^(ss_basic_(chng|smrt|dns|airport_dns|shunt_dns|proxy_ipv6)|ss_wan_(black|white)_(domain|ip))' | LC_ALL=C sort
	} | fss_fp_hash_stdin
}

fss_fp_airport_dns_runtime_ok() {
	local dns_plan_runtime="$1"
	local proc="chinadns-ng"
	local conf_file="${FSS_CHNG_CONF_FILE:-/tmp/chinadns_ng.conf}"
	local listen_port="7913"
	local front_port="7913"
	local bind_addr="::"
	if [ "${dns_plan_runtime}" = "2" ]; then
		proc="smartdns"
		conf_file="${FSS_SMARTDNS_CONF_FILE:-/tmp/smartdns_fancyss.conf}"
	fi
	[ "${ss_basic_dns_serverx:-0}" = "1" ] && { listen_port="53"; front_port="53"; }
	if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-0}" = "1" ]; then
		local pub_uport=""
		pub_uport="$(fss_fp_read airport_dns_upstream_port 2>/dev/null || true)"
		[ -n "${pub_uport}" ] || pub_uport="${FSS_SHUNT_DNS_UPSTREAM_PORT}"
		[ -n "${pub_uport}" ] || return 1
		bind_addr="127.0.0.1"
		listen_port="${pub_uport}"
		[ -n "$(pidof fss-dns-filter 2>/dev/null)" ] || return 1
		detect_running_status3 "fss-dns-filter" "${front_port}" "0" "1" "both" "::" "return" >/dev/null 2>&1 || return 1
	fi
	[ -s "${conf_file}" ] || return 1
	local cur_csig="" pub_csig=""
	cur_csig="$(fss_fp_file_sig "${conf_file}")" || return 1
	pub_csig="$(fss_fp_read airport_dns_conf)" || return 1
	fss_fp_matches "${cur_csig}" "${pub_csig}" || return 1
	detect_running_status3 "${proc}" "${listen_port}" "0" "1" "both" "${bind_addr}" "return" >/dev/null 2>&1 || return 1
	return 0
}

start_dns_x(){
	prepare_shunt_ipv6_dns_filter || return 1
	fss_require_base_dns >/dev/null 2>&1 || true
	set_default "ss_basic_dns_plan" "1"
	set_default "ss_basic_dns_serverx" "0"
	local runtime_mode="$(get_runtime_proxy_mode)"
	local dns_plan_runtime="${ss_basic_dns_plan}"
	local special_smartdns_label=""
	local special_dns_hint=""
	if [ "${AIRPORT_DNS_CURRENT_MATCHED}" = "1" ] && [ "${AIRPORT_DNS_PREFERRED_PLAN}" = "smartdns" ];then
		if [ "${ss_basic_dns_plan}" = "2" ]; then
			special_dns_hint="ℹ️检测到机场【${AIRPORT_DNS_AIRPORT_LABEL:-${AIRPORT_DNS_AIRPORT_IDENTITY}}】需要专属节点DNS，当前使用smartdns方案。"
		else
			special_dns_hint="ℹ️检测到机场【${AIRPORT_DNS_AIRPORT_LABEL:-${AIRPORT_DNS_AIRPORT_IDENTITY}}】需要专属节点DNS，本次临时切换为smartdns方案。"
		fi
		dns_plan_runtime="2"
	else
		special_smartdns_label="$(fss_airport_special_active_labels_by_plan "smartdns" 2>/dev/null)"
		if [ -n "${special_smartdns_label}" ];then
			if [ "${ss_basic_dns_plan}" = "2" ]; then
				special_dns_hint="ℹ️检测到机场【${special_smartdns_label}】需要使用smartdns，当前已使用smartdns方案。"
			else
				special_dns_hint="ℹ️检测到机场【${special_smartdns_label}】需要使用smartdns，为保证使用节点和测速正常，将强制使用smartdns。"
			fi
			dns_plan_runtime="2"
		fi
	fi
	[ -n "${special_dns_hint}" ] && echo_date "${special_dns_hint}"
	local _fp_dns_cand=""
	if [ "${ss_basic_fp_reuse_airport_dns:-0}" = "1" ]; then
		_fp_dns_cand="$(fss_fp_airport_dns_sig "${dns_plan_runtime}" 2>/dev/null || true)"
		local _fp_dns_prev=""
		_fp_dns_prev="$(fss_fp_read airport_dns 2>/dev/null || true)"
		if fss_fp_matches "${_fp_dns_cand}" "${_fp_dns_prev}" && fss_fp_airport_dns_runtime_ok "${dns_plan_runtime}"; then
			if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-0}" = "1" ]; then
				local _fp_pub_uport=""
				_fp_pub_uport="$(fss_fp_read airport_dns_upstream_port 2>/dev/null || true)"
				[ -n "${_fp_pub_uport}" ] && FSS_SHUNT_DNS_UPSTREAM_PORT="${_fp_pub_uport}"
			fi
			echo_date "[fp-reuse] 机场/运行态 DNS 签名命中且 TCP/UDP 监听正常（plan=${dns_plan_runtime}），跳过重启。"
			return 0
		fi
		if [ -z "${_fp_dns_cand}" ]; then
			echo_date "[fp-reuse] 机场/运行态 DNS 无法生成签名（缺少校验工具），执行完整重建。"
		elif ! fss_fp_matches "${_fp_dns_cand}" "${_fp_dns_prev}"; then
			echo_date "[fp-reuse] 机场/运行态 DNS 输入签名变化，执行重建。"
		else
			echo_date "[fp-reuse] 机场/运行态 DNS 签名命中但运行态核验未通过，执行重建。"
		fi
		type stop_dns_process >/dev/null 2>&1 && stop_dns_process
	elif [ "${FSS_FP_DEFER_DNS_KILL:-0}" = "1" ]; then
		type stop_dns_process >/dev/null 2>&1 && stop_dns_process
		type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }
	else
		type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }
	fi
	if ! { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; };then
		local trust_udp_fallback=""
		local udp_dns_reason="不支持 UDP 代理"
		local n=""
		if proxy_core_supports_udp; then
			udp_dns_reason="不支持本地 UDP DNS 中继"
		fi
		if [ "${dns_plan_runtime}" = "1" ];then
			for n in 1 2 3
			do
				if [ "$(eval echo \$ss_basic_chng_trust_dns_${n}_chk)" = "1" ] && [ "$(get_dns_selected_net trust "${n}")" = "udp" ];then
					trust_udp_fallback="1"
				fi
			done
			if [ -n "${trust_udp_fallback}" ];then
				echo_date "⚠️检测到 $(proxy_core_udp_unsupported_name) ${udp_dns_reason}，chinadns-ng 的可信 UDP DNS 将不会写入运行配置。"
			fi
		elif [ "${dns_plan_runtime}" = "2" ];then
			if [ -n "$(smartdns_iter_gfw_udp_relays 2>/dev/null | sed -n '1p')" ];then
				echo_date "⚠️检测到 $(proxy_core_udp_unsupported_name) ${udp_dns_reason}，smartdns gfw 组中的 UDP DNS 将不会写入运行配置。"
			fi
		fi
	fi
	if [ "${dns_plan_runtime}" == "1" ];then
		# DNS分流模式和iptables分流需要匹配，不然效果不好，这里需要检测用户当前代理模式和当前DNS模式
		if [ "${runtime_mode}" == "1" ];then
			if [ "${ss_basic_chng}" == "2" ];then
				echo_date "⚠️警告：当前代理模式GFW黑名单与当前DNS模式：[国外优先]不匹配！"
				echo_date "🔁建议使用：[国内优先/智能判断]，本次自动将当前DNS模式改为：[国内优先]！"
				ss_basic_chng="1"
				dbus set ss_basic_chng="1"
			fi
		elif [ "${runtime_mode}" == "2" -o "${runtime_mode}" == "3" ];then
			if [ "${ss_basic_chng}" == "1" ];then
				echo_date "⚠️警告：当前代理模式与当前DNS模式：[国内优先]不匹配！"
				echo_date "🔁建议使用：[国外优先/智能判断]，本次自动将当前DNS模式改为：[国外优先]！"
				ss_basic_chng="2"
				dbus set ss_basic_chng="2"
			fi
		fi
	
		start_chinadns_ng || {
			type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }
			return 1
		}
	elif [ "${dns_plan_runtime}" == "2" ];then
		# DNS分流模式和iptables分流需要匹配，不然效果不好，这里需要检测用户当前代理模式和当前DNS模式
		if [ "${runtime_mode}" == "1" ];then
			if [ "${ss_basic_smrt}" == "2" ];then
				echo_date "⚠️警告：当前代理模式GFW黑名单与当前DNS模式：[国外优先]不匹配！"
				echo_date "🔁建议使用：[国内优先/智能判断]，本次自动将当前DNS模式改为：[国内优先]！"
				ss_basic_smrt="1"
				dbus set ss_basic_smrt="1"
			fi
		elif [ "${runtime_mode}" == "2" -o "${runtime_mode}" == "3" ];then
			if [ "${ss_basic_smrt}" == "1" ];then
				echo_date "⚠️警告：当前代理模式与当前DNS模式：[国内优先]不匹配！"
				echo_date "🔁建议使用：[国外优先/智能判断]，本次自动将当前DNS模式改为：[国外优先]！"
				ss_basic_smrt="2"
				dbus set ss_basic_smrt="2"
			fi
		fi
	
		echo_date "start smartdns"
		start_smartdns "${ss_basic_smrt}" || {
			type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }
			return 1
		}
	fi
	if ! start_shunt_ipv6_dns_filter; then
		stop_dns_process
		type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }
		return 1
	fi
	if [ "${ss_basic_fp_reuse_airport_dns:-0}" = "1" ]; then
		local _fp_dns_conf="${FSS_CHNG_CONF_FILE:-/tmp/chinadns_ng.conf}"
		[ "${dns_plan_runtime}" = "2" ] && _fp_dns_conf="${FSS_SMARTDNS_CONF_FILE:-/tmp/smartdns_fancyss.conf}"
		local _fp_dns_csig=""
		_fp_dns_csig="$(fss_fp_file_sig "${_fp_dns_conf}" 2>/dev/null || true)"
		_fp_dns_cand="$(fss_fp_airport_dns_sig "${dns_plan_runtime}" 2>/dev/null || true)"
		if [ -n "${_fp_dns_cand}" ] && [ -n "${_fp_dns_csig}" ]; then
			fss_fp_publish airport_dns "${_fp_dns_cand}" >/dev/null 2>&1 || true
			fss_fp_publish airport_dns_conf "${_fp_dns_csig}" >/dev/null 2>&1 || true
			if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-0}" = "1" ] && [ -n "${FSS_SHUNT_DNS_UPSTREAM_PORT:-}" ]; then
				fss_fp_publish airport_dns_upstream_port "${FSS_SHUNT_DNS_UPSTREAM_PORT}" >/dev/null 2>&1 || true
			else
				fss_fp_clear airport_dns_upstream_port
			fi
		fi
	fi
}

smartdns_format_addr() {
	local addr="$1"
	local port="$2"
	if [ -z "${port}" ] || [ "${port}" = "53" ];then
		echo "${addr}"
		return
	fi
	case "${addr}" in
	*:* )
		echo "[${addr}]:${port}"
		;;
	*)
		echo "${addr}:${port}"
		;;
	esac
}

smartdns_server_flags() {
	local mode="$1"
	local scope="$2"
	case "${mode}_${scope}" in
	1_chn_group)
		echo "-group chn -blacklist-ip"
		;;
	1_gfw_group)
		echo "-group gfw -exclude-default-group"
		;;
	2_chn_group)
		echo "-group chn -blacklist-ip -exclude-default-group"
		;;
	2_gfw_group)
		echo "-group gfw"
		;;
	3_chn_group)
		echo "-group chn -blacklist-ip -exclude-default-group"
		;;
	3_gfw_group)
		echo "-group gfw -blacklist-ip -exclude-default-group"
		;;
	3_chn_default)
		echo "-whitelist-ip -blacklist-ip"
		;;
	3_gfw_default)
		echo "-blacklist-ip"
		;;
	esac
}

fss_dns_sanitize_token() {
	local raw="$1"
	[ -n "${raw}" ] || return 1
	case "${raw}" in
		*[[:space:]]*|*'#'*|*';'*|*'"'*|*"'"*|*'`'*|*'$'*|*'\'*|*'<'*|*'>'*|*'('|*')'*|*'|'*)
			return 1
			;;
	esac
	# Reject embedded control bytes (including CR/LF)
	if printf '%s' "${raw}" | LC_ALL=C grep -q '[[:cntrl:]]' 2>/dev/null; then
		return 1
	fi
	printf '%s' "${raw}"
}

smartdns_append_server_line() {
	local outfile="$1"
	local proto="$2"
	local addr="$3"
	local port="$4"
	local host="$5"
	local host_ip="$6"
	local flags="$7"
	local use_proxy="$8"
	local line=""
	local extras="${flags}"
	local safe_addr="" safe_port="" safe_host="" safe_host_ip=""
	if [ "${use_proxy}" = "1" ];then
		extras="${extras} -proxy fancy_proxy"
	fi
	case "${proto}" in
	udp)
		safe_addr="$(fss_dns_sanitize_token "${addr}")" || return 0
		[ -n "${port}" ] && { safe_port="$(fss_dns_sanitize_token "${port}")" || return 0; }
		line="server $(smartdns_format_addr "${safe_addr}" "${safe_port}")"
		;;
	tcp)
		safe_addr="$(fss_dns_sanitize_token "${addr}")" || return 0
		[ -n "${port}" ] && { safe_port="$(fss_dns_sanitize_token "${port}")" || return 0; }
		line="server-tcp $(smartdns_format_addr "${safe_addr}" "${safe_port}")"
		;;
	dot)
		safe_host="$(fss_dns_sanitize_token "${host}")" || return 0
		safe_host_ip="$(fss_dns_sanitize_token "${host_ip}")" || return 0
		[ -n "${port}" ] && { safe_port="$(fss_dns_sanitize_token "${port}")" || return 0; }
		line="server-tls ${safe_host}"
		;;
	*)
		return 0
		;;
	esac
	[ -n "${extras}" ] && line="${line} ${extras}"
	if [ "${proto}" = "dot" ];then
		line="${line} -host-ip ${safe_host_ip}"
		if [ -n "${safe_port}" ] && [ "${safe_port}" != "853" ];then
			line="${line} -port ${safe_port}"
		fi
	fi
	echo "${line}" >> "${outfile}"
}

smartdns_append_group_servers() {
	local outfile="$1"
	local mode="$2"
	local group="$3"
	local scope="$4"
	local relay_idx=0
	local append_count=0
	local skip_udp_count=0
	local flags="$(smartdns_server_flags "${mode}" "${scope}")"
	local use_proxy="0"
	local sep="$(printf '\037')"
	[ "${group}" = "gfw" ] && use_proxy="1"
	local can_udp_dns_relay="0"
	if { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; };then
		can_udp_dns_relay="1"
	fi
	while IFS="${sep}" read -r id proto provider description kind slot addr port host host_ip isp net
	do
		if [ "${group}" = "gfw" ] && [ "${can_udp_dns_relay}" != "1" ] && [ "${proto}" = "udp" ];then
			skip_udp_count=$((skip_udp_count + 1))
			continue
		fi
		local target_addr="${addr}"
		local target_port="${port}"
		local target_proxy="${use_proxy}"
		if [ "${group}" = "gfw" ] && [ "${proto}" = "udp" ];then
			relay_idx=$((relay_idx + 1))
			target_addr="127.0.0.1"
			target_port=$((SMARTDNS_RELAY_PORT_BASE + relay_idx - 1))
			target_proxy="0"
		fi
		smartdns_append_server_line "${outfile}" "${proto}" "${target_addr}" "${target_port}" "${host}" "${host_ip}" "${flags}" "${target_proxy}"
		append_count=$((append_count + 1))
	done <<-EOF
$(smartdns_group_items_tsv "${group}")
EOF
	if [ "${group}" = "gfw" ] && [ "${can_udp_dns_relay}" != "1" ];then
		if [ "${skip_udp_count}" -gt 0 ];then
			echo_date "⚠️smartdns ${scope}：已跳过 ${skip_udp_count} 个 gfw 组 UDP DNS。"
		fi
		if [ "${append_count}" -eq 0 ];then
			smartdns_append_server_line "${outfile}" "tcp" "8.8.8.8" "53" "" "" "${flags}" "${use_proxy}"
			echo_date "⚠️smartdns ${scope}：gfw 组没有可用 TCP/DoT DNS，已使用 tcp://8.8.8.8 兜底。"
		fi
	fi
}

smartdns_append_node_direct_servers() {
	local outfile="$1"
	local sep="$(printf '\037')"
	while IFS="${sep}" read -r id proto provider description kind slot addr port host host_ip isp net
	do
		smartdns_append_server_line "${outfile}" "${proto}" "${addr}" "${port}" "${host}" "${host_ip}" "-group node_direct -exclude-default-group" "0"
	done <<-EOF
$(smartdns_group_items_tsv chn)
EOF
}

smartdns_airport_group_name() {
	local airport_identity="$1"
	[ -n "${airport_identity}" ] || return 1
	printf 'airport_%s\n' "${airport_identity}"
}

smartdns_airport_dns_group_name() {
	local airport_identity="$1"
	[ -n "${airport_identity}" ] || return 1
	printf 'airport_dns_%s\n' "${airport_identity}"
}

smartdns_append_airport_node_servers_by_identity() {
	local outfile="$1"
	local airport_identity="$2"
	local sep="$(printf '\037')"
	local proto raw addr port host host_ip
	local group_name=""
	[ -n "${airport_identity}" ] || return 0
	group_name="$(smartdns_airport_group_name "${airport_identity}" 2>/dev/null)" || return 0
	fss_airport_runtime_iter_dns_items_tsv_by_identity "${airport_identity}" 2>/dev/null | while IFS="${sep}" read -r proto raw addr port host host_ip
	do
		[ -n "${proto}" ] || continue
		local safe_raw="" safe_addr="" safe_port=""
		case "${proto}" in
		udp)
			safe_addr="$(fss_dns_sanitize_token "${addr}")" || continue
			[ -n "${port}" ] || port="53"
			safe_port="$(fss_dns_sanitize_token "${port}")" || continue
			echo "server $(smartdns_format_addr "${safe_addr}" "${safe_port}") -group ${group_name} -exclude-default-group" >> "${outfile}"
			;;
		tcp)
			safe_addr="$(fss_dns_sanitize_token "${addr}")" || continue
			[ -n "${port}" ] || port="53"
			safe_port="$(fss_dns_sanitize_token "${port}")" || continue
			echo "server-tcp $(smartdns_format_addr "${safe_addr}" "${safe_port}") -group ${group_name} -exclude-default-group" >> "${outfile}"
			;;
		tls)
			safe_raw="$(fss_dns_sanitize_token "${raw#tls://}")" || continue
			echo "server-tls ${safe_raw} -group ${group_name} -exclude-default-group" >> "${outfile}"
			;;
		https)
			safe_raw="$(fss_dns_sanitize_token "${raw}")" || continue
			echo "server-https ${safe_raw} -group ${group_name} -exclude-default-group" >> "${outfile}"
			;;
		quic)
			safe_raw="$(fss_dns_sanitize_token "${raw}")" || continue
			echo "server-quic ${safe_raw} -group ${group_name} -exclude-default-group" >> "${outfile}"
			;;
		esac
	done
}

smartdns_append_ipv6_policy() {
	local outfile="$1"
	local mode="$2"
	local has_node_direct="0"
	local node_aaaa_action="-6"
	local airport_identity=""
	local airport_group=""
	local airport_domain_file=""
	local airport_dns_group=""
	local airport_dns_file=""
	[ -s /tmp/ss_node_domains.txt ] && has_node_direct="1"
	if [ "${ss_basic_node_ipv4_only:-0}" = "1" ]; then
		node_aaaa_action="#6"
	fi
	smartdns_append_airport_node_ipv6_lines() {
		while IFS="$(printf '\037')" read -r airport_identity _airport_label _airport_plan
		do
			[ -n "${airport_identity}" ] || continue
			airport_group="$(smartdns_airport_group_name "${airport_identity}" 2>/dev/null)" || continue
			airport_domain_file="$(fss_airport_special_runtime_domain_file "${airport_identity}" 2>/dev/null)" || continue
			[ -s "${airport_domain_file}" ] && echo "address /domain-set:${airport_group}/${node_aaaa_action}" >> "${outfile}"
		done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
		EOF
	}
	smartdns_append_airport_dns_ipv6_lines() {
		while IFS="$(printf '\037')" read -r airport_identity _airport_label _airport_plan
		do
			[ -n "${airport_identity}" ] || continue
			airport_dns_group="$(smartdns_airport_dns_group_name "${airport_identity}" 2>/dev/null)" || continue
			airport_dns_file="$(fss_airport_special_runtime_dns_file "${airport_identity}" 2>/dev/null)" || continue
			[ -s "${airport_dns_file}" ] && echo "address /domain-set:${airport_dns_group}/-6" >> "${outfile}"
		done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
		EOF
	}
	smartdns_append_node_ipv6_tail() {
		if [ "${has_node_direct}" = "1" ];then
			echo "address /domain-set:node_direct/${node_aaaa_action}" >> "${outfile}"
		fi
		smartdns_append_airport_node_ipv6_lines
		smartdns_append_airport_dns_ipv6_lines
	}
	if ipv6_proxy_allows_proxy_aaaa; then
		cat >> "${outfile}" <<-'EOF'
force-AAAA-SOA no
EOF
		smartdns_append_node_ipv6_tail
		return
	fi
	case "${mode}" in
	1)
		cat >> "${outfile}" <<-'EOF'
force-AAAA-SOA no
address /domain-set:gfwlist/#6
address /domain-set:black_list/#6
address /domain-set:rotlist/#6
EOF
		if grep -q '^domain-set -name shunt_proxy ' "${outfile}" 2>/dev/null; then
			echo "address /domain-set:shunt_proxy/#6" >> "${outfile}"
		fi
		if grep -q '^domain-set -name chnlist_noipset ' "${outfile}" 2>/dev/null; then
			echo "address /domain-set:chnlist_noipset/-6" >> "${outfile}"
		fi
		smartdns_append_node_ipv6_tail
		;;
	2|3)
		cat >> "${outfile}" <<-'EOF'
force-AAAA-SOA yes
address /domain-set:chnlist/-6
address /domain-set:white_list/-6
EOF
		smartdns_append_node_ipv6_tail
		;;
	5)
		cat >> "${outfile}" <<-'EOF'
force-AAAA-SOA yes
address /domain-set:white_list/-6
EOF
		smartdns_append_node_ipv6_tail
		;;
	*)
		cat >> "${outfile}" <<-'EOF'
force-AAAA-SOA no
EOF
		smartdns_append_node_ipv6_tail
		;;
	esac
}

generate_runtime_hosts_file() {
	local outfile="${1:-/tmp/etc/fss_hosts}"
	local custom_etc_dir="${2:-}"
	local out_dir="${outfile%/*}"
	local tmpfile="${outfile}.$$"
	local seen_files="" f="" real_f="" fsize=0
	local hosts_candidates="" dnsmasq_conf="" dhcp_candidates=""

	[ -n "${out_dir}" ] && [ "${out_dir}" != "${outfile}" ] && mkdir -p "${out_dir}" >/dev/null 2>&1 || true

	if [ -n "${custom_etc_dir}" ]; then
		hosts_candidates="${custom_etc_dir}/hosts"
		dhcp_candidates="${custom_etc_dir}/hosts.dnsmasq"
		[ -r "${custom_etc_dir}/dnsmasq.conf" ] && dnsmasq_conf="${custom_etc_dir}/dnsmasq.conf"
	else
		hosts_candidates="/etc/hosts /tmp/etc/hosts"
		dhcp_candidates="/etc/hosts.dnsmasq /tmp/etc/hosts.dnsmasq"
		[ -r /etc/dnsmasq.conf ] && dnsmasq_conf="/etc/dnsmasq.conf"
		[ -z "${dnsmasq_conf}" ] && [ -r /tmp/etc/dnsmasq.conf ] && dnsmasq_conf="/tmp/etc/dnsmasq.conf"
	fi

	# Deterministic conflict precedence (first-wins per ip-family + lowercase hostname):
	#   1. /etc/hosts (router built-in names: localhost, router.asus.com, asusrouter.com, etc.)
	#   2. /etc/dnsmasq.conf explicit address= and host-record= directives (e.g. findasus.local)
	#   3. /etc/hosts.dnsmasq (static DHCP / LAN leases)
	#   4. addn-hosts= referenced by /etc/dnsmasq.conf (safe regular files <= 256 KB)
	{
		# 1. Primary hosts files
		for f in ${hosts_candidates}; do
			[ -r "${f}" ] && [ -s "${f}" ] || continue
			real_f="$(readlink -f "${f}" 2>/dev/null || echo "${f}")"
			[ -n "${real_f}" ] || real_f="${f}"
			case "${seen_files}" in
			*"|${real_f}|"*) continue ;;
			esac
			seen_files="${seen_files}|${real_f}|"
			cat "${f}" 2>/dev/null
			echo ""
		done

		# 2. Explicit address= and host-record= directives from dnsmasq.conf
		if [ -n "${dnsmasq_conf}" ]; then
			tr -d '\r' < "${dnsmasq_conf}" 2>/dev/null | awk '
				function valid_ipv4(ip,    a, n, i) {
					n = split(ip, a, ".")
					if (n != 4 || ip == "0.0.0.0") return 0
					for (i = 1; i <= 4; i++) {
						if (a[i] !~ /^[0-9]+$/ || length(a[i]) > 3 || (a[i] + 0) > 255) return 0
					}
					return 1
				}
				function valid_ipv6(ip,    tmp, parts, n, i, dcolon, non_zero) {
					if (index(ip, ":") == 0 || ip !~ /^[0-9a-fA-F:]+$/) return 0
					tmp = ip
					dcolon = gsub(/::/, "::", tmp)
					if (dcolon > 1 || index(ip, ":::") > 0) return 0
					if (dcolon == 0) {
						n = split(ip, parts, ":")
						if (n != 8) return 0
					} else {
						n = split(ip, parts, ":")
						if (n > 8) return 0
					}
					non_zero = 0
					for (i = 1; i <= n; i++) {
						if (parts[i] == "") continue
						if (length(parts[i]) > 4) return 0
						if (parts[i] ~ /[1-9a-fA-F]/) non_zero = 1
					}
					return non_zero
				}
				function valid_ip(ip) {
					return (valid_ipv4(ip) || valid_ipv6(ip))
				}
				function clean_host(h,    labels, n, i) {
					gsub(/^[ \t]+|[ \t]+$/, "", h)
					sub(/^\.+/, "", h)
					sub(/\.+$/, "", h)
					if (h == "" || length(h) > 253 || index(h, "..") > 0) return ""
					if (h !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) return ""
					n = split(h, labels, ".")
					for (i = 1; i <= n; i++) {
						if (labels[i] == "" || length(labels[i]) > 63) return ""
						if (labels[i] ~ /^-/ || labels[i] ~ /-$/) return ""
					}
					return h
				}
				{
					line = $0
					sub(/[ \t]*#.*$/, "", line)
					gsub(/^[ \t]+|[ \t]+$/, "", line)
					if (line == "") next

					if (line ~ /^address=\//) {
						sub(/^address=\//, "", line)
						n = split(line, parts, "/")
						if (n < 2) next
						ip = parts[n]
						gsub(/^[ \t]+|[ \t]+$/, "", ip)
						if (!valid_ip(ip)) next
						for (i = 1; i < n; i++) {
							dom = clean_host(parts[i])
							if (dom != "") print ip, dom
						}
						next
					}

					if (line ~ /^host-record=/) {
						sub(/^host-record=/, "", line)
						n = split(line, parts, ",")
						if (n < 2) next
						n_hosts = 0
						n_ips = 0
						bad = 0
						seen_ip = 0
						for (i = 1; i <= n; i++) {
							tok = parts[i]
							gsub(/^[ \t]+|[ \t]+$/, "", tok)
							if (tok == "") { bad = 1; break }
							if (!seen_ip) {
								if (valid_ip(tok)) {
									seen_ip = 1
									ips[++n_ips] = tok
								} else {
									h = clean_host(tok)
									if (h == "") { bad = 1; break }
									hosts[++n_hosts] = h
								}
							} else {
								if (valid_ip(tok)) {
									ips[++n_ips] = tok
								} else if (i == n && tok ~ /^[0-9]+$/) {
									# optional trailing TTL
								} else {
									bad = 1
									break
								}
							}
						}
						if (!bad && n_hosts > 0 && n_ips > 0) {
							for (i = 1; i <= n_ips; i++) {
								for (j = 1; j <= n_hosts; j++) {
									print ips[i], hosts[j]
								}
							}
						}
						next
					}
				}
			'
		fi

		# 3. Static DHCP hosts files
		for f in ${dhcp_candidates}; do
			[ -r "${f}" ] && [ -s "${f}" ] || continue
			real_f="$(readlink -f "${f}" 2>/dev/null || echo "${f}")"
			[ -n "${real_f}" ] || real_f="${f}"
			case "${seen_files}" in
			*"|${real_f}|"*) continue ;;
			esac
			seen_files="${seen_files}|${real_f}|"
			cat "${f}" 2>/dev/null
			echo ""
		done

		# 4. Safe addn-hosts files declared in dnsmasq.conf (skip oversized adblock lists > 256KB)
		if [ -n "${dnsmasq_conf}" ]; then
			while IFS= read -r f; do
				[ -n "${f}" ] || continue
				case "${f}" in
				/*) ;;
				*) continue ;;
				esac
				case "${f}" in
				*..*|*[[:space:]]*|*';'*|*'|'*|*'$'*|*'`'*) continue ;;
				esac
				[ -f "${f}" ] && [ -r "${f}" ] && [ -s "${f}" ] || continue
				real_f="$(readlink -f "${f}" 2>/dev/null || echo "${f}")"
				[ -n "${real_f}" ] || real_f="${f}"
				case "${seen_files}" in
				*"|${real_f}|"*) continue ;;
				esac
				fsize="$(wc -c < "${real_f}" 2>/dev/null | awk '{print $1}')"
				[ -n "${fsize}" ] && [ "${fsize}" -gt 262144 ] 2>/dev/null && continue
				seen_files="${seen_files}|${real_f}|"
				cat "${real_f}" 2>/dev/null
				echo ""
			done <<-EOF
$(tr -d '\r' < "${dnsmasq_conf}" 2>/dev/null | awk -F '=' '/^[ \t]*addn-hosts=/ { sub(/[ \t]*#.*$/, "", $2); sub(/^[ \t]+/, "", $2); sub(/[ \t]+$/, "", $2); if ($2 != "") print $2 }')
			EOF
		fi
	} | tr -d '\r' | awk '
		function valid_ipv4(ip,    a, n, i) {
			n = split(ip, a, ".")
			if (n != 4 || ip == "0.0.0.0") return 0
			for (i = 1; i <= 4; i++) {
				if (a[i] !~ /^[0-9]+$/ || length(a[i]) > 3 || (a[i] + 0) > 255) return 0
			}
			return 1
		}
		function valid_ipv6(ip,    tmp, parts, n, i, dcolon, non_zero) {
			if (index(ip, ":") == 0 || ip !~ /^[0-9a-fA-F:]+$/) return 0
			tmp = ip
			dcolon = gsub(/::/, "::", tmp)
			if (dcolon > 1 || index(ip, ":::") > 0) return 0
			if (dcolon == 0) {
				n = split(ip, parts, ":")
				if (n != 8) return 0
			} else {
				n = split(ip, parts, ":")
				if (n > 8) return 0
			}
			non_zero = 0
			for (i = 1; i <= n; i++) {
				if (parts[i] == "") continue
				if (length(parts[i]) > 4) return 0
				if (parts[i] ~ /[1-9a-fA-F]/) non_zero = 1
			}
			return non_zero
		}
		function clean_host(h,    labels, n, i) {
			sub(/\.+$/, "", h)
			if (h == "" || length(h) > 253 || index(h, "..") > 0) return ""
			if (h !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) return ""
			n = split(h, labels, ".")
			for (i = 1; i <= n; i++) {
				if (labels[i] == "" || length(labels[i]) > 63) return ""
				if (labels[i] ~ /^-/ || labels[i] ~ /-$/) return ""
			}
			return h
		}
		{
			sub(/#.*$/, "")
			if (NF < 2) next
			ip = $1
			fam = ""
			if (valid_ipv4(ip)) {
				fam = "4"
			} else if (valid_ipv6(ip)) {
				fam = "6"
			} else {
				next
			}
			out = ""
			for (i = 2; i <= NF; i++) {
				h = clean_host($i)
				if (h == "") continue
				key = fam ":" tolower(h)
				if (!(key in seen)) {
					seen[key] = 1
					out = (out == "" ? h : out " " h)
				}
			}
			if (out != "") print ip, out
		}
	' > "${tmpfile}"
	mv -f "${tmpfile}" "${outfile}" 2>/dev/null || rm -f "${tmpfile}"
}

smartdns_write_chnlist_noipset_domains() {
	local dns_dir="${FSS_DNS_TMP_DIR:-/tmp}"
	local rules_dir="${FSS_DNS_RULES_DIR:-/koolshare/ss/rules}"
	local outfile="${1:-${dns_dir}/smartdns_chnlist_noipset.txt}"
	local shunt_proxy_file="${2:-}"
	local tmpfile="${outfile}.$$"
	local input=""

	# Read each list directly. A shell pipeline would hide upstream errors on ash
	# and could publish an empty list when a read or write failed.
	set -- kind=proxy "$dns_dir/gfwlist.txt"
	for input in "$dns_dir/black_list.txt" "$shunt_proxy_file"; do
		[ -n "$input" ] && [ -f "$input" ] && set -- "$@" "$input"
	done
	if [ -s "$rules_dir/rotlist.txt" ]; then
		set -- "$@" "$rules_dir/rotlist.txt"
	elif [ -f "$dns_dir/rotlist.txt" ]; then
		set -- "$@" "$dns_dir/rotlist.txt"
	fi
	[ -f "$dns_dir/white_list.txt" ] && set -- "$@" kind=white "$dns_dir/white_list.txt"
	set -- "$@" kind=direct "$dns_dir/chnlist.txt"

	# Only explicit direct children of proxy domains need an override. An exact
	# match in the proxy list or the user whitelist takes precedence.
	if ! awk '
		kind == "direct" && !has_tld && $0 !~ /\..*\./ { next }
		{
			d = tolower($0)
			sub(/^[ \t]+/, "", d)
			sub(/[ \t\r]+$/, "", d)
			if (d == "" || substr(d, 1, 1) == "#") next
			if (kind == "proxy") {
				if (index(d, ".") == 0) has_tld = 1
				proxy[d] = 1
				next
			}
			if (kind == "white") {
				white[d] = 1
				next
			}
			if ((d in proxy) || (d in white)) next
			orig = d
			while ((pos = index(d, ".")) > 0) {
				d = substr(d, pos + 1)
				if (d in proxy) {
					print orig
					break
				}
			}
		}
	' "$@" > "$tmpfile.raw" ||
		! sort -u < "$tmpfile.raw" > "$tmpfile" ||
		[ -d "$outfile" ] || ! mv -f "$tmpfile" "$outfile"; then
		rm -f "$tmpfile.raw" "$tmpfile"
		return 1
	fi
	rm -f "$tmpfile.raw"
}

smartdns_generate_runtime_conf() {
	local outfile="$1"
	local mode="$2"
	local listen_port="7913"
	local airport_identity=""
	local airport_label=""
	local airport_plan=""
	local airport_group=""
	local airport_dns_group=""
	local airport_domain_file=""
	local airport_dns_file=""
	local runtime_hosts_file="${FSS_RUNTIME_HOSTS_FILE:-/tmp/etc/fss_hosts}"
	[ "${ss_basic_dns_serverx}" = "1" ] && listen_port="53"
	local bind_addr="[::]"
	if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-}" = "1" ]; then
		bind_addr="127.0.0.1"
		listen_port="${FSS_SHUNT_DNS_UPSTREAM_PORT}"
	fi
	if [ "${ss_basic_dns_serverx}" = "1" ] && type generate_runtime_hosts_file >/dev/null 2>&1; then
		generate_runtime_hosts_file "${runtime_hosts_file}" "${FSS_HOSTS_ETC_DIR:-}"
	fi
	: > "${outfile}"
	[ "${mode}" = "3" ] && generate_smartdns_whitelist_file /tmp/whitelist_ip.txt
	cat > "${outfile}" <<-EOF
# Auto-generated by fancyss.
bind ${bind_addr}:${listen_port}
bind-tcp ${bind_addr}:${listen_port}
EOF
	if [ "${ss_basic_dns_serverx}" = "1" ] && [ -s "${runtime_hosts_file}" ]; then
		echo "hosts-file ${runtime_hosts_file}" >> "${outfile}"
	fi
	cat >> "${outfile}" <<-EOF

domain-set -name chnlist -file /tmp/chnlist.txt
domain-set -name gfwlist -file /tmp/gfwlist.txt
domain-set -name rotlist -file /koolshare/ss/rules/rotlist.txt
domain-set -name white_list -file /tmp/white_list.txt
domain-set -name black_list -file /tmp/black_list.txt
EOF
	while IFS="$(printf '\037')" read -r airport_identity airport_label airport_plan
	do
		[ -n "${airport_identity}" ] || continue
		airport_group="$(smartdns_airport_group_name "${airport_identity}" 2>/dev/null)" || continue
		airport_dns_group="$(smartdns_airport_dns_group_name "${airport_identity}" 2>/dev/null)" || continue
		airport_domain_file="$(fss_airport_special_runtime_domain_file "${airport_identity}" 2>/dev/null)" || continue
		airport_dns_file="$(fss_airport_special_runtime_dns_file "${airport_identity}" 2>/dev/null)" || continue
		[ -s "${airport_dns_file}" ] && echo "domain-set -name ${airport_dns_group} -file ${airport_dns_file}" >> "${outfile}"
		[ -s "${airport_domain_file}" ] && echo "domain-set -name ${airport_group} -file ${airport_domain_file}" >> "${outfile}"
	done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
	EOF
	[ -s /tmp/ss_node_domains.txt ] && echo "domain-set -name node_direct -file /tmp/ss_node_domains.txt" >> "${outfile}"
	[ "${ss_basic_block_resov}" = "1" ] && echo "domain-set -name block_list -file /tmp/block_list.txt" >> "${outfile}"

	local shunt_proxy_file=""
	if [ "$(get_runtime_proxy_mode)" = "7" ] && type fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1; then
		fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1 || true
		shunt_proxy_file="${FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT}"
	elif [ "$(get_runtime_proxy_mode)" = "7" ] && type fss_shunt_get_proxy_domain_file >/dev/null 2>&1; then
		shunt_proxy_file="$(fss_shunt_get_proxy_domain_file 2>/dev/null)"
	fi
	[ -n "${shunt_proxy_file}" ] && [ -s "${shunt_proxy_file}" ] && echo "domain-set -name shunt_proxy -file ${shunt_proxy_file}" >> "${outfile}"
	local noipset_file="${FSS_DNS_TMP_DIR:-/tmp}/smartdns_chnlist_noipset.txt"
	if ! smartdns_write_chnlist_noipset_domains "$noipset_file" "$shunt_proxy_file"; then
		echo_date "[smartdns] 无法生成直连子域名单，已终止本次配置更新。"
		return 1
	fi
	[ -s "${noipset_file}" ] && echo "domain-set -name chnlist_noipset -file ${noipset_file}" >> "${outfile}"

	[ "${mode}" = "3" ] && echo "conf-file /tmp/whitelist_ip.txt" >> "${outfile}"
	echo "" >> "${outfile}"
	[ "${ss_basic_block_resov}" = "1" ] && echo "address /domain-set:block_list/#" >> "${outfile}"
	cat >> "${outfile}" <<-'EOF'

domain-rules /domain-set:chnlist/ -p #4:chnlist,#6:chnlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn
domain-rules /domain-set:white_list/ -p #4:white_list,#6:white_list6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn
EOF
	if [ "$(get_runtime_proxy_mode)" = "7" ] && [ -n "${shunt_proxy_file}" ] && [ -s "${shunt_proxy_file}" ]; then
		echo "domain-rules /domain-set:shunt_proxy/ -p #4:gfwlist,#6:gfwlist6 -c none -n gfw" >> "${outfile}"
	fi
	cat >> "${outfile}" <<-'EOF'
domain-rules /domain-set:gfwlist/ -p #4:gfwlist,#6:gfwlist6 -c none -n gfw
domain-rules /domain-set:black_list/ -p #4:black_list,#6:black_list6 -c none -n gfw
domain-rules /domain-set:rotlist/ -p #4:router,#6:router6 -c none -n gfw
EOF
	# Explicit direct subdomains whose parent is in a proxy list must override parent proxy
	# ipset/nameserver inheritance without overriding exact proxy matches.
	if [ -s "${noipset_file}" ]; then
		echo "domain-rules /domain-set:chnlist_noipset/ -p #4:chnlist,#6:chnlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn" >> "${outfile}"
	fi
	# Node direct domains and airport special/DNS groups must appear AFTER proxy lists
	# and explicitly target ignlist/ignlist6 so overlapping proxy parent domains never
	# leak proxy ipset or -n gfw inheritance into bootstrap/node resolution (anti-loop).
	local node_ipset_spec="#4:ignlist,#6:ignlist6"
	if [ "${ss_basic_node_ipv4_only:-0}" = "1" ]; then
		node_ipset_spec="#4:ignlist,#6:-"
	fi
	[ -s /tmp/ss_node_domains.txt ] && echo "domain-rules /domain-set:node_direct/ -p ${node_ipset_spec} -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn" >> "${outfile}"
	while IFS="$(printf '\037')" read -r airport_identity airport_label airport_plan
	do
		[ -n "${airport_identity}" ] || continue
		airport_group="$(smartdns_airport_group_name "${airport_identity}" 2>/dev/null)" || continue
		airport_domain_file="$(fss_airport_special_runtime_domain_file "${airport_identity}" 2>/dev/null)" || continue
		[ -s "${airport_domain_file}" ] && echo "domain-rules /domain-set:${airport_group}/ -p ${node_ipset_spec} -c none -n ${airport_group}" >> "${outfile}"
	done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
	EOF
	while IFS="$(printf '\037')" read -r airport_identity airport_label airport_plan
	do
		[ -n "${airport_identity}" ] || continue
		airport_dns_group="$(smartdns_airport_dns_group_name "${airport_identity}" 2>/dev/null)" || continue
		airport_dns_file="$(fss_airport_special_runtime_dns_file "${airport_identity}" 2>/dev/null)" || continue
		[ -s "${airport_dns_file}" ] && echo "domain-rules /domain-set:${airport_dns_group}/ -p #4:ignlist,#6:ignlist6 -c ping,tcp:80,tcp:443 -r first-ping -d yes -n chn" >> "${outfile}"
	done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
	EOF
	echo "domain-rules /asuscomm.com/ -no-cache" >> "${outfile}"
	case "${mode}" in
	1)
		cat >> "${outfile}" <<-'EOF'
speed-check-mode ping,tcp:80,tcp:443
response-mode first-ping
dualstack-ip-selection yes
dualstack-ip-selection-threshold 10
EOF
		;;
	2)
		cat >> "${outfile}" <<-'EOF'
speed-check-mode none
EOF
		;;
	3)
		cat >> "${outfile}" <<-'EOF'
speed-check-mode ping,tcp:80,tcp:443
response-mode fastest-ip
dualstack-ip-selection yes
dualstack-ip-selection-threshold 10
EOF
		;;
	esac
	cat >> "${outfile}" <<-EOF
cache-persist no
cache-file /tmp/smartdns_${mode}.cache
prefetch-domain yes
EOF
	if [ "${mode}" = "3" ];then
		echo "serve-expired no" >> "${outfile}"
	else
		echo "serve-expired yes" >> "${outfile}"
	fi
	cat >> "${outfile}" <<-'EOF'
serve-expired-ttl 3600
serve-expired-reply-ttl 3
cache-checkpoint-time 86400
EOF
	smartdns_append_ipv6_policy "${outfile}" "${mode}"
	cat >> "${outfile}" <<-'EOF'
force-qtype-SOA 65
log-level info
log-file /tmp/smartdns_log.txt
log-size 2M
log-num 1
audit-enable yes
audit-file /tmp/smartdns_audit.txt
audit-size 2M
audit-num 1
ca-file /etc/ssl/certs/ca-certificates.crt
blacklist-ip 10.0.0.0/8
proxy-server socks5://127.0.0.1:23456 -name fancy_proxy
EOF
	while IFS="$(printf '\037')" read -r airport_identity airport_label airport_plan
	do
		[ -n "${airport_identity}" ] || continue
		airport_domain_file="$(fss_airport_special_runtime_domain_file "${airport_identity}" 2>/dev/null)" || continue
		[ -s "${airport_domain_file}" ] || continue
		echo "" >> "${outfile}"
		echo "# airport special upstreams: ${airport_label:-${airport_identity}}" >> "${outfile}"
		smartdns_append_airport_node_servers_by_identity "${outfile}" "${airport_identity}"
	done <<-EOF
$(fss_airport_special_iter_active_tsv 2>/dev/null)
	EOF
	echo "" >> "${outfile}"
	echo "# chn group upstreams" >> "${outfile}"
	smartdns_append_group_servers "${outfile}" "${mode}" "chn" "chn_group"
	echo "" >> "${outfile}"
	echo "# gfw group upstreams" >> "${outfile}"
	smartdns_append_group_servers "${outfile}" "${mode}" "gfw" "gfw_group"
	if [ "${mode}" = "3" ];then
		echo "" >> "${outfile}"
		echo "# default group upstreams" >> "${outfile}"
		smartdns_append_group_servers "${outfile}" "${mode}" "chn" "chn_default"
		smartdns_append_group_servers "${outfile}" "${mode}" "gfw" "gfw_default"
	fi
}

start_smartdns(){
	local idx=$1
	local smartdns_conf=/tmp/smartdns_fancyss.conf
	local listen_port="7913"
	local bind_addr="::"
	local force_check=""

	rm -rf /tmp/smartdns_log.txt
	rm -rf /tmp/smartdns_audit.txt
	# Flush persisted SmartDNS cache files so rebuilt ipsets (ignlist/gfwlist/white_list/black_list)
	# never desync from stale cached records that skip ipset insertion on cache hit.
	rm -f /tmp/smartdns_*.cache

	[ "${ss_basic_dns_serverx}" = "1" ] && listen_port="53"
	if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-}" = "1" ]; then
		bind_addr="127.0.0.1"
		listen_port="${FSS_SHUNT_DNS_UPSTREAM_PORT}"
		force_check=1
	fi

	echo_date "生成smartdns运行时配置：${smartdns_conf}"
	if ! smartdns_generate_runtime_conf "${smartdns_conf}.$$" "${idx}" || ! mv -f "${smartdns_conf}.$$" "${smartdns_conf}"; then
		rm -f "${smartdns_conf}.$$"
		return 1
	fi

	echo_date "启动smartdns，使用smartdns配置文件：${smartdns_conf}"
	run_bg smartdns -c ${smartdns_conf}
	if ! detect_running_status3 "smartdns" "${listen_port}" "0" "${force_check}" "both" "${bind_addr}" "return"; then
		killall smartdns >/dev/null 2>&1 || true
		return 1
	fi
	echo_date "smartdns启动成功!"
}

prepare_chng_hosts() {
	local hosts_dir="${1:-/tmp/etc}"
	if [ "${ss_basic_dns_serverx}" = "1" ] && type generate_runtime_hosts_file >/dev/null 2>&1; then
		if [ "${hosts_dir}" = "/tmp/etc" ]; then
			generate_runtime_hosts_file "${hosts_dir}/chng_hosts" "${FSS_HOSTS_ETC_DIR:-}"
		else
			generate_runtime_hosts_file "${hosts_dir}/chng_hosts" "${hosts_dir}"
		fi
		return 0
	fi
	cp -rf "${hosts_dir}/hosts" "${hosts_dir}/chng_hosts"
	sed -i 's/\.[[:space:]]/ /g;s/\.$//' "${hosts_dir}/chng_hosts"
}

# ChinaDNS-NG uses #port, including on the loopback UDP relay. Validate one
# endpoint before joining any groups so both kinds of directive use the same list.
chng_upstream() {
	local value="" address="" port=""
	value="$(get_dns "$1" "$2")" || return 1
	case "${value}" in
	udp://*'?count=0?life=0') address="${value%[?]count=0[?]life=0}" ;;
	tcp://*|tls://*) address="${value}" ;;
	*) return 1 ;;
	esac
	address="${address#*://}"
	case "${address}" in
	*'#'*)
		port="${address##*#}"
		address="${address%#*}"
		case "${port}" in ''|*[!0-9]*|??????*) return 1 ;; esac
		[ "${port}" -gt 0 ] && [ "${port}" -le 65535 ] || return 1
		;;
	esac
	case "${address}" in
	''|*[!a-zA-Z0-9.:@_\[\]-]*) return 1 ;;
	esac
	printf '%s' "${value}"
}

start_chinadns_ng(){
	# 0. set default var
	local CDNS_LINE=""
	local FDNS_LINE=""
	local CHINA_DNS_1=""
	local CHINA_DNS_2=""
	local CHINA_DNS_3=""
	local TRUST_DNS_1=""
	local TRUST_DNS_2=""
	local TRUST_DNS_3=""
	local DNS_REPEATS=""
	local wan_dns_raw=""
	if type fss_get_active_wan_dns_raw >/dev/null 2>&1; then
		wan_dns_raw="$(fss_get_active_wan_dns_raw 2>/dev/null)"
	else
		wan_dns_raw="$(nvram get wan0_dns 2>/dev/null)"
		[ -n "${wan_dns_raw}" ] || wan_dns_raw="$(nvram get wan1_dns 2>/dev/null)"
		[ -n "${wan_dns_raw}" ] || wan_dns_raw="$(nvram get wan_dns 2>/dev/null)"
	fi
	local ISP_DNS1=$(printf '%s\n' "${wan_dns_raw}" | tr ' ' '\n' | grep -v '^0\.0\.0\.0$' | grep -v '^127\.0\.0\.1$' | sed -n 1p | grep -E "([0-9]{1,3}[\.]){3}[0-9]{1,3}|:")

	# 1. set default value incase of ssconfig.sh restart after upgrade form old verison below 3.3.8
	set_default "ss_basic_chng" "3"
	set_default "ss_basic_smrt" "3"
	
	set_default "ss_basic_chng_china_dns_1_chk" "1"
	set_default "ss_basic_chng_china_dns_2_chk" "1"
	set_default "ss_basic_chng_china_dns_3_chk" "1"
	set_default "ss_basic_chng_china_net_1_typ" "udp"
	set_default "ss_basic_chng_china_net_2_typ" "tcp"
	set_default "ss_basic_chng_china_net_3_typ" "dot"

	if [ -n "${ISP_DNS1}" ]; then
		set_default "ss_basic_chng_china_udp_1_opt" "${ISP_DNS1}"
	else
		set_default "ss_basic_chng_china_udp_1_opt" "223.5.5.5"
	fi
	set_default "ss_basic_chng_china_udp_1_usr" "114.114.114.114"
	set_default "ss_basic_chng_china_udp_2_opt" "223.5.5.5"
	set_default "ss_basic_chng_china_udp_2_usr" "114.114.115.115"
	set_default "ss_basic_chng_china_udp_3_opt" "223.5.5.5"
	set_default "ss_basic_chng_china_udp_3_usr" "114.114.115.115"
	
	set_default "ss_basic_chng_china_tcp_1_opt" "119.28.28.28"
	set_default "ss_basic_chng_china_tcp_1_usr" "114.114.114.114"
	set_default "ss_basic_chng_china_tcp_2_opt" "119.28.28.28"
	set_default "ss_basic_chng_china_tcp_2_usr" "114.114.115.115"
	set_default "ss_basic_chng_china_tcp_3_opt" "119.28.28.28"
	set_default "ss_basic_chng_china_tcp_3_usr" "114.114.115.115"

	set_default "ss_basic_chng_china_dot_1_opt" "dns.alidns.com@223.5.5.5"
	set_default "ss_basic_chng_china_dot_1_usr" "114.114.114.114"
	set_default "ss_basic_chng_china_dot_2_opt" "dns.alidns.com@223.5.5.5"
	set_default "ss_basic_chng_china_dot_2_usr" "114.114.115.115"
	set_default "ss_basic_chng_china_dot_3_opt" "dns.alidns.com@223.5.5.5"
	set_default "ss_basic_chng_china_dot_3_usr" "114.114.115.115"
	
	set_default "ss_basic_chng_trust_dns_1_chk" "1"
	set_default "ss_basic_chng_trust_dns_2_chk" "1"
	set_default "ss_basic_chng_trust_dns_3_chk" "1"
	set_default "ss_basic_chng_trust_net_1_typ" "udp"
	set_default "ss_basic_chng_trust_net_2_typ" "tcp"
	set_default "ss_basic_chng_trust_net_3_typ" "dot"

	set_default "ss_basic_chng_trust_udp_1_opt" "8.8.8.8"
	set_default "ss_basic_chng_trust_udp_1_usr" "8.8.8.8:53"
	set_default "ss_basic_chng_trust_udp_2_opt" "1.1.1.1"
	set_default "ss_basic_chng_trust_udp_2_usr" "8.8.8.8:53"
	set_default "ss_basic_chng_trust_udp_3_opt" "9.9.9.9"
	set_default "ss_basic_chng_trust_udp_3_usr" "8.8.8.8:53"
	
	set_default "ss_basic_chng_trust_tcp_1_opt" "1.1.1.1"
	set_default "ss_basic_chng_trust_tcp_1_usr" "8.8.8.8:53"
	set_default "ss_basic_chng_trust_tcp_2_opt" "8.8.8.8"
	set_default "ss_basic_chng_trust_tcp_2_usr" "8.8.8.8:53"
	set_default "ss_basic_chng_trust_tcp_3_opt" "9.9.9.9"
	set_default "ss_basic_chng_trust_tcp_3_usr" "8.8.8.8:53"

	set_default "ss_basic_chng_trust_dot_1_opt" "dns.google.com@8.8.8.8"
	set_default "ss_basic_chng_trust_dot_1_usr" "dns.google.com@8.8.8.8"
	set_default "ss_basic_chng_trust_dot_2_opt" "dns.google.com@8.8.8.8"
	set_default "ss_basic_chng_trust_dot_2_usr" "dns.google.com@8.8.8.8"
	set_default "ss_basic_chng_trust_dot_3_opt" "dns.google.com@8.8.8.8"
	set_default "ss_basic_chng_trust_dot_3_usr" "dns.google.com@8.8.8.8"

	set_default "ss_basic_chng_ipv6_drop_direc" "0"
	set_default "ss_basic_chng_ipv6_drop_proxy" "1"
	set_default "ss_basic_chng_dns_query_times" "1"

	echo_date "----------------------- start chinadns-ng -----------------------"
	echo_date "💾 生成chinadns-ng配置文件，用于国内外DNS分流..."

	check_fix_isp(){
		local dns_para=$1
		local dns_seq=$2
		local dns_default=$3
		local dns_addr dns_port dns_explicit

		if [ "${dns_para}" == "99" ];then
			return 0
		fi

		{
			read -r dns_addr
			read -r dns_port
			read -r dns_explicit
		} <<-EOF
		$(parse_dns_addr_port "${dns_para}")
		EOF
		
		__valid_ip46 "${dns_addr}"
		if [ "$?" == "0" ]; then
			# ipv4
			ipset test chnroute "${dns_addr}" >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 不是国内ip
				ipset test ignlist "${dns_addr}" >/dev/null 2>&1
				if [ "$?" != "0" ]; then
					# 不是局域网地址
					echo_date "⚠️ 检测到中国DNS-${dns_seq}的udp DNS：${dns_para}不是国内ip，切换为${dns_default}！"
					eval "ss_basic_chng_china_udp_${dns_seq}_opt=\$dns_default"
					dbus set "ss_basic_chng_china_udp_${dns_seq}_opt=$dns_default"
				fi
			fi
		elif [ "$?" == "1" ]; then
			# ipv6
			ipset test chnroute6 "${dns_addr}" >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 不是国内ip
				ipset test ignlist6 "${dns_addr}" >/dev/null 2>&1
				if [ "$?" != "0" ]; then
					echo_date "⚠️ 检测到中国DNS-${dns_seq}的udp DNS：${dns_para}不是国内ip，切换为${dns_default}！"
					eval "ss_basic_chng_china_udp_${dns_seq}_opt=\$dns_default"
					dbus set "ss_basic_chng_china_udp_${dns_seq}_opt=$dns_default"
				fi
			fi
		else
			# 不是ip，帮忙纠正
			echo_date "⚠️ 检测到中国DNS-${dns_seq}的udp DNS：${dns_para}不是正确的ip，切换为${dns_default}！"
			eval "ss_basic_chng_china_udp_${dns_seq}_opt=\$dns_default"
			dbus set "ss_basic_chng_china_udp_${dns_seq}_opt=$dns_default"
		fi
	}

	# 非回国模式下，检测用户的isp dns是否为国外dns（是否在中国dns-1/-2/-3中使用了国外dns）
	if [ "${ss_basic_mode}" != "6" ]; then
		if [ "${ss_basic_chng_china_dns_1_chk}" == "1" -a "${ss_basic_chng_china_net_1_typ}" == "udp" ];then
			check_fix_isp ${ss_basic_chng_china_udp_1_opt} 1 223.5.5.5
		fi
		if [ "${ss_basic_chng_china_dns_2_chk}" == "1" -a "${ss_basic_chng_china_net_2_typ}" == "udp" ];then
			check_fix_isp ${ss_basic_chng_china_udp_2_opt} 2 223.6.6.6
		fi
		if [ "${ss_basic_chng_china_dns_3_chk}" == "1" -a "${ss_basic_chng_china_net_3_typ}" == "udp" ];then
			check_fix_isp ${ss_basic_chng_china_udp_3_opt} 3 119.29.29.29
		fi
	fi

	check_user_dns(){
		local dns_para=$1
		local dns_seq=$2
		local dns_default=$3
		local dns_type=$4
		local addr port explicit_port

		{
			read -r addr
			read -r port
			read -r explicit_port
		} <<-EOF
		$(parse_dns_addr_port "${dns_para}")
		EOF

		__valid_ip46 "${addr}"
		if [ "$?" == "0" ]; then
			# ipv4
			ipset test chnroute "${addr}" >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 不是国内ip
				ipset test ignlist "${addr}" >/dev/null 2>&1
				if [ "$?" != "0" ]; then
					echo_date "⚠️ 检测到中国DNS-${dns_seq}的${dns_type} DNS：${dns_para}不是国内ip，切换为${dns_default}！"
					eval "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=\$dns_default"
					dbus set "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=$dns_default"
				fi
			fi
		elif [ "$?" == "1" ]; then
			# ipv6
			ipset test chnroute6 "${addr}" >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 不是国内ip
				ipset test ignlist6 "${addr}" >/dev/null 2>&1
				if [ "$?" != "0" ]; then
					echo_date "⚠️ 检测到中国DNS-${dns_seq}的${dns_type} DNS：${dns_para}不是国内ip，切换为${dns_default}！"
					eval "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=\$dns_default"
					dbus set "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=$dns_default"
				fi
			fi
		else
			# 不是ip，帮忙纠正
			echo_date "⚠️ 检测到中国DNS-${dns_seq}的${dns_type} DNS：${dns_para}不是正确的ip，切换为${dns_default}！"
			eval "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=\$dns_default"
			dbus set "ss_basic_chng_china_${dns_type}_${dns_seq}_usr=$dns_default"
		fi
	}
	
	# 检测用户设置的中国udp/tcp DNS-1/-2/-3，自定义dns是否为国外dns
	if [ "${ss_basic_mode}" != "6" ]; then
		# udp
		if [ "${ss_basic_chng_china_dns_1_chk}" == "1" -a "${ss_basic_chng_china_net_1_typ}" == "udp" -a "${ss_basic_chng_china_udp_1_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_udp_1_usr} 1 223.5.5.5 udp
		fi
		if [ "${ss_basic_chng_china_dns_2_chk}" == "1" -a "${ss_basic_chng_china_net_2_typ}" == "udp" -a "${ss_basic_chng_china_udp_2_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_udp_2_usr} 2 223.6.6.6 udp
		fi
		if [ "${ss_basic_chng_china_dns_3_chk}" == "1" -a "${ss_basic_chng_china_net_3_typ}" == "udp" -a "${ss_basic_chng_china_udp_3_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_udp_3_usr} 3 119.29.29.29 udp
		fi

		# tcp
		if [ "${ss_basic_chng_china_dns_1_chk}" == "1" -a "${ss_basic_chng_china_net_1_typ}" == "tcp" -a "${ss_basic_chng_china_tcp_1_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_tcp_1_usr} 1 223.5.5.5 tcp
		fi
		if [ "${ss_basic_chng_china_dns_2_chk}" == "1" -a "${ss_basic_chng_china_net_2_typ}" == "tcp" -a "${ss_basic_chng_china_tcp_2_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_tcp_2_usr} 2 223.6.6.6 tcp
		fi
		if [ "${ss_basic_chng_china_dns_3_chk}" == "1" -a "${ss_basic_chng_china_net_3_typ}" == "tcp" -a "${ss_basic_chng_china_tcp_3_opt}" == "99" ];then
			check_user_dns ${ss_basic_chng_china_tcp_3_usr} 3 119.28.28.28 tcp
		fi
		
	fi

	# 1. 避免用户乱设置给关掉，强制要求中国DNS不能三个都不选
	if [ "${ss_basic_chng_china_dns_1_chk}" != "1" -a "${ss_basic_chng_china_dns_2_chk}" != "1" -a "${ss_basic_chng_china_dns_3_chk}" != "1" ];then
		echo_date "⚠️ 检测到中国DNS-1、中国DNS-2和中国DNS-3均未开启，至少需要指定一个国内上游DNS！"
		echo_date "⤴️ 自动开启中国DNS-1和中国DNS-2！"
		ss_basic_chng_china_dns_1_chk=1
		dbus set ss_basic_chng_china_dns_1_chk=1
		ss_basic_chng_china_dns_2_chk=1
		dbus set ss_basic_chng_china_dns_2_chk=1
	fi

	# 2. 避免用户乱设置给关掉，强制要求可信DNS不能三个都不选
	if [ "${ss_basic_chng_trust_dns_1_chk}" != "1" -a "${ss_basic_chng_trust_dns_2_chk}" != "1" -a "${ss_basic_chng_trust_dns_3_chk}" != "1" ];then
		echo_date "⚠️ 检测到可信DNS-1、可信DNS-2和可信DNS-3均未开启，至少需要指定一个可信上游DNS！"
		echo_date "⤴️ 自动开启可信DNS-1和可信DNS-2！"
		ss_basic_chng_trust_dns_1_chk="1"
		dbus set ss_basic_chng_trust_dns_1_chk="1"
		ss_basic_chng_trust_dns_2_chk="1"
		dbus set ss_basic_chng_trust_dns_2_chk="1"
	fi
	
	# 3. chinadns-ng的启动参数检查
	# if [ -n "${ss_basic_chng_dns_query_times}" ];then
	# 	if [ $(number_test ${ss_basic_chng_dns_query_times}) != "0" ];then
	# 		echo_date "⚠️ chinadns-ng重复发包次数填写错误，自动更正为1！"
	# 		ss_basic_chng_dns_query_times="1"
	# 		dbus set ss_basic_chng_dns_query_times="1"
	# 	fi
	# 	if [ ${ss_basic_chng_dns_query_times} -gt "3" ];then
	# 		echo_date "⚠️ chinadns-ng重复发包次数填为${ss_basic_chng_dns_query_times}！建议此处设置不超过3！继续！"
	# 	fi
	# 	local DNS_REPEATS="repeat-times ${ss_basic_chng_dns_query_times}"
	# fi

	# 4. 生成chinadns-ng的国内DNS
	# 中国DNS-1 (直连) 🌏
	if [ "${ss_basic_chng_china_dns_1_chk}" == "1" ];then
		local CDNS_1=$(chng_upstream china 1)
		if [ "${ss_basic_dns_serverx}" == "1" ];then
			echo_date "🔍️ → chinadns-ng (china) → ${CDNS_1%%\?*}"
		else
			echo_date "🔍️ → dnsmasq → chinadns-ng (china) → ${CDNS_1%%\?*}"
		fi
	fi

	# 中国DNS-2 (直连) 🌏
	if [ "${ss_basic_chng_china_dns_2_chk}" == "1" ];then
		local CDNS_2=$(chng_upstream china 2)
		if [ "${ss_basic_dns_serverx}" == "1" ];then
			echo_date "🔍️ → chinadns-ng (china) → ${CDNS_2%%\?*}"
		else
			echo_date "🔍️ → dnsmasq → chinadns-ng (china) → ${CDNS_2%%\?*}"
		fi
	fi

	# 中国DNS-3 (直连) 🌏
	if [ "${ss_basic_chng_china_dns_3_chk}" == "1" ];then
		local CDNS_3=$(chng_upstream china 3)
		if [ "${ss_basic_dns_serverx}" == "1" ];then
			echo_date "🔍️ → chinadns-ng (china) → ${CDNS_3%%\?*}"
		else
			echo_date "🔍️ → dnsmasq → chinadns-ng (china) → ${CDNS_3%%\?*}"
		fi
	fi

	if [ "$CDNS_1" == "$CDNS_2" ] && [ "$CDNS_2" == "$CDNS_3" ]; then
		# 三个变量都相同
		if [ -n "$CDNS_1" ]; then
			#三个变量都相同，且都是非空
			echo_date "⚠️检测到三个中国DNS设置相同！请更改设置，本次仅使用第一个，关闭其余两个！"
			dbus set ss_basic_chng_china_dns_2_chk=0
			dbus set ss_basic_chng_china_dns_3_chk=0
			unset CDNS_2
			unset CDNS_3
		fi
	elif [ "$CDNS_1" == "$CDNS_2" ]; then
		# 第1和第2变量相同，但与第3不同
		if [ -n "$CDNS_1" ]; then
			echo_date "⚠️ 检测到中国DNS-1和中国DNS-2设置相同，自动关闭中国DNS-2！"
			dbus set ss_basic_chng_china_dns_2_chk=0
			unset CDNS_2
		fi
	elif [ "$CDNS_1" == "$CDNS_3" ]; then
		# 第1和第3变量相同，但与第2不同
		if [ -n "$CDNS_1" ]; then
			echo_date "⚠️ 检测到中国DNS-1和中国DNS-3设置相同，自动关闭中国DNS-3！"
			dbus set ss_basic_chng_china_dns_3_chk=0
			unset CDNS_3
		fi
	elif [ "$CDNS_2" == "$CDNS_3" ]; then
		# 第2和第3变量相同，但与第1不同
		if [ -n "$CDNS_2" ]; then
			echo_date "⚠️ 检测到中国DNS-2和中国DNS-3设置相同，自动关闭中国DNS-3！"
			dbus set ss_basic_chng_china_dns_3_chk=0
			unset CDNS_3
		fi
	fi

	# 5. 生成chinadns-ng的可信DNS
	local FDNS_SKIPPED_UDP_COUNT=0
	# 可信DNS-1 (代理) 🚀
	if [ "${ss_basic_chng_trust_dns_1_chk}" == "1" ];then
		local FDNS_1=$(chng_upstream trust 1)
		if [ -n "${FDNS_1}" ];then
			if [ "${ss_basic_dns_serverx}" == "1" ];then
				echo_date "🔍️ → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 1)") → ${FDNS_1%%\?*}"
			else
				echo_date "🔍️ → dnsmasq → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 1)") → ${FDNS_1%%\?*}"
			fi
		else
			FDNS_SKIPPED_UDP_COUNT=$((FDNS_SKIPPED_UDP_COUNT + 1))
		fi
	fi

	# 可信DNS-2 (代理) 🚀
	if [ "${ss_basic_chng_trust_dns_2_chk}" == "1" ];then
		local FDNS_2=$(chng_upstream trust 2)
		if [ -n "${FDNS_2}" ];then
			if [ "${ss_basic_dns_serverx}" == "1" ];then
				echo_date "🔍️ → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 2)") → ${FDNS_2%%\?*}"
			else
				echo_date "🔍️ → dnsmasq → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 2)") → ${FDNS_2%%\?*}"
			fi
		else
			FDNS_SKIPPED_UDP_COUNT=$((FDNS_SKIPPED_UDP_COUNT + 1))
		fi
	fi

	# 可信DNS-3 (代理) 🚀
	if [ "${ss_basic_chng_trust_dns_3_chk}" == "1" ];then
		local FDNS_3=$(chng_upstream trust 3)
		if [ -n "${FDNS_3}" ];then
			if [ "${ss_basic_dns_serverx}" == "1" ];then
				echo_date "🔍️ → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 3)") → ${FDNS_3%%\?*}"
			else
				echo_date "🔍️ → dnsmasq → chinadns-ng (trust) → $(get_proxy_type "$(get_dns_effective_net trust 3)") → ${FDNS_3%%\?*}"
			fi
		else
			FDNS_SKIPPED_UDP_COUNT=$((FDNS_SKIPPED_UDP_COUNT + 1))
		fi
	fi

	if ! { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; } && [ "${FDNS_SKIPPED_UDP_COUNT}" -gt 0 ];then
		echo_date "⚠️chinadns-ng：已跳过 ${FDNS_SKIPPED_UDP_COUNT} 个可信 UDP DNS。"
	fi
	if ! { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; } && [ -z "${FDNS_1}${FDNS_2}${FDNS_3}" ];then
		FDNS_1="tcp://8.8.8.8"
		echo_date "⚠️chinadns-ng：可信组没有可用 TCP/DoT DNS，已使用 tcp://8.8.8.8 兜底。"
	fi

	if [ "$FDNS_1" == "$FDNS_2" ] && [ "$FDNS_2" == "$FDNS_3" ]; then
		# 三个变量都相同
		if [ -n "$FDNS_1" ]; then
			#三个变量都相同，且都是非空
			echo_date "⚠️ 检测到三个可信DNS设置相同！请更改设置，本次仅使用第一个，关闭其余两个！"
			dbus set ss_basic_chng_trust_dns_2_chk=0
			dbus set ss_basic_chng_trust_dns_3_chk=0
			unset FDNS_2
			unset FDNS_3
		fi
	elif [ "$FDNS_1" == "$FDNS_2" ]; then
		# 第1和第2变量相同，但与第3不同
		if [ -n "$FDNS_1" ]; then
			echo_date "⚠️ 检测到可信DNS-1和可信DNS-2设置相同，自动关闭可信DNS-2！"
			dbus set ss_basic_chng_trust_dns_2_chk=0
			unset FDNS_2
		fi
	elif [ "$FDNS_1" == "$FDNS_3" ]; then
		# 第1和第3变量相同，但与第2不同
		if [ -n "$FDNS_1" ]; then
			echo_date "⚠️ 检测到可信DNS-1和可信DNS-3设置相同，自动关闭可信DNS-3！"
			dbus set ss_basic_chng_trust_dns_3_chk=0
			unset FDNS_3
		fi
	elif [ "$FDNS_2" == "$FDNS_3" ]; then
		# 第2和第3变量相同，但与第1不同
		if [ -n "$FDNS_2" ]; then
			echo_date "⚠️ 检测到可信DNS-2和可信DNS-3设置相同，自动关闭可信DNS-3！"
			dbus set ss_basic_chng_trust_dns_3_chk=0
			unset FDNS_3
		fi
	fi

	# [ -n "$CDNS_1" ] && echo_date "CDNS_1: $CDNS_1"
	# [ -n "$CDNS_2" ] && echo_date "CDNS_2: $CDNS_2"
	# [ -n "$CDNS_3" ] && echo_date "CDNS_3: $CDNS_3"
	# [ -n "$FDNS_1" ] && echo_date "FDNS_1: $FDNS_1"
	# [ -n "$FDNS_2" ] && echo_date "FDNS_2: $FDNS_2"
	# [ -n "$FDNS_3" ] && echo_date "FDNS_3: $FDNS_3"


	local _chng_upstream=""
	for _chng_upstream in "${CDNS_1}" "${CDNS_2}" "${CDNS_3}"; do
		[ -z "${_chng_upstream}" ] || CDNS_LINE="${CDNS_LINE}${CDNS_LINE:+,}${_chng_upstream}"
	done
	for _chng_upstream in "${FDNS_1}" "${FDNS_2}" "${FDNS_3}"; do
		[ -z "${_chng_upstream}" ] || FDNS_LINE="${FDNS_LINE}${FDNS_LINE:+,}${_chng_upstream}"
	done
	if [ -z "${CDNS_LINE}" ] || [ -z "${FDNS_LINE}" ]; then
		echo_date "❌chinadns-ng 缺少有效的国内或可信 DNS 上游，请检查地址及端口。"
		return 1
	fi

	# 3. 给出警告，可信DNS里至少需要一个tcp/dot服务器（避免因全部使用udp服务器，而服务器不支持udp导致问题）
	local F_RET=$(echo ${FDNS_LINE} | grep -E "tcp|tls")
	if [ -z "${F_RET}" ];then
		echo_date "⚠️ 警告：建议可信DNS里至少启用一个tcp/dot服务器，以避免代理节点不支持udp"
	fi

	if [ "${ss_basic_dns_serverx}" == "1" ];then
		local chng_bind_port=53
	else
		local chng_bind_port=7913
	fi

	local chng_bind_addr="::" chng_force_check=""
	if [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-}" = "1" ]; then
		chng_bind_addr="127.0.0.1"
		chng_bind_port="${FSS_SHUNT_DNS_UPSTREAM_PORT}"
		chng_force_check="1"
	fi

	# gen chinadns-ng conf
	rm -rf /tmp/chinadns_ng.conf
	cat >>"/tmp/chinadns_ng.conf" <<-EOF
		# 监听地址和端口（同时监听 UDP 与 TCP，避免 dnsmasq 或客户端 TCP DNS 查询被断开）
		bind-addr ${chng_bind_addr}
		bind-port ${chng_bind_port}

		proxy-server socks5://127.0.0.1:23456
		proxy-group gfw,black,router
		proxy-protocol tcp,tls
		
	EOF

	echo "# 国内上游" >>/tmp/chinadns_ng.conf
	for _chng_upstream in "${CDNS_1}" "${CDNS_2}" "${CDNS_3}"; do
		[ -n "${_chng_upstream}" ] || continue
		echo "china-dns ${_chng_upstream}" >>/tmp/chinadns_ng.conf
	done
	echo "" >>/tmp/chinadns_ng.conf
	echo "# 可信上游" >>/tmp/chinadns_ng.conf
	for _chng_upstream in "${FDNS_1}" "${FDNS_2}" "${FDNS_3}"; do
		[ -n "${_chng_upstream}" ] || continue
		echo "trust-dns ${_chng_upstream}" >>/tmp/chinadns_ng.conf
	done
		
	if [ "${ss_basic_chng}" == "1" ];then
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			
			# 国内优先：gfwlist黑名单模式
			chnlist-file /koolshare/ss/rules/chnlist.gz
			gfwlist-file /koolshare/ss/rules/gfwlist.gz
			default-tag chn
						
			# 收集 tag:gfw 域名的 IP，用于走代理
			add-tagchn-ip chnlist,chnlist6
			add-taggfw-ip gfwlist,gfwlist6
			
		EOF
	elif [ "${ss_basic_chng}" == "2" ];then
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			
			# 国外优先：chnlist白名单模式
			chnlist-file /koolshare/ss/rules/chnlist.gz
			gfwlist-file /koolshare/ss/rules/gfwlist.gz
			default-tag gfw
						
			# 收集 tag:chn域名的 IP，用于不走代理
			add-tagchn-ip chnlist,chnlist6
			add-taggfw-ip gfwlist,gfwlist6
			
		EOF
	elif [ "${ss_basic_chng}" == "3" ];then
		# 智能判断：chnroute模式
		# 1. 先匹配chnlist.txt内域名，用国内上游解析，并将解析ip结果存于ipset:chnlist,chnlist6中，此部分流量走直连（即使解析到海外ip）
		# 2. 再匹配gfwlist.txt内域名，用可信上游解析，并将解析ip结果存于ipset:gfwlist,gfwlist6中，此部分流量走代理（即使解析到大陆ip）
		# 3. 其余域名请求，即chnlist和gfwlist均为匹配上的，同时用国内和可信上游解析，解析结果如果是大陆ip，则走直连，如果是海外ip则走代理
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			
			# 智能判断：chnroute模式
			chnlist-file /koolshare/ss/rules/chnlist.gz
			gfwlist-file /koolshare/ss/rules/gfwlist.gz
			chnlist-first
			
			# 收集 tag:chn、tag:gfw 域名的 IP
			add-tagchn-ip chnlist,chnlist6
			add-taggfw-ip gfwlist,gfwlist6
			
		EOF
	fi
	
	# defalut
	cat >>"/tmp/chinadns_ng.conf" <<-EOF
		# 当前节点服务器域名直连解析
	EOF
	if [ -s /tmp/ss_node_domains.txt ];then
		local chng_node_ipset="ignlist,ignlist6"
		if [ "${ss_basic_node_ipv4_only:-0}" = "1" ]; then
			chng_node_ipset="ignlist"
		fi
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			group node
			group-dnl /tmp/ss_node_domains.txt
			group-upstream ${CDNS_LINE}
			group-ipset ${chng_node_ipset}

		EOF
	fi

	cat >>"/tmp/chinadns_ng.conf" <<-EOF
		# 域名白名单
		group white
		group-dnl /tmp/white_list.txt
		group-upstream ${CDNS_LINE}
		group-ipset white_list,white_list6

		# 域名黑名单
		group black
		group-dnl /tmp/black_list.txt
		group-upstream ${FDNS_LINE}
		group-ipset black_list,black_list6

		# 控制路由器内部哪些域名需要走代理
		group router
		group-dnl /koolshare/ss/rules/rotlist.txt
		group-upstream ${FDNS_LINE}
		group-ipset router,router6
		
	EOF

	if [ "${ss_basic_block_resov}" == "1" ]; then
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			group null
			group-dnl /tmp/block_list.txt
			
		EOF
	fi

	# 未匹配域名判决
	cat >>"/tmp/chinadns_ng.conf" <<-EOF
		# 测试 tag:none 域名的 IP (针对国内上游)
		ipset-name4 chnroute
		ipset-name6 chnroute6
		
	EOF
	
	if [ "${INTERNET6}" == "0" ];then
		# 检测到系统未开启ipv6功能，默认关闭所有ipv6解析
		dbus set ss_basic_internet6_flag=0
		cat >>"/tmp/chinadns_ng.conf" <<-EOF
			# ipv6请求行为：全部过滤
			no-ipv6
		EOF
	else
		dbus set ss_basic_internet6_flag=1
		local chng_drop_direc="${ss_basic_chng_ipv6_drop_direc}"
		local chng_drop_proxy="${ss_basic_chng_ipv6_drop_proxy}"
		if ipv6_proxy_allows_proxy_aaaa; then
			chng_drop_proxy="0"
			echo_date "检测到IPv6透明代理已开启，代理域名的AAAA过滤将自动关闭。"
		elif ipv6_proxy_uses_reject_fw; then
			chng_drop_proxy="1"
		fi
		local chng_no_ipv6_tags=""
		if [ "${chng_drop_direc}" = "0" ] && [ "${chng_drop_proxy}" = "1" ];then
			chng_no_ipv6_tags="tag:gfw,tag:router,tag:black,tag:none@ip:non_china"
		elif [ "${chng_drop_direc}" = "1" ] && [ "${chng_drop_proxy}" = "1" ];then
			chng_no_ipv6_tags="tag:chn,tag:white,tag:gfw,tag:router,tag:black,tag:none@ip:china,tag:none@ip:non_china"
		elif [ "${chng_drop_direc}" = "1" ] && [ "${chng_drop_proxy}" = "0" ];then
			chng_no_ipv6_tags="tag:chn,tag:white,tag:none@ip:china"
		fi
		if [ "${ss_basic_node_ipv4_only:-0}" = "1" ] && [ -s /tmp/ss_node_domains.txt ]; then
			chng_no_ipv6_tags="${chng_no_ipv6_tags:+${chng_no_ipv6_tags},}tag:node"
		fi
		if [ -n "${chng_no_ipv6_tags}" ]; then
			cat >>"/tmp/chinadns_ng.conf" <<-EOF
				# ipv6请求行为
				no-ipv6 ${chng_no_ipv6_tags}
			EOF
		fi
	fi

	# for hosts file
	prepare_chng_hosts /tmp/etc
	
	cat >>"/tmp/chinadns_ng.conf" <<-EOF
	
		# 过滤dns
		filter-qtype 64,65

		# hosts
		hosts /tmp/etc/chng_hosts
		
		# dns 缓存
		cache 8192
		cache-stale 3600
		cache-refresh 20
		cache-ignore asuscomm.com
		#cache-db /tmp/chinadns_cache.db
		
		# verdict 缓存 (用于 tag:none 域名)
		verdict-cache 8192
		verdict-cache-db /tmp/chinadns_verdict_cache.db
		
		# dns重复发包
		${DNS_REPEATS}
		
		# 详细日志
		#verbose
	EOF
	echo_date "🆗 chinadns-ng配置文件生成完毕，位于/tmp/chinadns_ng.conf"
	echo_date "⚡️ 开启chinadns-ng，用于所有域名的DNS解析..."
	rm -rf /tmp/chinadns@cache.db >/dev/null 2>&1
	rm -rf /tmp/chinadns@verdict-cache.db >/dev/null 2>&1
	rm -rf /tmp/chinadns_log.txt >/dev/null 2>&1

	local pkg_arch=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_ARCH=.+"|awk -F "=" '{print $2}'|sed 's/"//g')
	local pkg_type=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_TYPE=.+"|awk -F "=" '{print $2}'|sed 's/"//g')
	local pkg_exta=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_EXTA=.+"|awk -F "=" '{print $2}'|sed 's/"//g')

	if [ "${pkg_arch}" == "hnd_v8" -o "${pkg_arch}" == "mtk" -o "${pkg_arch}" == "ipq64" ];then
		if [ "${pkg_type}" == "full" -a "${pkg_exta}" == "_debug" ];then
			echo_date "⚡️ 开启chinadns-ng debug模式..."
			local _debug_mode=1
			#sed -i 's/#verbose/verbose/g' /tmp/chinadns_ng.conf
			#sed -i 's/#cache-db \/tmp\/chinadns_cache.db/cache-db \/tmp\/chinadns_cache.db/g' /tmp/chinadns_ng.conf
		fi
	fi
	
	if [ "${_debug_mode}" == "1" ];then
		ulimit -c unlimited
		cd /tmp
		env -i PATH="${PATH}" chinadns-ng -C /tmp/chinadns_ng.conf >/tmp/chinadns_log.txt 2>&1 &
	else
		env -i PATH="${PATH}" chinadns-ng -C /tmp/chinadns_ng.conf >/dev/null 2>&1 &
	fi
	
	if ! detect_running_status3 "chinadns-ng" "${chng_bind_port}" "0" "${chng_force_check}" "both" "${chng_bind_addr}" "return"; then
		killall chinadns-ng >/dev/null 2>&1 || true
		return 1
	fi
	echo_date "---------------------------------------------------------"
}

parse_dns_addr_port(){
	local dns_raw="$1"
	local default_port="${2:-53}"
	local addr=""
	local port="${default_port}"
	local explicit_port="0"

	case "${dns_raw}" in
	*#*)
		addr="${dns_raw%#*}"
		port="${dns_raw##*#}"
		explicit_port="1"
		;;
	\[*\]:*)
		addr="${dns_raw%\]:*}"
		addr="${addr#\[}"
		port="${dns_raw##*\]:}"
		explicit_port="1"
		;;
	*)
		if echo "${dns_raw}" | grep -Eq '^([0-9]{1,3}[.]){3}[0-9]{1,3}:[0-9]+$'; then
			addr="${dns_raw%:*}"
			port="${dns_raw##*:}"
			explicit_port="1"
		else
			addr="${dns_raw}"
		fi
		;;
	esac

	addr="${addr#\[}"
	addr="${addr%\]}"
	printf '%s\n%s\n%s\n' "${addr}" "${port}" "${explicit_port}"
}

format_dns_endpoint(){
	local dns_raw="$1"
	local default_port="${2:-53}"
	local addr port explicit_port

	{
		read -r addr
		read -r port
		read -r explicit_port
	} <<-EOF
	$(parse_dns_addr_port "${dns_raw}" "${default_port}")
	EOF

	__valid_ip46 "${addr}"
	case "$?" in
	0)
		[ "${explicit_port}" = "1" ] && echo "${addr}#${port}" || echo "${addr}"
		;;
	1)
		[ "${explicit_port}" = "1" ] && echo "${addr}#${port}" || echo "${addr}"
		;;
	*)
		echo "${dns_raw}"
		;;
	esac
}

detect_domain() {
	domain1=$(echo $1 | grep -E "^https://|^http://|/")
	domain2=$(echo $1 | grep -E "\.")
	if [ -n "${domain1}" -o -z "${domain2}" ]; then
		# url
		return 1
	else
		# domain
		return 0
	fi
}

is_domain(){
	[ -n "$1" ] || return 1
	__valid_ip46 "$1" >/dev/null 2>&1
	case "$?" in
	0|1)
		return 1
		;;
	esac
	echo $1 | awk 'BEGIN {regex = "^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$"} $0 ~ regex { print }'
}

get_proxy_type(){
	case "$1" in
	udp)
		echo "udp-relay"
		;;
	tcp|dot)
		echo "socks5"
		;;
	esac
}

get_dns_selected_net(){
	local type="$1"
	local numb="$2"
	eval echo \$ss_basic_chng_${type}_net_${numb}_typ
}

get_dns_effective_net(){
	local type="$1"
	local numb="$2"
	local net="$(get_dns_selected_net "${type}" "${numb}")"
	echo "${net}"
}

get_dns_para(){
	local type=$1
	local numb=$2
	local para=$3
	local addr="8.8.8.8"
	local port="53"
	local explicit_port=""

	# udp, tcp, dot
	local net="$(get_dns_selected_net "${type}" "${numb}")"
	case "${net}" in
	udp|tcp|dot) ;;
	*) net="udp" ;;
	esac
	
	local dns_opt=$(eval echo \$ss_basic_chng_${type}_${net}_${numb}_opt)
	local dns_usr=$(eval echo \$ss_basic_chng_${type}_${net}_${numb}_usr)
	
	if [ "${dns_opt}" == "99" ];then
		{
			read -r addr
			read -r port
			read -r explicit_port
		} <<-EOF
		$(parse_dns_addr_port "${dns_usr}")
		EOF
		[ -n "${addr}" ] || addr="8.8.8.8"
	else
		local addr="${dns_opt}"
	fi

	if [ "${para}" == "addr" ];then
		echo ${addr}
	elif [ "${para}" == "port" ];then
		echo ${port}
	fi
	
}

iter_dns_udp_relay_targets(){
	local sep="$(printf '\037')"
	if [ "${ss_basic_dns_plan}" = "1" ];then
		local numb=""
		for numb in 1 2 3
		do
			local chk="$(eval echo \$ss_basic_chng_trust_dns_${numb}_chk)"
			local net="$(get_dns_selected_net trust "${numb}")"
			if [ "${chk}" = "1" ] && [ "${net}" = "udp" ] && { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; };then
				printf '%s\037%s\037%s\037%s\037%s\n' "$((SMARTDNS_RELAY_PORT_BASE + numb - 1))" "$(get_dns_para trust "${numb}" addr)" "$(get_dns_para trust "${numb}" port)" "chinadns-ng trust DNS ${numb}" ""
			fi
		done
	elif [ "${ss_basic_dns_plan}" = "2" ] && { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; };then
		smartdns_iter_gfw_udp_relays
	fi
}

has_dns_udp_relay_targets(){
	[ -n "$(iter_dns_udp_relay_targets | sed -n '1p')" ]
}

gen_xray_dns_inbound(){
	local config_file="$1"
	local sep="$(printf '\037')"
	local relay_port addr port provider description

	[ -n "${config_file}" ] || return 1
	has_dns_udp_relay_targets || return 0

	while IFS="${sep}" read -r relay_port addr port provider description
	do
		[ -n "${relay_port}" ] || continue
		cat >>"${config_file}" <<-EOF
			{
				"tag": "dns_udp_${relay_port}",
				"listen": "127.0.0.1",
				"port": ${relay_port},
				"protocol": "dokodemo-door",
				"settings": {
					"address": "${addr}",
					"port": ${port},
					"network": "udp",
					"timeout": 0,
					"followRedirect": false
				}
			},
		EOF
	done <<-EOF
$(iter_dns_udp_relay_targets)
EOF
	return 0
}

append_xray_dns_relay_inbounds(){
	local config_file="$1"
	local tmp_file="${config_file}.dnsrelay"
	local add_file="${config_file}.dnsrelay.add"
	local sep="$(printf '\037')"
	local relay_port addr port provider description
	local entry_count=0

	[ -f "${config_file}" ] || return 1
	has_dns_udp_relay_targets || return 0

	cat > "${add_file}" <<-'EOF'
[]
EOF
	while IFS="${sep}" read -r relay_port addr port provider description
	do
		[ -n "${relay_port}" ] || continue
		if cat "${config_file}" | run jq -e --argjson port "${relay_port}" '.inbounds[]? | select(.protocol == "dokodemo-door" and .port == $port)' >/dev/null 2>&1; then
			continue
		fi
		if [ "${entry_count}" -eq 0 ];then
			cat > "${add_file}" <<-EOF
[
  {
    "tag": "dns_udp_${relay_port}",
    "listen": "127.0.0.1",
    "port": ${relay_port},
    "protocol": "dokodemo-door",
    "settings": {
      "address": "${addr}",
      "port": ${port},
      "network": "udp",
      "timeout": 0,
      "followRedirect": false
    }
  }
]
EOF
		else
			if ! cat "${add_file}" | run jq \
				--arg tag "dns_udp_${relay_port}" \
				--argjson relay_port "${relay_port}" \
				--arg addr "${addr}" \
				--argjson port "${port}" \
				'. += [{
				"tag": $tag,
				"listen": "127.0.0.1",
				"port": $relay_port,
				"protocol": "dokodemo-door",
				"settings": {
					"address": $addr,
					"port": $port,
					"network": "udp",
					"timeout": 0,
					"followRedirect": false
				}
			}]' > "${add_file}.tmp"; then
				rm -rf "${add_file}" "${add_file}.tmp" >/dev/null 2>&1
				return 1
			fi
			mv -f "${add_file}.tmp" "${add_file}"
		fi
		entry_count=$((entry_count + 1))
	done <<-EOF
$(iter_dns_udp_relay_targets)
EOF

	if [ "${entry_count}" -eq 0 ];then
		rm -rf "${add_file}" >/dev/null 2>&1
		return 0
	fi
	if ! cat "${config_file}" | run jq --slurpfile relays "${add_file}" '.inbounds += $relays[0]' > "${tmp_file}"; then
		rm -rf "${tmp_file}" "${add_file}" >/dev/null 2>&1
		return 1
	fi
	mv -f "${tmp_file}" "${config_file}"
	rm -rf "${add_file}" >/dev/null 2>&1
	return 0
}

record_chain_bypass_host_or_ip() {
	local host="$1"
	local resolved_ip=""

	[ -n "${host}" ] || return 0
	case "${host}" in
	127.*|::1|localhost)
		return 0
		;;
	esac
	if printf '%s' "${host}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
		case " ${FSS_CHAIN_EXTRA_BYPASS_IPS:-} " in
		*" ${host} "*) ;;
		*) FSS_CHAIN_EXTRA_BYPASS_IPS="${FSS_CHAIN_EXTRA_BYPASS_IPS:+${FSS_CHAIN_EXTRA_BYPASS_IPS} }${host}" ;;
		esac
		ipset -! add ignlist "${host}" >/dev/null 2>&1 || true
		return 0
	fi
	if printf '%s' "${host}" | grep -Fq ':'; then
		case " ${FSS_CHAIN_EXTRA_BYPASS_IPS:-} " in
		*" ${host} "*) ;;
		*) FSS_CHAIN_EXTRA_BYPASS_IPS="${FSS_CHAIN_EXTRA_BYPASS_IPS:+${FSS_CHAIN_EXTRA_BYPASS_IPS} }${host}" ;;
		esac
		ipset -! add ignlist6 "${host}" >/dev/null 2>&1 || true
		return 0
	fi
	if [ -x "/koolshare/bin/dnsclient" ]; then
		local chain_dns_flag="-46"
		if [ "${ss_basic_node_ipv4_only:-0}" = "1" ]; then
			chain_dns_flag="-4"
		fi
		resolved_ip="$(run dnsclient ${chain_dns_flag} -p 53 -t 1 -i 1 @127.0.0.1 "${host}" 2>/dev/null | head -n1)" || resolved_ip=""
		if [ "${ss_basic_node_ipv4_only:-0}" = "1" ] && [ -n "${resolved_ip}" ]; then
			printf '%s' "${resolved_ip}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || resolved_ip=""
		fi
	fi
	if [ -z "${resolved_ip}" ] && type nslookup >/dev/null 2>&1; then
		resolved_ip="$(nslookup "${host}" 2>/dev/null | awk '/^Address [0-9]+: /{print $3}' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | grep -v '^127\.' | head -n1)" || resolved_ip=""
	fi
	if [ -n "${resolved_ip}" ]; then
		record_chain_bypass_host_or_ip "${resolved_ip}"
	fi
	return 0
}

record_chain_bypass_addrs_from_config() {
	local config_file="$1"
	local addr=""

	[ -s "${config_file}" ] || return 0
	while IFS= read -r addr
	do
		[ -n "${addr}" ] || continue
		record_chain_bypass_host_or_ip "${addr}"
	done <<-EOF
$(run jq -r '
	(.outbounds // [])
	| map(select((.protocol // "") != "freedom" and (.protocol // "") != "blackhole" and (.protocol // "") != "dns"))
	| map(
		[
			(.settings.vnext[]?.address // empty),
			(.settings.servers[]?.address // empty),
			(.settings.address // empty)
		] | .[]
	)
	| map(select(type == "string" and length > 0))
	| unique
	| .[]
' "${config_file}" 2>/dev/null)
EOF
	return 0
}

validate_chain_proxy_preflight() {
	local cur_id="${ssconf_basic_node:-}"
	local default_target="" webrtc_target="" ipv6_target="" rule_targets="" target="" base_id="" dialer_ov="" checked=" "

	[ -n "${cur_id}" ] || cur_id="$(fss_get_current_node_id)" || return 1
	if ! fss_chain_resolve_node_hops "${cur_id}" >/dev/null; then
		echo_date "❌节点 #${cur_id} 链式代理启动前校验失败：${FSS_CHAIN_ERROR_REASON}"
		return 1
	fi
	[ "${ss_basic_mode}" = "7" ] || return 0
	fss_require_shunt_lib || return 1
	rule_targets="$(fss_shunt_prepare_runtime list_targets)" || return 1
	if type fss_shunt_get_effective_default_spec >/dev/null 2>&1; then
		default_target="$(fss_shunt_get_effective_default_spec)" || return 1
	else
		default_target="$(fss_shunt_get_effective_default_target)" || return 1
	fi
	webrtc_target="$(fss_shunt_get_webrtc_proxy_target)" || return 1
	if type fss_shunt_get_ipv6_proxy_target >/dev/null 2>&1; then
		ipv6_target="$(fss_shunt_get_ipv6_proxy_target 2>/dev/null)" || ipv6_target=""
	fi
	checked=" ${cur_id} "
	while IFS= read -r target; do
		[ -n "${target}" ] || continue
		case "${checked}" in *" ${target} "*) continue ;; esac
		checked="${checked}${target} "
		fss_shunt_target_is_special "${target}" && continue
		base_id="${target%%:*}"
		dialer_ov=""
		case "${target}" in
		*:*) dialer_ov="${target#*:}" ;;
		esac
		if type fss_chain_resolve_target_hops >/dev/null 2>&1; then
			if ! fss_chain_resolve_target_hops "${base_id}" "${dialer_ov}" >/dev/null; then
				echo_date "❌分流节点 #${target} 链式代理启动前校验失败：${FSS_CHAIN_ERROR_REASON}"
				return 1
			fi
		else
			if ! fss_chain_resolve_node_hops "${base_id}" >/dev/null; then
				echo_date "❌分流节点 #${target} 链式代理启动前校验失败：${FSS_CHAIN_ERROR_REASON}"
				return 1
			fi
		fi
	done <<-EOF
${default_target}
${webrtc_target}
${ipv6_target}
${rule_targets}
EOF
	return 0
}

can_reuse_wan_xray_config() {
	local config_file="$1"
	local node_id="${2:-${ssconf_basic_node:-}}"

	[ -n "${WAN_ACTION}" ] && [ -s "${config_file}" ] || return 1
	[ -n "${node_id}" ] || node_id="$(fss_get_current_node_id 2>/dev/null)" || return 1
	[ -n "${node_id}" ] || return 1
	if type fss_node_get_dialer_proxy_meta >/dev/null 2>&1; then
		fss_node_get_dialer_proxy_meta "${node_id}" >/dev/null 2>&1 || return 1
		if [ -n "${FSS_NODE_DIALER_PROXY}" ] || [ "${FSS_NODE_DIALER_PROXY_UNRESOLVED}" = "1" ]; then
			return 1
		fi
	fi
	if type fss_node_has_custom_multi_outbounds >/dev/null 2>&1 && fss_node_has_custom_multi_outbounds "${node_id}"; then
		return 1
	fi
	if run jq -e '
		(.outbounds // []) as $obs
		| (
			($obs | map(select((.protocol // "") != "freedom" and (.protocol // "") != "blackhole" and (.protocol // "") != "dns")) | length) > 1
			or any($obs[]?; ((.streamSettings.sockopt.dialerProxy // "") != "") or ((.proxySettings.tag // "") != ""))
		)
	' "${config_file}" >/dev/null 2>&1; then
		return 1
	fi
	if [ "${ss_basic_mode:-2}" != "7" ]; then
		if [ "${ss_basic_xray_node_hot_switch:-0}" = "1" ]; then
			if [ "${ss_basic_type:-}" != "0" ] || [ "${ss_basic_ss_obfs:-}" != "tls" ]; then
				if ! run jq -e '
					(.api.tag // "") == "api"
					and any(.inbounds[]?; .tag == "api-in" and .port == 10085)
					and any(.routing.rules[]?; ((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$")))
				' "${config_file}" >/dev/null 2>&1; then
					return 1
				fi
			fi
		else
			if run jq -e 'any(.inbounds[]?; .tag == "api-in" or .port == 10085)' "${config_file}" >/dev/null 2>&1; then
				return 1
			fi
		fi
	fi
	return 0
}

apply_xray_chain_proxy_to_config() {
	local config_file="$1"
	local node_id="${2:-${ssconf_basic_node:-}}"
	local hops=""
	local dep_ids_file=""
	local hop_id=""
	local first_hop=""
	local extra_arr_file=""
	local tmp_file=""
	local src_out=""
	local src_extra=""
	local chain_label=""

	[ -s "${config_file}" ] || return 1
	[ -n "${node_id}" ] || node_id="$(fss_get_current_node_id)" || return 1
	if ! fss_chain_resolve_node_hops "${node_id}" >/dev/null; then
		echo_date "❌链式代理配置失败：${FSS_CHAIN_ERROR_REASON}"
		return 1
	fi
	hops="${FSS_CHAIN_RESOLVED_HOPS}"
	record_chain_bypass_addrs_from_config "${config_file}"
	first_hop="$(printf '%s\n' "${hops}" | sed -n '2p')"
	[ -n "${first_hop}" ] || return 0

	fss_require_shunt_lib >/dev/null 2>&1 || {
		echo_date "❌链式代理配置失败：无法加载分流出站生成库。"
		return 1
	}
	mkdir -p "${FSS_SHUNT_RUNTIME_DIR:-/tmp/fancyss_shunt}" >/dev/null 2>&1 || return 1
	dep_ids_file="${FSS_SHUNT_RUNTIME_DIR:-/tmp/fancyss_shunt}/chain_single_ids.$$"
	printf '%s\n' "${hops}" | sed '1d' | sed '/^$/d' | awk '!seen[$0]++' > "${dep_ids_file}" || return 1
	if ! fss_shunt_try_prepare_webtest_outbounds "${dep_ids_file}"; then
		rm -f "${dep_ids_file}" >/dev/null 2>&1
		echo_date "❌链式代理配置失败：生成前置代理出站配置失败。"
		return 1
	fi

	extra_arr_file="${config_file}.chain_obs.$$"
	printf '[]\n' > "${extra_arr_file}" || {
		rm -f "${dep_ids_file}" "${extra_arr_file}" >/dev/null 2>&1
		return 1
	}

	while IFS= read -r hop_id
	do
		[ -n "${hop_id}" ] || continue
		src_out="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_outbounds.json"
		src_extra="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_extra_outbounds.json"
		if [ ! -s "${src_out}" ]; then
			rm -f "${dep_ids_file}" "${extra_arr_file}" >/dev/null 2>&1
			echo_date "❌链式代理配置失败：前置代理节点 #${hop_id} 出站文件缺失。"
			return 1
		fi
		if ! run jq --slurpfile ob "${src_out}" '. + [$ob[0]]' "${extra_arr_file}" > "${extra_arr_file}.tmp" 2>/dev/null; then
			rm -f "${dep_ids_file}" "${extra_arr_file}" "${extra_arr_file}.tmp" >/dev/null 2>&1
			return 1
		fi
		mv -f "${extra_arr_file}.tmp" "${extra_arr_file}"
		if [ -s "${src_extra}" ]; then
			if ! run jq --slurpfile ex "${src_extra}" '. + ($ex[0] // [])' "${extra_arr_file}" > "${extra_arr_file}.tmp" 2>/dev/null; then
				rm -f "${dep_ids_file}" "${extra_arr_file}" "${extra_arr_file}.tmp" >/dev/null 2>&1
				return 1
			fi
			mv -f "${extra_arr_file}.tmp" "${extra_arr_file}"
		fi
	done < "${dep_ids_file}"
	rm -f "${dep_ids_file}" >/dev/null 2>&1

	tmp_file="${config_file}.chain.$$"
	if ! run jq --arg dp "proxy${first_hop}" --slurpfile deps "${extra_arr_file}" '
		def attach_dp($ob; $dp):
			if (($ob.protocol // "") == "freedom" or ($ob.protocol // "") == "blackhole" or ($ob.protocol // "") == "dns") then
				$ob
			elif (($ob.streamSettings.sockopt.dialerProxy // "") != "" or ($ob.proxySettings.tag // "") != "") then
				$ob
			else
				($ob
					| .streamSettings = ((.streamSettings // {}) | if type == "object" then . else {} end)
					| .streamSettings.sockopt = (((.streamSettings.sockopt // {}) | if type == "object" then . else {} end) + {"dialerProxy": $dp}))
			end;
		(.outbounds // []) as $base
		| ($base | map(attach_dp(.; $dp))) as $patched_base
		| ($patched_base + $deps[0]) as $all
		| ($all | map(.tag // empty) | map(select(length > 0))) as $tags
		| if ($tags | unique | length) != ($tags | length) then error("duplicate outbound tag")
		  else .outbounds = $all end
	' "${config_file}" > "${tmp_file}" 2>/dev/null; then
		rm -f "${tmp_file}" "${extra_arr_file}" >/dev/null 2>&1
		echo_date "❌链式代理配置失败：合并前置代理出站失败，请检查自定义出站与前置节点的 tag 是否重名。"
		return 1
	fi
	rm -f "${extra_arr_file}" >/dev/null 2>&1
	mv -f "${tmp_file}" "${config_file}" || return 1
	record_chain_bypass_addrs_from_config "${config_file}"
	chain_label="$(fss_chain_format_path_label "${node_id}" 2>/dev/null)" || chain_label="#${node_id} -> #${first_hop}"
	echo_date "🔗已注入链式代理出站：${chain_label}"
	return 0
}

prepare_single_node_ipv6_outbound_json() {
	local target_id="$1"
	local out_file="$2"
	local extra_out_file="${3:-}"
	local ids_file=""
	local hops=""
	local hop_id=""
	local src_out=""
	local src_extra=""
	local srv_addr=""

	[ -n "${target_id}" ] && [ -n "${out_file}" ] || return 1
	fss_require_shunt_lib >/dev/null 2>&1 || return 1
	if type fss_shunt_target_is_proxy_node >/dev/null 2>&1 && ! fss_shunt_target_is_proxy_node "${target_id}"; then
		return 1
	fi
	if type fss_chain_resolve_node_hops >/dev/null 2>&1; then
		if ! hops="$(fss_chain_resolve_node_hops "${target_id}" 2>/dev/null)"; then
			echo_date "⚠️IPv6出口节点[#${target_id}]链式代理校验失败：${FSS_CHAIN_ERROR_REASON}"
			return 1
		fi
	else
		hops="${target_id}"
	fi
	mkdir -p "${FSS_SHUNT_RUNTIME_DIR:-/tmp/fancyss_shunt}" >/dev/null 2>&1 || return 1
	ids_file="${FSS_SHUNT_RUNTIME_DIR:-/tmp/fancyss_shunt}/ipv6_single_ids.$$"
	printf '%s\n' "${hops}" | sed '/^$/d' | awk '!seen[$0]++' > "${ids_file}" || return 1
	if ! fss_shunt_try_prepare_webtest_outbounds "${ids_file}"; then
		rm -f "${ids_file}" >/dev/null 2>&1
		return 1
	fi
	src_out="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${target_id}_outbounds.json"
	if [ ! -s "${src_out}" ]; then
		rm -f "${ids_file}" >/dev/null 2>&1
		return 1
	fi
	cp -f "${src_out}" "${out_file}" || {
		rm -f "${ids_file}" >/dev/null 2>&1
		return 1
	}
	if [ -n "${extra_out_file}" ]; then
		printf '[]\n' > "${extra_out_file}"
		src_extra="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${target_id}_extra_outbounds.json"
		if [ -s "${src_extra}" ]; then
			run jq --slurpfile ex "${src_extra}" '. + ($ex[0] // [])' "${extra_out_file}" > "${extra_out_file}.tmp" 2>/dev/null && mv -f "${extra_out_file}.tmp" "${extra_out_file}"
		fi
		while IFS= read -r hop_id
		do
			[ -n "${hop_id}" ] || continue
			[ "${hop_id}" = "${target_id}" ] && continue
			src_out="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_outbounds.json"
			src_extra="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_extra_outbounds.json"
			[ -s "${src_out}" ] || {
				rm -f "${ids_file}" "${extra_out_file}" >/dev/null 2>&1
				return 1
			}
			run jq --slurpfile ob "${src_out}" '. + [$ob[0]]' "${extra_out_file}" > "${extra_out_file}.tmp" 2>/dev/null && mv -f "${extra_out_file}.tmp" "${extra_out_file}"
			if [ -s "${src_extra}" ]; then
				run jq --slurpfile ex "${src_extra}" '. + ($ex[0] // [])' "${extra_out_file}" > "${extra_out_file}.tmp" 2>/dev/null && mv -f "${extra_out_file}.tmp" "${extra_out_file}"
			fi
		done < "${ids_file}"
	fi
	rm -f "${ids_file}" >/dev/null 2>&1
	srv_addr="$(run jq -r '[.settings.vnext[]?.address, .settings.servers[]?.address, .settings.address] | map(select(type == "string" and length > 0)) | .[0] // empty' "${out_file}" 2>/dev/null)"
	if [ -n "${srv_addr}" ]; then
		FSS_IPV6_EXIT_SERVER_ADDR="${srv_addr}"
	fi
	return 0
}

fss_xray_gomemlimit() {
	local override="${ss_basic_xray_gomemlimit:-}"
	case "${override}" in
	*[!0-9A-Za-z]*|'') override="" ;;
	esac
	if [ -n "${override}" ] && printf '%s' "${override}" | grep -Eq '^[0-9]+(MiB|GiB|B)$'; then
		printf '%s\n' "${override}"
		return 0
	fi
	local meminfo="${FSS_PROC_MEMINFO:-/proc/meminfo}"
	local total_kb=""
	if [ -r "${meminfo}" ]; then
		total_kb="$(awk '/^MemTotal:/ {print $2; exit}' "${meminfo}" 2>/dev/null)"
	fi
	case "${total_kb}" in
	''|*[!0-9]*)
		printf '128MiB\n'
		return 0
		;;
	esac
	if [ "${total_kb}" -le 262144 ]; then
		printf '64MiB\n'
	elif [ "${total_kb}" -le 524288 ]; then
		printf '128MiB\n'
	elif [ "${total_kb}" -le 1048576 ]; then
		printf '256MiB\n'
	else
		printf '384MiB\n'
	fi
}

fss_xray_apply_longrun_tuning() {
	local config_file="$1"
	local tmp_file="${config_file}.tune.$$"
	[ -f "${config_file}" ] || return 1
	if ! run jq '
		.policy = (.policy // {}) |
		.policy.levels = (.policy.levels // {}) |
		.policy.levels["0"] = (
			{
				"handshake": 4,
				"connIdle": 120,
				"uplinkOnly": 2,
				"downlinkOnly": 5,
				"bufferSize": 128
			} + (.policy.levels["0"] // {})
		) |
		if (.outbounds | type) == "array" then
			.outbounds |= map(
				if (.protocol // "") as $p | ($p == "vmess" or $p == "vless" or $p == "trojan" or $p == "shadowsocks" or $p == "socks" or $p == "http") then
					.streamSettings = (.streamSettings // {}) |
					(.streamSettings.sockopt // {}) as $sockopt |
					.streamSettings.sockopt = (
						if ((($sockopt.tcpKeepAliveIdle? // 0) | type == "number" and . < 0) or
						    (($sockopt.tcpKeepAliveInterval? // 0) | type == "number" and . < 0)) then
							# Xray rejects mixed negative/positive KeepAlive values. A negative
							# value is the explicit disable knob, so do not fill the missing
							# companion with a positive default.
							$sockopt
						else
							{
								"tcpKeepAliveIdle": 60,
								"tcpKeepAliveInterval": 15
							} + $sockopt
						end
					)
				else
					.
				end
			)
		else
			.
		end
	' "${config_file}" > "${tmp_file}"; then
		rm -f "${tmp_file}" >/dev/null 2>&1 || true
		return 1
	fi
	mv -f "${tmp_file}" "${config_file}"
}

append_xray_ipv6_tproxy_inbound() {
	local config_file="$1"
	local tmp_file="${config_file}.ipv6"
	local out_json="${config_file}.ipv6_out.$$"
	local extra_json="${config_file}.ipv6_extra.$$"
	local rt_mode="$(ipv6_proxy_runtime_mode)"
	local target_id=""

	[ -f "${config_file}" ] || return 1
	case "${rt_mode}" in
	off|reject_fw|direct_bypass)
		return 0
		;;
	tproxy_v6)
		if [ "${ss_basic_mode}" != "7" ] && [ "$(get_ipv6_proxy_outbound_mode)" = "node" ]; then
			target_id="$(ipv6_proxy_resolve_node_id 2>/dev/null)" || target_id=""
			if [ -z "${target_id}" ] || ! prepare_single_node_ipv6_outbound_json "${target_id}" "${out_json}" "${extra_json}"; then
				rm -f "${out_json}" "${extra_json}" >/dev/null 2>&1
				echo_date "⚠️单节点模式加载IPv6出口节点[${target_id:-空}]出站配置失败，已安全回退为【拦截并回退IPv4（reject）】。"
				FSS_IPV6_RUNTIME_MODE="reject_fw"
				return 0
			fi
			[ -s "${extra_json}" ] || printf '[]\n' > "${extra_json}"
			if ! run jq --slurpfile v6ob "${out_json}" --slurpfile v6deps "${extra_json}" '
				($v6ob[0] + {"tag": "fss_ipv6_out"}) as $ob |
				((.outbounds // []) | map(select(.tag != "fss_ipv6_out"))) as $base_obs |
				($base_obs + [$ob]) as $with_main |
				($with_main | map(select(.tag != null) | {key: .tag, value: .}) | from_entries) as $seen_tags |
				(reduce ($v6deps[0] // [])[] as $d ({"seen": $seen_tags, "items": []};
					($d.tag // "") as $t |
					if .seen[$t] == $d then .
					elif .seen[$t] then error("conflicting IPv6 dependency tag")
					else .seen[$t] = $d | .items += [$d]
					end
				)).items as $dedup_deps |
				.inbounds = ((.inbounds // []) | map(select(.tag != "tproxy-in-v6" and .port != 3334))) + [{
					"tag": "tproxy-in-v6",
					"listen": "0.0.0.0",
					"port": 3334,
					"protocol": "dokodemo-door",
					"settings": {
						"network": "tcp,udp",
						"followRedirect": true
					}
				}] |
				.outbounds = ($with_main + $dedup_deps) |
				.routing = (.routing // {}) |
				.routing.domainStrategy = (.routing.domainStrategy // "AsIs") |
				.routing.rules = [{
					"type": "field",
					"ruleTag": "fss_in_ipv6_exit",
					"inboundTag": ["tproxy-in-v6"],
					"network": "tcp,udp",
					"outboundTag": "fss_ipv6_out"
				}] + ((.routing.rules // []) | map(select(.ruleTag != "fss_in_ipv6_exit")))
			' "${config_file}" > "${tmp_file}"; then
				rm -f "${tmp_file}" "${out_json}" "${extra_json}" >/dev/null 2>&1
				echo_date "⚠️注入单节点IPv6出口节点配置失败，已安全回退为【拦截并回退IPv4（reject）】。"
				FSS_IPV6_RUNTIME_MODE="reject_fw"
				return 0
			fi
			rm -f "${out_json}" "${extra_json}" >/dev/null 2>&1
			mv -f "${tmp_file}" "${config_file}"
			record_chain_bypass_addrs_from_config "${config_file}"
			echo_date "✅️ 已在单节点Xray配置中注入独立IPv6出口节点[#${target_id}]（入站端口 3334 -> fss_ipv6_out）。"
			return 0
		fi
		;;
	esac

	# Reuse the existing 3333 transparent proxy inbound for both IPv4 and IPv6.
	if cat "${config_file}" | run jq -e '.inbounds[]? | select(.protocol == "dokodemo-door" and .port == 3333)' >/dev/null 2>&1; then
		return 0
	fi
	if ! cat "${config_file}" | run jq '.inbounds += [{"listen":"0.0.0.0","port":3333,"protocol":"dokodemo-door","settings":{"network":"tcp,udp","followRedirect":true}}]' >"${tmp_file}"; then
		rm -rf "${tmp_file}" >/dev/null 2>&1
		return 1
	fi
	mv "${tmp_file}" "${config_file}"
}

fss_node_is_custom_json_ineligible() {
	local node_id="$1"
	local node_type="" use_json="" json_text=""

	[ -n "${node_id}" ] || return 1
	if type fss_node_has_custom_multi_outbounds >/dev/null 2>&1 && fss_node_has_custom_multi_outbounds "${node_id}"; then
		return 0
	fi
	if type fss_get_node_field_plain >/dev/null 2>&1; then
		node_type="$(fss_get_node_field_plain "${node_id}" "type" 2>/dev/null || true)"
		if [ "${node_type}" = "3" ]; then
			use_json="$(fss_get_node_field_plain "${node_id}" "v2ray_use_json" 2>/dev/null || true)"
			[ "${use_json}" = "1" ] || return 1
			json_text="$(fss_get_node_field_plain "${node_id}" "v2ray_json" 2>/dev/null || true)"
		elif [ "${node_type}" = "4" ]; then
			use_json="$(fss_get_node_field_plain "${node_id}" "xray_use_json" 2>/dev/null || true)"
			[ "${use_json}" = "1" ] || return 1
			json_text="$(fss_get_node_field_plain "${node_id}" "xray_json" 2>/dev/null || true)"
		else
			return 1
		fi
	else
		node_type="${ss_basic_type:-}"
		if [ "${node_type}" = "3" ] && [ "${ss_basic_v2ray_use_json:-0}" = "1" ]; then
			json_text="$(printf '%s' "${ss_basic_v2ray_json:-}" | base64_decode 2>/dev/null || true)"
		elif [ "${node_type}" = "4" ] && [ "${ss_basic_xray_use_json:-0}" = "1" ]; then
			json_text="$(printf '%s' "${ss_basic_xray_json:-}" | base64_decode 2>/dev/null || true)"
		else
			return 1
		fi
	fi
	[ -n "${json_text}" ] || return 0
	! printf '%s' "${json_text}" | run jq -e '
		(type == "object")
		and (.inbounds == null)
		and (.dns == null)
		and (.routing == null)
		and (.policy == null)
		and (.stats == null)
		and (.fakedns == null)
		and (.observatory == null)
		and (.burstObservatory == null)
		and (.reverse == null)
		and (.metrics == null)
		and (
			((.outbounds | type) == "array" and (.outbounds | length) == 1)
			or ((.outbounds == null) and (.outbound | type) == "object")
		)
	' >/dev/null 2>&1
}

fss_xray_attach_hot_switch_skeleton() {
	local config_file="$1"
	local node_id="${2:-${ssconf_basic_node:-}}"
	local tmp_file="${config_file}.hotskel.$$"
	local primary_tag=""

	[ -f "${config_file}" ] || return 1
	[ "${ss_basic_mode:-2}" != "7" ] || return 0
	[ "${ss_basic_xray_node_hot_switch:-0}" = "1" ] || return 0
	if [ "${ss_basic_type:-}" = "0" ] && [ "${ss_basic_ss_obfs:-}" = "tls" ]; then
		return 0
	fi
	[ -n "${node_id}" ] || {
		type fss_get_current_node_id >/dev/null 2>&1 && node_id="$(fss_get_current_node_id 2>/dev/null || true)"
	}
	case "${node_id}" in
	''|*[!0-9]*)
		return 0
		;;
	esac
	if fss_node_is_custom_json_ineligible "${node_id}"; then
		return 0
	fi
	primary_tag="proxy${node_id}"

	if ! run jq --arg primary_tag "${primary_tag}" '
		(.outbounds // []) as $obs
		| (.routing.rules // []) as $rules
		| ($obs | map((.streamSettings.sockopt.dialerProxy // ""), (.proxySettings.tag // "")) | map(select(type == "string" and length > 0))) as $ref_tags
		| (if ($obs | type == "array" and length >= 1) then ($obs[0].tag // "") else "" end) as $orig0
		| (if ($obs | type == "array" and length >= 1) then ($obs[0].protocol // "") else "" end) as $proto0
		| (
			($obs | type == "array" and length >= 1)
			and ($proto0 != "freedom" and $proto0 != "blackhole" and $proto0 != "dns" and $proto0 != "")
			and (
				($orig0 == "" or $orig0 == "proxy" or $orig0 == $primary_tag)
				or (($ref_tags | index($orig0)) == null)
			)
			and (
				(($obs[1:] // []) | map(select(
					(.tag // "") as $t
					| ($t != "fss_ipv6_out")
					and ($t != "api")
					and (($t == "") or (($ref_tags | index($t)) == null))
				)) | length) == 0
			)
			and (
				(($obs[1:] // []) | map(select((.tag // "") == $primary_tag)) | length) == 0
			)
			and (
				($rules | map(select(
					(.inboundTag != ["api-in"])
					and ((.ruleTag // "") != "fss_in_ipv6_exit")
					and ((((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$")) | not))
				)) | length) == 0
			)
		) as $eligible
		| if ($eligible | not) then
			.
		  else
			($rules | map(select((.ruleTag // "") == "fss_in_ipv6_exit"))) as $ipv6_rules
			| .api = {
				"tag": "api",
				"services": ["HandlerService", "RoutingService"]
			}
			| .inbounds = (
				((.inbounds // [])
					| map(select((.tag // "") != "api-in" and .port != 10085))
					| map(
						if (.protocol == "socks" and .port == 23456) then .tag = "socks-in"
						elif (.protocol == "dokodemo-door" and .port == 3333) then .tag = "tproxy-in"
						else .
						end
					)
				) + [{
					"tag": "api-in",
					"listen": "127.0.0.1",
					"port": 10085,
					"protocol": "dokodemo-door",
					"settings": {
						"address": "127.0.0.1"
					}
				}]
			)
			| .outbounds = (
				[($obs[0] + {"tag": $primary_tag})]
				+ (($obs[1:] // []) | map(select((.tag // "") != "api")))
				+ [{
					"tag": "api",
					"protocol": "freedom",
					"settings": {}
				}]
			)
			| .routing = (.routing // {})
			| .routing.domainStrategy = (.routing.domainStrategy // "AsIs")
			| .routing.rules = (
				[{
					"type": "field",
					"inboundTag": ["api-in"],
					"outboundTag": "api"
				}]
				+ $ipv6_rules
				+ [{
					"type": "field",
					"ruleTag": "fss_default",
					"network": "tcp,udp",
					"outboundTag": $primary_tag
				}]
			)
		  end
	' "${config_file}" > "${tmp_file}" 2>/dev/null; then
		rm -f "${tmp_file}" >/dev/null 2>&1 || true
		return 1
	fi
	mv -f "${tmp_file}" "${config_file}"
}

get_dns(){
	local type=$1
	local numb=$2

	# udp, tcp, dot
	local net="$(get_dns_selected_net "${type}" "${numb}")"
	local eff_net="$(get_dns_effective_net "${type}" "${numb}")"
	case "${net}" in
	udp|tcp|dot) ;;
	*) net="udp" ;;
	esac
	
	local dns_opt=$(eval echo \$ss_basic_chng_${type}_${net}_${numb}_opt)
	local dns_usr=$(eval echo \$ss_basic_chng_${type}_${net}_${numb}_usr)

	if [ "${type}" = "trust" ] && ! { type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp_dns_relay || { ! type proxy_core_supports_udp_dns_relay >/dev/null 2>&1 && proxy_core_supports_udp; }; } && [ "${net}" = "udp" ];then
		return 0
	fi

	if [ "${eff_net}" == "dot" ];then
		eff_net=tls
	fi

	if [ "${net}_${type}_${numb}" == "udp_trust_1" ];then
		local _port=1055
	elif [ "${net}_${type}_${numb}" == "udp_trust_2" ];then
		local _port=1056
	elif [ "${net}_${type}_${numb}" == "udp_trust_3" ];then
		local _port=1057
	fi
	
	if [ "${dns_opt}" == "99" ];then
		dns_usr=$(format_dns_endpoint "${dns_usr}")

		if [ "${eff_net}" == "udp" ];then
			if [ "${type}" == "trust" ];then
				echo "udp://127.0.0.1#${_port}?count=0?life=0"
			else
				echo "udp://${dns_usr}?count=0?life=0"
			fi
		else
			echo "${eff_net}://${dns_usr}"
		fi
	else
		if [ "${eff_net}" == "udp" ];then
			if [ "${type}" == "trust" ];then
				echo "udp://127.0.0.1#${_port}?count=0?life=0"
			else
				echo "udp://${dns_opt}?count=0?life=0"
			fi
		else
			echo "${eff_net}://${dns_opt}"
		fi
	fi
}

fss_add_router_static_dns_ips() {
	local _router_hdr=""
	local _timeout_args=""
	local _ip=""

	# router is also a 24h dynamic DNS set. Fixed upstream DNS addresses must
	# explicitly use timeout 0 or they expire after 24h with the set default.
	# Pre-timeout legacy sets reject the timeout option, so keep plain add as
	# the compatibility path.
	_router_hdr="$(ipset list -t router </dev/null 2>/dev/null | sed -n '/^Header:/p')"
	case "${_router_hdr}" in
	*timeout*) _timeout_args="timeout 0" ;;
	esac

	for _ip in 8.8.8.8 8.8.4.4 1.1.1.1 9.9.9.9 9.9.9.10 9.9.9.11 149.112.112.112 149.112.112.11 149.112.112.10; do
		if [ -n "${_timeout_args}" ]; then
			ipset -! add router "${_ip}" timeout 0 >/dev/null 2>&1 || true
		else
			ipset -! add router "${_ip}" >/dev/null 2>&1 || true
		fi
	done
}

add_white_black() {
	# 白名单： 
	# 1. ignlist	 (ipv4 + ipv6保留地址, host地址如: router.asuscomm.com)
	# 2. chnlist	 (大陆域名，由网络整理，由fancyss更新推送)
	# 3. chnlist_ext (大陆域名-扩展，由fancyss整理 + 推送)
	# 4. chnroute   （ip/cidr, ，由网络整理，由fancyss更新推送）
	# 4. white_list （doamin, user define）
	# 5. white_list （ip/cidr, user define）
	
	# 黑名单： 
	# 1. gfwlist	 (被墙域名，来自网络整理，由fancyss更新推送)
	# 2. gfwlist_ext (被墙名单-扩展：包括ip、域名，由fancyss更新推送)
	# 3. black_list （doamin, user define）
	# 4. black_list （ip/cidr, user define）
	#
	# 黑名单-机内
	# 1. router		 (在nat output中单独处理，控制机内走tcp代理的名单)
	# ----------------------------------------------------------------------
	# 1.  gfw黑名单模式 ：
	#     构想：{gfwlist}走代理，其他走直连
	#     加黑：{gfwlist,black_list}走代理，其他走直连
	#     加白：{white_list}走直连，{gfwlist,black_list}走代理，其他走直连（white black冲突的话，以white为优先）
	#           {white_list}需要在{gfwlist}之前，不然不能达到{white_list}不走代理的目的
	#	  问题：{ignlist}理论上不需要处理，但是{gfwlist,black_list}是有可能解析到127.0.0.1的，会导致出问题，所以还是需要处理下：
	#     修正：{ignlist,white_list}走直连，{gfwlist,black_list}走代理，其他走直连
	#      DNS：{white_list domain}走chinadns-ng dnl组1解析，添加解析到ipset：white_list，{white_list ip}直接加入到ipset：white_list
	#           {black_list domain}走chinadns-ng dnl组2解析，添加解析到ipset：black_list，{black_list ip}直接加入到ipset：black_list
	#
	# 2.  大陆白名单模式（白名单优先模式，fancyss一直采用的方式）：
	#     构想：{ignlist,chnlist,chnroute}走直连，其余走代理
	#           先匹配白名单不走代理，再匹配黑名单走代理，目的先保证国内访问正常，再去翻墙。
	#			但是如果某个域名的三级域名aaa.gfw.com被墙，二级域名gfw.com没有被墙
	#			此时，gfw.com和aaa.gfw.com都会被{chnlist}匹配到，如果在iptables中，使用白名单优先模式，则都会走直连。
	#     设计：{black_list}走代理，{ignlist,chnlist,chnroute,white_list}走直连，其余走代理
	#	  问题：{ignlist}理论上在{black_list}之后，但是{black_list}是有可能解析到127.0.0.1，导致出问题，所以还是需要处理下：
	#     修正：{ignlist}走直连，{black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	#           1. 修正后：如果不存在black_list，则与原设计一样
	#           2. 修正后：如果不存在black_list和white_list，则与原构想一样
	#
	# 3.  大陆白名单模式（黑名单优先模式，ss-tproxy采用的方式）：
	#     构想：{gfwlist}走代理，{ignlist,chnlist,chnroute}走直连，其余走代理
	#           目的保证走代理的域名，比如aaa.gfw.com被墙，但是gfw.com没有被墙
	#           此时aaa.gfw.com被{gfwlist}匹配后顺利走代理，gfw.com被{chnlist}匹配后不走代理
	#     设计：{gfwlist,black_list}走代理，{ignlist,chnlist,chnroute,white_list}走直连，其余走代理
	#	  问题：{ignlist}理论上在{gfwlist}之后，但是{gfwlist}是有可能解析到127.0.0.1，导致出问题，所以还是需要处理下：
	#     修正：{ignlist}走直连，{gfwlist,black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	#
	#     大陆白名单模式总结：
	# 2   修正：{ignlist}走直连，{black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	# 3   修正：{ignlist}走直连，{gfwlist,black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	# 			修正两者差别仅仅在于3.1黑名单模式优先情况下多了gfwlist的一次匹配
	# 			但是如果某个{white_list}域名存在于{gfwlist}中，则会导致用户白名单失效
	#			而2.1白名单优先情况下不存在此问题，所以2.1效果最好
	# 			
	# 2.1 最终：SHADOWSOCKS链: 访问控制 ──┬─── SHADOWSOCKS_CHN链: {ignlist}走直连，{black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	# 			                          ├─── SHADOWSOCKS_GFW链: {ignlist,white_list}走直连，{gfwlist,black_list}走代理，其他走直连
	#									  └─── SHADOWSOCKS_GLO链: {ignlist}走直连，其他走代理
	#
	# 			稍作调整，可以把{ignlist}全部调到前面
	#
	# 2.1 最终：SHADOWSOCKS链: {ignlist} -访问控制 ──┬─── SHADOWSOCKS_CHN链: {black_list}走代理，{chnlist,chnroute,white_list}走直连，其余走代理
	# 			                          			 ├─── SHADOWSOCKS_GFW链: {white_list}走直连，{gfwlist,black_list}走代理，其他走直连
	#									  			 ├─── SHADOWSOCKS_GLO链: {white_list}走直连，其他走代理
	#									  			 └─── SHADOWSOCKS_HOM链: {black_list}走代理，{gfwlist,white_list}走直连，其他走代理
	# 			
	# note-1：大陆白名单模式时，{black_list domain}走chinadns-ng dnl组1解析，{black_list ip}直接加入到ipset，{white_list domain}走chinadns-ng dnl组2解析
	# 4.  全局模式：{ignlist}走直连，其他走代理
	# ----------------------------------------------------------------------
	#
	# 回国模式：
	# 在国外访问大陆网站时，可能会出现ip区域限制等问题，导致无法正常使用大陆网络服务
	# 此时可以使用"回国模式"，通过代理回到国内，摆脱ip区域限制等问题，原理与翻墙类似
	# 1. 回国模式1 ：{black_list}走代理，{gfwlist,white_list}走直连，其他走代理
	#    {gfwlist,white_list}用国外当地DNS解析，其他走可信DNS解析（为了cdn）
	#	 {black_list}  dln1  可信DNS
	#	 {white_list}  dln2  本地DNS
	#	 {gfwlist} 	   gfw   本地DNS
	#	 default tag   chn   可信DNS
	# 2. 回国模式2 ：{white_list}走直连，{chnlist,black_list}走代理，其他走直连
	#    {chnlist,black_list}可信度DNS解析（为了cdn），其余用国外当地DNS解析
	#	 {white_list}  dln1  本地DNS
	#	 {black_list}  dln2  可信DNS
	#	 {chnlist} 	   chn   可信DNS
	#	 default tag   gfw   本地DNS

	local node_ips=""
	node_ips="$(fss_list_node_server_ips)" || {
		echo_date "读取节点白名单失败，中止启动并保留现有规则。"
		close_in_five flag
		return 1
	}
	# remove 
	rm -rf /tmp/black_list.txt
	rm -rf /tmp/white_list.txt
	rm -rf /tmp/block_list.txt
	rm -rf /tmp/chnlist.txt
	rm -rf /tmp/gfwlist.txt
	rm -rf /tmp/chnroute.txt
	rm -rf /tmp/chnroute6.txt

	# copy gfwlist.txt & chnlist.txt to tmp
	echo_date "创建/tmp/chnlist.txt 和 /tmp/gfwlist.txt！"
	if [ "${ss_basic_mode}" = "7" ] && type fss_shunt_export_runtime_base_rules >/dev/null 2>&1; then
		if fss_shunt_export_runtime_base_rules; then
			echo_date "通过geotool批量导出基础规则：chnlist / gfwlist / chnroute / chnroute6。"
		else
			echo_date "geotool批量导出基础规则失败，回退使用内置txt/gz规则。"
			gzip -d -c /koolshare/ss/rules/chnlist.gz >/tmp/chnlist.txt
			gzip -d -c /koolshare/ss/rules/gfwlist.gz >/tmp/gfwlist.txt
		fi
	else
		gzip -d -c /koolshare/ss/rules/chnlist.gz >/tmp/chnlist.txt
		gzip -d -c /koolshare/ss/rules/gfwlist.gz >/tmp/gfwlist.txt
	fi
	#cp -rf /koolshare/ss/rules/chnlist.txt /tmp/chnlist.txt
	#cp -rf /koolshare/ss/rules/gfwlist.txt /tmp/gfwlist.txt
	
	# {router} foreign dns ip go proxy inside router
	fss_add_router_static_dns_ips

	# {ignlist},ip: reserve ip (单一静态数据源 fss_static_ignlist_v4 / v6)
	echo_date "应用ignlist"
	for ip in $(fss_static_ignlist_v4)
	do
		ipset -! add ignlist "$ip" >/dev/null 2>&1
	done

	for ip in $(fss_static_ignlist_v6)
	do
		ipset -! add ignlist6 "$ip" >/dev/null 2>&1
	done
	add_wan_bypass_ips_to_ignlist
	
	# {black_static, black_static6, white_static, white_static6}
	# 统一校验去重并仅原子交换 4 个静态集合，绝不清空 DNS 动态集合（black_list* / white_list*）。
	# Fail-Closed 重启路径延后至 FSS_FC_GUARD 保护下的 reconcile_fail_closed_ipsets 统一原子交换。
	if [ "${FSS_FAIL_CLOSED_RESTART:-0}" != "1" ]; then
		echo_date "应用IP/CIDR静态黑白名单（原子交换 *_static 集合）"
		if ! fss_apply_static_ipsets_atomic "${node_ips}" "1"; then
			echo_date "错误：静态 IP/CIDR 黑白名单交换失败，中止启动，请检查回滚日志。"
			return 1
		fi
	fi

	# {black_list}, black domain
	local shunt_proxy_file=""
	local shunt_proxy_count="0"
	echo_date "生成域名黑名单！"
	if [ "${ss_basic_mode}" = "7" ] && type fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1; then
		fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1 || true
		shunt_proxy_file="${FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT}"
	elif [ "${ss_basic_mode}" = "7" ]; then
		shunt_proxy_file="$(fss_shunt_get_proxy_domain_file 2>/dev/null)"
	fi
	{
		printf '%s\n' ip.sb api.skk.moe ip.skk.moe ipinfo.io ip-api.com us.ip111.cn
		[ "${ss_basic_proxy_newb}" = "1" ] && printf '%s\n' "bing.com"
	} > /tmp/black_list.txt
	if [ -n "${shunt_proxy_file}" ] && [ -s "${shunt_proxy_file}" ]; then
		shunt_proxy_count="$(wc -l < "${shunt_proxy_file}" | tr -d ' ')"
		[ -n "${shunt_proxy_count}" ] || shunt_proxy_count="0"
		echo_date "ℹ️分流运行时代理域名 ${shunt_proxy_count} 条，并入域名黑名单。"
		cat "${shunt_proxy_file}" >> /tmp/black_list.txt
	elif [ "${ss_basic_mode}" = "7" ]; then
		echo_date "ℹ️当前没有额外分流代理域名并入域名黑名单。"
	fi
	if [ -n "${ss_wan_black_domain}" ]; then
		fss_b64_decode "${ss_wan_black_domain}" | awk '
			{
				gsub(/\r/, "")
				sub(/#.*/, "")
				for (i = 1; i <= NF; i++) {
					domain = tolower($i)
					gsub(/^[*.]+/, "", domain)
					if (domain ~ /^[a-z0-9._-]+(\.[a-z0-9._-]+)+$/ && !seen[domain]++) {
						print domain
					}
				}
			}
		' >> /tmp/black_list.txt
	fi

	# {white_list}, white domain
	true >/tmp/white_list.txt
	echo_date "生成域名白名单！"
	local ALL_NODE_DOMAINS=$(dbus list ssconf|grep _server_|awk -F"=" '{print $NF}'|sort -u|grep -Ev "([0-9]{1,3}[\.]){3}[0-9]{1,3}")
	local wanwhitedomains=$(echo ${ss_wan_white_domain} | base64_decode | sed '/^#/d' | grep "." | sort -u)
	local ALL_WHITE_DOMAINS=$(echo ${wanwhitedomains} ${ALL_NODE_DOMAINS})
	if [ -n "${ALL_WHITE_DOMAINS} " ]; then
		for wan_white_domain in ${ALL_WHITE_DOMAINS}; do
			if [ -n "$(is_domain ${wan_white_domain})" ]; then
				echo ${wan_white_domain} >>/tmp/white_list.txt
			fi
		done
	fi	

	for wan_white_domain2 in "apple.com" "microsoft.com" "dns.msftncsi.com" "worldtimeapi.org"; do
		echo "${wan_white_domain2}" >>/tmp/white_list.txt
	done
	# 冷启动记录白名单域名签名，供后续 Fail-Closed 重启感知白名单域名变更并重置动态 white_list*
	if [ "${FSS_FAIL_CLOSED_RESTART}" != "1" ]; then
		fss_record_white_domain_baseline /tmp/white_list.txt || return 1
	fi

	# {block_list}
	cp -rf /koolshare/ss/rules/block_list.txt /tmp
}

create_dnsmasq_conf() {
	# 0. delete pre settings
	rm -rf /tmp/custom.conf
	rm -rf /jffs/configs/dnsmasq.d/custom.conf
	rm -rf /jffs/scripts/dnsmasq.postconf
	rm -rf /jffs/scripts/dnsmasq-sdn.postconf

	# 2. custom dnsmasq settings by user (allowlist safe directives only)
	if [ -n "${ss_dnsmasq}" ]; then
		echo_date "添加自定义dnsmasq设置到/tmp/custom.conf"
		echo "${ss_dnsmasq}" | base64_decode | tr -d '\r' | grep -E '^[[:space:]]*(#|$|(address|server|local|ipset|nftset|cname|host-record|bogus-nxdomain|rebind-domain-ok|cache-size|min-cache-ttl|max-cache-ttl|resolv-file|domain-needed|bogus-priv|no-negcache|strict-order|all-servers)([=[:space:]]|$))' | sort -u >>/tmp/custom.conf
	fi

	# echo_date 创建dnsmasq.postconf软连接到/jffs/scripts/文件夹.
	[ ! -L "/jffs/scripts/dnsmasq.postconf" ] && ln -sf /koolshare/ss/rules/dnsmasq.postconf /jffs/scripts/dnsmasq.postconf

	VLAN_NU=$(ifconfig | grep -E "^br"|grep -v "br0"|wc -l)
	if [ "${VLAN_NU}" -ge "1" ]; then
		ln -sf /koolshare/ss/rules/dnsmasq.postconf /jffs/scripts/dnsmasq-sdn.postconf || return 1
	fi

	if [ -f /tmp/custom.conf ]; then
		mkdir -p /jffs/configs/dnsmasq.d || return 1
		ln -sf /tmp/custom.conf /jffs/configs/dnsmasq.d/custom.conf || return 1
	fi
}

auto_start() {
	[ ! -L "/koolshare/init.d/S99shadowsocks.sh" ] && ln -sf /koolshare/ss/ssconfig.sh /koolshare/init.d/S99shadowsocks.sh
	[ ! -L "/koolshare/init.d/N99shadowsocks.sh" ] && ln -sf /koolshare/ss/ssconfig.sh /koolshare/init.d/N99shadowsocks.sh
	[ ! -L "/koolshare/init.d/M99shadowsocks.sh" ] && ln -sf /koolshare/ss/ssconfig.sh /koolshare/init.d/M99shadowsocks.sh
}

start_ssr_redir() {
	echo_date "开启ssr-redir进程，用于透明代理."
	BIN=rss-redir
	ARG_OBFS=""
	if [ "${mangle}" == "1" ]; then
		# tcp udp go ss
		echo_date "${BIN}的 tcp 走${BIN}."
		echo_date "${BIN}的 udp 走${BIN}."
		fire_redir "rss-redir -c ${CONFIG_FILE} -u"
	else
		# tcp only go ss
		echo_date "${BIN}的 tcp 走${BIN}."
		echo_date "${BIN}的 udp 未开启."
		fire_redir "rss-redir -c ${CONFIG_FILE}"
	fi
	echo_date "${BIN} 启动完毕！"

	# start socks5，socks5端口默认提供，但目前监听在127.0.0.1，所有协议都需要开socks5端口，以前适用于dns tcp远程解析，未来用户开放给用户
	start_ssr_local
}

fire_redir() {
	local ARG_1 ARG_2 ARG_3
	if [ "$ss_basic_mcore" == "1" -a "${LINUX_VER}" != "26" ]; then
		echo_date "$BIN开启$THREAD线程支持."
		local i=1
		while [ $i -le $THREAD ]; do
			run_bg $1 $ARG_1 $ARG_2 $ARG_3 -f /var/run/ssr_$i.pid
			let i++
		done
	else
		run_bg $1 -f /var/run/ssr.pid
	fi
}

get_path_empty() {
	if [ -n "$1" ]; then
		echo [\"$1\"]
	else
		echo [\"/\"]
	fi
}


get_host_empty() {
	if [ -n "$1" ]; then
		echo [\"$1\"]
	else
		echo [\"\"]
	fi
}

get_function_switch() {
	case "$1" in
	1)
		echo "true"
		;;
	0 | *)
		echo "false"
		;;
	esac
}

get_reverse_switch() {
	case "$1" in
	1)
		echo "false"
		;;
	0|*)
		echo "true"
		;;
	esac
}

get_grpc_multimode(){
	case "$1" in
	multi)
		echo true
		;;
	gun|*)
		echo false
		;;
	esac
}

get_ws_header() {
	if [ -n "$1" ]; then
		echo {\"Host\": \"$1\"}
	else
		echo null
	fi
}

get_xray_ws_settings() {
	local _path="$1"
	local _host="$2"
	if [ -z "${_path}" -a -z "${_host}" ]; then
		echo "{}"
	else
		cat <<-EOF
			{
				"path": $(get_value_null "${_path}"),
				"host": $(get_value_null "${_host}")
			}
		EOF
	fi
}

get_host() {
	if [ -n "$1" ]; then
		echo [\"$1\"]
	else
		echo null
	fi
}

get_xray_ss_http_obfs_tcp_settings() {
	local _host="$1"
	local _host_json="[]"

	[ -n "${_host}" ] && _host_json="[\"$(json_escape_str "${_host}")\"]"
	cat <<-EOF
		{
			"header": {
				"type": "http",
				"request": {
					"version": "1.1",
					"method": "GET",
					"path": ["/"],
					"headers": {
						"Host": ${_host_json},
						"User-Agent": [
							"Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/55.0.2883.75 Safari/537.36"
						],
						"Accept-Encoding": ["gzip, deflate"],
						"Connection": ["Upgrade"],
						"Upgrade": ["websocket"],
						"Pragma": ["no-cache"]
					}
				}
			}
		}
	EOF
}

ss_shell_quote_sq() {
	printf '%s' "$1" | sed "s/'/'\\\\''/g"
}

write_ss_obfs_start_script() {
	local _script="$1"
	local _server="$2"
	local _port="$3"
	local _local_port="$4"
	local _obfs="$5"
	local _host="$6"
	local _obfs_arg="$7"

	[ -n "${_script}" ] || return 1
	[ -n "${_server}" ] || return 1
	case "${_port}" in ''|*[!0-9]*) return 1 ;; esac
	case "${_local_port}" in ''|*[!0-9]*) return 1 ;; esac
	case "${_obfs}" in http|tls) ;; *) return 1 ;; esac
	case "${_obfs_arg}" in ''|'--fast-open') ;; *) _obfs_arg="" ;; esac

	local _q_server="$(ss_shell_quote_sq "${_server}")"
	local _q_host="$(ss_shell_quote_sq "${_host}")"
	cat > "${_script}" <<-EOF
		#!/bin/sh
		_server='${_q_server}'
		_port='${_port}'
		_local_port='${_local_port}'
		_obfs='${_obfs}'
		_host='${_q_host}'
		_obfs_arg='${_obfs_arg}'
		if ps w | grep "obfs-local" | grep -Fw -- "\${_server}" | grep -Fw -- "\${_port}" | grep -Fw -- "\${_local_port}" | grep -v grep >/dev/null 2>&1; then
			exit 0
		fi
		if [ -n "\${_host}" ]; then
			obfs-local -s "\${_server}" -p "\${_port}" -l "\${_local_port}" --obfs "\${_obfs}" --obfs-host "\${_host}" \${_obfs_arg} -f /var/run/obfs_local.pid >/dev/null 2>&1 &
		else
			obfs-local -s "\${_server}" -p "\${_port}" -l "\${_local_port}" --obfs "\${_obfs}" \${_obfs_arg} -f /var/run/obfs_local.pid >/dev/null 2>&1 &
		fi
		_i=20
		while [ \${_i} -gt 0 ]; do
			netstat -nl 2>/dev/null | awk '{print \$4}' | grep -E "[:\\\\.]\${_local_port}\$" >/dev/null 2>&1 && exit 0
			usleep 100000
			_i=\$((\${_i} - 1))
		done
		exit 1
	EOF
	chmod 755 "${_script}"
}

start_ss_obfs_helper() {
	local _script="/koolshare/ss/start-obfs.sh"

	[ -x "${_script}" ] || return 0
	echo_date "开启simple-obfs混淆辅助进程..."
	sh "${_script}"
	detect_running_status obfs-local /var/run/obfs_local.pid
}

json_escape_str(){
	if type jq >/dev/null 2>&1; then
		printf '%s' "$1" | jq -Rrs 'tojson[1:-1]'
		return $?
	fi
	_JSON_ESC_IN="$1" awk 'BEGIN {
		# Shell variables can represent every JSON control byte except NUL.
		for (i = 1; i < 32; i++) esc[sprintf("%c", i)] = sprintf("\\u%04x", i)
		esc["\\"] = "\\\\"
		esc["\""] = "\\\""
		s = ENVIRON["_JSON_ESC_IN"]
		n = length(s)
		for (i = 1; i <= n; i++) {
			c = substr(s, i, 1)
			printf "%s", (c in esc ? esc[c] : c)
		}
	}'
}

get_value_null(){
	if [ -n "$1" ]; then
		printf '"%s"\n' "$(json_escape_str "$1")"
	else
		echo null
	fi
}

get_value_speed(){
	if [ -n "$1" ]; then
		printf '"%smbps"\n' "$(json_escape_str "$1")"
	else
		echo null
	fi
}

get_value_empty(){
	if [ -n "$1" ]; then
		printf '"%s"\n' "$(json_escape_str "$1")"
	else
		echo '""'
	fi
}

get_value_congestion(){
	if [ -n "${ss_basic_hy2_up}" -a -n "${ss_basic_hy2_dl}" ]; then
		if [ -z "${ss_basic_hy2_cg}" ];then
			# 之前的版本没有开放此选项，帮用户设置为brutal
			echo \"brutal\"
		else
			# 上下行都设置了且正确，此时可以使用用户选择的congestion
			echo \"$1\"
		fi
	elif [ -z "${ss_basic_hy2_up}" -a -z "${ss_basic_hy2_dl}" ]; then
		echo \"bbr\"
	fi
}

get_hy2_port(){
	fss_hy2_first_port "$1"
}

get_hy2_udphop_port(){
	local _norm=""
	_norm="$(fss_hy2_normalize_port_spec "$1")" || return 1
	case "${_norm}" in
	*,*|*-*)
		printf '"%s"\n' "${_norm}"
		;;
	*)
		printf '""\n'
		;;
	esac
}

get_hy2_quic_params(){
	local _congestion="$(get_value_congestion "${ss_basic_hy2_cg}")"
	local _brutal_up="$(get_value_speed "${ss_basic_hy2_up}")"
	local _brutal_down="$(get_value_speed "${ss_basic_hy2_dl}")"
	local _need_comma=""

	if [ "${_congestion}" = "null" -a "${_brutal_up}" = "null" -a "${_brutal_down}" = "null" ]; then
		echo "null"
		return 0
	fi

	echo "{"
	if [ "${_congestion}" != "null" ]; then
		echo "						\"congestion\": ${_congestion}"
		_need_comma=","
	fi
	if [ "${_brutal_up}" != "null" ]; then
		echo "						${_need_comma}\"brutalUp\": ${_brutal_up}"
		_need_comma=","
	fi
	if [ "${_brutal_down}" != "null" ]; then
		echo "						${_need_comma}\"brutalDown\": ${_brutal_down}"
	fi
	echo "					}"
}

append_hy2_finalmask(){
	local _target_file="$1"
	local _quic_params="$(get_hy2_quic_params)"
	local _hop_ports="$(get_hy2_udphop_port "${ss_basic_hy2_port}" 2>/dev/null || echo '""')"
	local _has_obfs="0"
	local _has_hop="0"
	local _wrote_field="0"
	local _wrote_udp="0"
	local _hop_interval=""

	if [ "${ss_basic_hy2_obfs}" = "1" -a -n "${ss_basic_hy2_obfs_pass}" ]; then
		_has_obfs="1"
	fi
	if [ "${_hop_ports}" != "\"\"" ]; then
		_has_hop="1"
		_hop_interval="$(fss_hy2_hop_seconds "${ss_basic_hy2_hop_interval}")"
	fi

	if [ "${_quic_params}" = "null" -a "${_has_obfs}" = "0" -a "${_has_hop}" = "0" ]; then
		return 0
	fi

	cat >>"${_target_file}" <<-EOF
					,"finalmask": {
	EOF
	# Xray v26.11.9 requires udphop LAST in finalmask.udp (after salamander) to avoid "incorrect index: 1 *udphop.Config".
	if [ "${_has_obfs}" = "1" -o "${_has_hop}" = "1" ]; then
		cat >>"${_target_file}" <<-EOF
						"udp": [
		EOF
		if [ "${_has_obfs}" = "1" ]; then
			cat >>"${_target_file}" <<-EOF
						{
							"type": "salamander",
							"settings": {
								"password": "$(json_escape_str "${ss_basic_hy2_obfs_pass}")"
							}
						}
			EOF
			_wrote_udp="1"
		fi
		if [ "${_has_hop}" = "1" ]; then
			if [ "${_wrote_udp}" = "1" ]; then
				cat >>"${_target_file}" <<-EOF
						,
				EOF
			fi
			cat >>"${_target_file}" <<-EOF
						{
							"type": "udphop",
							"settings": {
								"mode": "intervalLocal,intervalRemote",
								"remotePorts": ${_hop_ports},
								"interval": ${_hop_interval}
							}
						}
			EOF
		fi
		cat >>"${_target_file}" <<-EOF
						]
		EOF
		_wrote_field="1"
	fi
	if [ "${_quic_params}" != "null" ]; then
		if [ "${_wrote_field}" = "1" ]; then
			cat >>"${_target_file}" <<-EOF
						,
			EOF
		fi
		cat >>"${_target_file}" <<-EOF
						"quicParams": ${_quic_params}
		EOF
	fi
	cat >>"${_target_file}" <<-EOF
					}
	EOF
}

creat_vmess_json() {
	if [ -z "${WEB_ACTION}" ]; then
		if can_reuse_wan_xray_config "${VMESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "检测到网络拨号/开机触发启动，不创建vmess配置文件，使用上次的配置文件！"
			record_chain_bypass_addrs_from_config "${VMESS_CONFIG_FILE}"
			return 0
		fi
	else
		echo_date "创建vmess配置文件到${VMESS_CONFIG_FILE}"
	fi
	
	rm -rf "${VMESS_CONFIG_TEMP}"
	rm -rf "${VMESS_CONFIG_FILE}"
	if [ "${ss_basic_v2ray_use_json}" != "1" ]; then
		echo_date 生成vmess协议配置文件...
		local tcp="null"
		local kcp="null"
		local ws="null"
		local h2="null"
		local qc="null"
		local gr="null"
		local tls="null"

		if [ "$ss_basic_v2ray_mux_enable" == "1" -a -z "$ss_basic_v2ray_mux_concurrency" ];then
			local ss_basic_v2ray_mux_concurrency=8
		fi

		if [ "$ss_basic_v2ray_mux_enable" != "1" ];then
			local ss_basic_v2ray_mux_concurrency="-1"
		fi
		
		if [ -z "$ss_basic_v2ray_network_security" ];then
			local ss_basic_v2ray_network_security="none"
		fi

		if [ "$ss_basic_v2ray_network_security" == "none" ];then
			ss_basic_v2ray_network_security_ai=""
			ss_basic_v2ray_network_security_alpn_h2=""
			ss_basic_v2ray_network_security_alpn_http=""
			ss_basic_v2ray_network_security_sni=""
		fi

		local alpn_h2=${ss_basic_v2ray_network_security_alpn_h2}
		local alpn_ht=${ss_basic_v2ray_network_security_alpn_http}

		if [ "${alpn_h2}" == "1" -a "${alpn_ht}" == "1" ];then
			local apln="[\"h2\",\"http/1.1\"]"
		elif [ "${alpn_h2}" != "1" -a "${alpn_ht}" == "1" ];then
			local apln="[\"http/1.1\"]"
		elif [ "${alpn_h2}" == "1" -a "${alpn_ht}" != "1" ];then
			local apln="[\"h2\"]"
		elif [ "${alpn_h2}" != "1" -a "${alpn_ht}" != "1" ];then
			local apln="null"
		fi

		# 如果sni空，host不空，用host代替
		if [ -z "${ss_basic_v2ray_network_security_sni}" ];then
			if [ -n "${ss_basic_v2ray_network_host}" ];then
				local ss_basic_v2ray_network_security_sni="${ss_basic_v2ray_network_host}"
			else
				local ss_basic_v2ray_network_security_sni=""
			fi
		fi

		# 如果sni空，host空，用server domain代替
		if [ -z "${ss_basic_v2ray_network_security_sni}" -a -z "${ss_basic_v2ray_network_host}" ];then
			# 判断是否域名，是就填入
			tmp=$(__valid_ip "${ss_basic_server_orig}")
			if [ $? == 0 ]; then
				# server is ip address format
				local ss_basic_v2ray_network_security_sni=""
			else
				# likely to be domain
				local ss_basic_v2ray_network_security_sni="${ss_basic_server_orig}"
			fi
		fi

		if [ "${ss_basic_v2ray_network_security}" == "tls" ];then
			warn_xray_allow_insecure_removed "VMess" "${ss_basic_v2ray_network_security_ai}" ""
			local tls="{
					\"alpn\": ${apln}
					,\"serverName\": $(get_value_null $ss_basic_v2ray_network_security_sni)
					}"
		else
			local tls="null"
		fi

		local ss_basic_v2ray_network_host_raw="${ss_basic_v2ray_network_host}"
		local ss_basic_v2ray_network_host_list="${ss_basic_v2ray_network_host_raw}"
		# incase multi-domain input
		if [ "$(echo $ss_basic_v2ray_network_host_list | grep ",")" ]; then
			ss_basic_v2ray_network_host_list=$(echo $ss_basic_v2ray_network_host_list | sed 's/,/", "/g')
		fi

		case "$ss_basic_v2ray_network" in
		tcp)
			if [ "$ss_basic_v2ray_headtype_tcp" == "http" ]; then
				local tcp="{
					\"header\": {
					\"type\": \"http\"
					,\"request\": {
					\"version\": \"1.1\"
					,\"method\": \"GET\"
					,\"path\": $(get_path_empty $ss_basic_v2ray_network_path)
					,\"headers\": {
					\"Host\": $(get_host_empty $ss_basic_v2ray_network_host_list),
					\"User-Agent\": [
					\"Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/55.0.2883.75 Safari/537.36\"
					,\"Mozilla/5.0 (iPhone; CPU iPhone OS 10_0_2 like Mac OS X) AppleWebKit/601.1 (KHTML, like Gecko) CriOS/53.0.2785.109 Mobile/14A456 Safari/601.1.46\"
					]
					,\"Accept-Encoding\": [\"gzip, deflate\"]
					,\"Connection\": [\"keep-alive\"]
					,\"Pragma\": \"no-cache\"
					}
					}
					}
					}"
			else
				local tcp="null"
			fi
			;;
		kcp)
			local kcp="{
				\"mtu\": 1350
				,\"tti\": 50
				,\"uplinkCapacity\": 12
				,\"downlinkCapacity\": 100
				,\"congestion\": false
				,\"readBufferSize\": 2
				,\"writeBufferSize\": 2
				,\"header\": {
				\"type\": \"$ss_basic_v2ray_headtype_kcp\"
				}
				,\"seed\": $(get_value_null $ss_basic_v2ray_kcp_seed)
				}"
			;;
		ws)
			local ws="$(get_xray_ws_settings "${ss_basic_v2ray_network_path}" "${ss_basic_v2ray_network_host_raw}")"
			;;
		h2)

			local h2="{
				\"path\": $(get_value_empty $ss_basic_v2ray_network_path)
				,\"host\": $(get_host $ss_basic_v2ray_network_host_list)
				}"
			;;
		quic)
			local qc="{
				\"security\": $(get_value_empty $ss_basic_v2ray_network_host_raw),
				\"key\": $(get_value_empty $ss_basic_v2ray_network_path),
				\"header\": {
				\"type\": \"${ss_basic_v2ray_headtype_quic}\"
				}
				}"
			;;
		grpc)
			local gr="{
				\"serviceName\": $(get_value_empty $ss_basic_v2ray_network_path),
				\"authority\": $(get_value_empty $ss_basic_v2ray_grpc_authority),
				\"multiMode\": $(get_grpc_multimode ${ss_basic_v2ray_grpc_mode})
				}"
			;;
		esac
		# log area
		cat >"${VMESS_CONFIG_TEMP}" <<-EOF
			{
			"log": {
				"access": "none",
				"error": "none",
				"loglevel": "none"
			},
		EOF
		
		# inbounds area (23456 for socks5)
		cat >>"$VMESS_CONFIG_TEMP" <<-EOF
			"inbounds": [
		EOF

		# when user use udp trust dns in chinadns-ng
		gen_xray_dns_inbound ${VMESS_CONFIG_TEMP}
		
		cat >>"$VMESS_CONFIG_TEMP" <<-EOF
				{
					"port": 23456,
					"listen": "127.0.0.1",
					"protocol": "socks",
					"settings": {
						"auth": "noauth",
						"udp": true,
						"ip": "127.0.0.1"
					}
				},
				{
					"listen": "0.0.0.0",
					"port": 3333,
					"protocol": "dokodemo-door",
					"settings": {
						"network": "tcp,udp",
						"followRedirect": true
					}
				}
			],
		EOF
		# outbounds area
		cat >>"$VMESS_CONFIG_TEMP" <<-EOF
			"outbounds": [
				{
					"tag": "proxy",
					"protocol": "vmess",
					"settings": {
						"vnext": [
							{
								"address": "${ss_basic_server}",
								"port": $ss_basic_port,
								"users": [
									{
										"id": "$ss_basic_v2ray_uuid"
										,"alterId": $ss_basic_v2ray_alterid
										,"security": "$ss_basic_v2ray_security"
									}
								]
							}
						]
					},
					"streamSettings": {
						"network": "$ss_basic_v2ray_network"
						,"security": "$ss_basic_v2ray_network_security"
						,"tlsSettings": $tls
						,"tcpSettings": $tcp
						,"kcpSettings": $kcp
						,"wsSettings": $ws
						,"httpSettings": $h2
						,"quicSettings": $qc
						,"grpcSettings": $gr
					},
					"mux": {
						"enabled": $(get_function_switch $ss_basic_v2ray_mux_enable),
						"concurrency": $ss_basic_v2ray_mux_concurrency
					}
				}
			]
			}
		EOF
		echo_date "解析vmess协议配置文件..."
		run jq 'del(.. | nulls)' ${VMESS_CONFIG_TEMP} > /tmp/jq_strip_tmp.txt 2>/dev/null && mv /tmp/jq_strip_tmp.txt ${VMESS_CONFIG_TEMP}
		run jq --tab . ${VMESS_CONFIG_TEMP} >/tmp/jq_para_tmp.txt 2>&1
		if [ "$?" != "0" ];then
			echo_date "json配置解析错误，错误信息如下："
			echo_date $(cat /tmp/jq_para_tmp.txt) 
			echo_date "请更正你的错误然后重试！！"
			rm -rf /tmp/jq_para_tmp.txt
			close_in_five flag
		fi
		run jq --tab . $VMESS_CONFIG_TEMP >"${VMESS_CONFIG_FILE}"
		echo_date "$vmess协议配置文件写入成功到${VMESS_CONFIG_FILE}"
		if ! apply_xray_chain_proxy_to_config "${VMESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "错误：注入链式代理配置到${VCORE_NAME}配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_ipv6_tproxy_inbound "${VMESS_CONFIG_FILE}"; then
			echo_date "错误：追加IPv6透明代理入口到${VCORE_NAME}配置文件失败！"
			close_in_five flag
		fi
		type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${VMESS_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
		fss_xray_apply_longrun_tuning "${VMESS_CONFIG_FILE}" || true
	else
		echo_date "使用自定义的${VCORE_NAME} json配置文件..."
		echo "$ss_basic_v2ray_json" | base64_decode >"$VMESS_CONFIG_TEMP"
		if grep -Eq '"allowInsecure"[[:space:]]*:[[:space:]]*true' "$VMESS_CONFIG_TEMP"; then
			echo_date "⚠️警告：检测到自定义JSON配置包含 allowInsecure: true，新版 Xray-core 已移除该字段，可能导致配置测试或TLS握手失败，请改用 pinnedPeerCertSha256！"
		fi
		local OUTBOUND_LIST_FILE="${VMESS_CONFIG_TEMP}.outbounds.$$"
		local OUTBOUND_COUNT="0"
		if ! run jq '
			if (.outbounds | type) == "array" and ((.outbounds | length) > 0) then
				.outbounds | map(select(type == "object" and (keys | length) > 0))
			elif (.outbound | type) == "object" then
				[.outbound]
			else
				[]
			end
		' "$VMESS_CONFIG_TEMP" > "${OUTBOUND_LIST_FILE}" 2>/dev/null; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：自定义${VCORE_NAME} JSON 配置解析失败，请检查 JSON 格式！"
			close_in_five flag
		fi
		OUTBOUND_COUNT="$(run jq 'length' "${OUTBOUND_LIST_FILE}" 2>/dev/null)" || OUTBOUND_COUNT="0"
		if [ "${OUTBOUND_COUNT}" -lt 1 ] 2>/dev/null; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：自定义${VCORE_NAME} JSON 缺少有效的 outbound/outbounds 出站配置！"
			close_in_five flag
		fi
		local TEMPLATE="{
							\"log\": {
								\"access\": \"none\",
								\"error\": \"none\",
								\"loglevel\": \"none\"
							},
							\"inbounds\": [
								{
									\"port\": 23456,
									\"listen\": \"127.0.0.1\",
									\"protocol\": \"socks\",
									\"settings\": {
										\"auth\": \"noauth\",
										\"udp\": true,
										\"ip\": \"127.0.0.1\",
										\"clients\": null
									},
									\"streamSettings\": null
								},
								{
									\"listen\": \"0.0.0.0\",
									\"port\": 3333,
									\"protocol\": \"dokodemo-door\",
									\"settings\": {
										\"network\": \"tcp,udp\",
										\"followRedirect\": true
									}
								}
							]
						}"
		echo_date "解析${VCORE_NAME}配置文件..."
		if ! printf '%s' "${TEMPLATE}" | run jq --slurpfile obs "${OUTBOUND_LIST_FILE}" '. + {outbounds: $obs[0]}' >"$VMESS_CONFIG_FILE"; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：写入${VCORE_NAME}自定义JSON配置文件失败！"
			close_in_five flag
		fi
		rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
		if [ "${OUTBOUND_COUNT}" -gt 1 ] 2>/dev/null; then
			echo_date "🔗检测到自定义${VCORE_NAME} JSON 包含 ${OUTBOUND_COUNT} 个出站（支持多出站链式代理），已完整保留。"
		fi
		echo_date "${VCORE_NAME}配置文件写入成功到$VMESS_CONFIG_FILE"
		if [ "${OUTBOUND_COUNT}" = "1" ] && [ -n "${ss_basic_server}" ];then
			rewrite_xray_like_outbound_server "${VMESS_CONFIG_FILE}" "${ss_basic_server}"
		fi
		if ! apply_xray_chain_proxy_to_config "${VMESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "错误：注入链式代理配置到${VCORE_NAME}配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_dns_relay_inbounds "${VMESS_CONFIG_FILE}"; then
			echo_date "错误：追加DNS UDP relay入口到${VCORE_NAME}配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_ipv6_tproxy_inbound "${VMESS_CONFIG_FILE}"; then
			echo_date "错误：追加IPv6透明代理入口到${VCORE_NAME}配置文件失败！"
			close_in_five flag
		fi
		type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${VMESS_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
		fss_xray_apply_longrun_tuning "${VMESS_CONFIG_FILE}" || true

		if [ -n "${ss_basic_server_orig}" ]; then
			fss_set_current_node_field_plain server "${ss_basic_server_orig}"
		else
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
			echo_date "+       没有检测到你的${VCORE_NAME}服务器地址，如果你确定你的配置是正确的        +"
			echo_date "+   请自行将${VCORE_NAME}服务器的ip地址填入【IP/CIDR】黑名单中，以确保正常使用   +"
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fi
	fi

	# test v2ray Configuration generated from user json then run by xray
	echo_date "测试${VCORE_NAME}配置文件...."
	test_xray_conf $VMESS_CONFIG_FILE
	case $? in
	0)
		echo_date "测试结果：${_test_ret}"
		echo_date "${VCORE_NAME}配置文件通过测试!!!"
		;;
	2)
		echo_date "测试结果：${_test_ret}"
		echo_date "${VCORE_NAME}配置文件没有通过测试，尝试删除fingerprint配置后重试！"
		run jq 'del(.. | .fingerprint?)' $VMESS_CONFIG_FILE | run sponge $VMESS_CONFIG_FILE
		test_xray_conf $VMESS_CONFIG_FILE
		case $? in
		0)
			echo_date "测试结果：${_test_ret}"
			echo_date "${VCORE_NAME}配置文件通过测试!!!"
			;;
		*)
			echo_date "测试结果：${_test_ret}"
			echo_date "${VCORE_NAME}配置文件没有通过测试，请检查设置!!!"
			rm -rf "$VMESS_CONFIG_TEMP"
			rm -rf "$VMESS_CONFIG_FILE"
			close_in_five flag
			;;
		esac
		;;
	*)
		echo_date "测试结果：${_test_ret}"
		echo_date "${VCORE_NAME}配置文件没有通过测试，请检查设置!!!"
		rm -rf "$VMESS_CONFIG_TEMP"
		rm -rf "$VMESS_CONFIG_FILE"
		close_in_five flag
		;;
	esac
}

creat_xray_ss_json() {
	if [ -z "${WEB_ACTION}" ]; then
		# 非web提交
		if can_reuse_wan_xray_config "${SS_CONFIG_FILE}" "${ssconf_basic_node}" && { [ "${ss_basic_ss_obfs}" != "tls" ] || [ -x "/koolshare/ss/start-obfs.sh" ]; }; then
			echo_date "检测到网络拨号/开机触发启动，不创建$(__get_type_abbr_name)配置文件，使用上次的配置文件！"
			start_ss_obfs_helper
			record_chain_bypass_addrs_from_config "${SS_CONFIG_FILE}"
			return 0
		fi
	else
		echo_date "创建$(__get_type_abbr_name)节点配置文件到${SS_CONFIG_FILE}"
	fi
	rm -f /koolshare/ss/start-obfs.sh >/dev/null 2>&1

	# log area
	cat >"${SS_CONFIG_TEMP}" <<-EOF
		{
		"log": {
			"access": "none",
			"error": "none",
			"loglevel": "none"
		},
	EOF
	
	# inbounds area (23456 for socks5)
	cat >>"${SS_CONFIG_TEMP}" <<-EOF
		"inbounds": [
	EOF

	# when user use udp trust dns in chinadns-ng
	gen_xray_dns_inbound ${SS_CONFIG_TEMP}
	
	cat >>"${SS_CONFIG_TEMP}" <<-EOF
			{
				"port": 23456,
				"listen": "127.0.0.1",
				"protocol": "socks",
				"settings": {
					"auth": "noauth",
					"udp": true,
					"ip": "127.0.0.1"
				}
			},
			{
				"listen": "0.0.0.0",
				"port": 3333,
				"protocol": "dokodemo-door",
				"settings": {
					"network": "tcp,udp",
					"followRedirect": true
				}
			}
		],
	EOF
	# outbounds area
	local _xray_ss_server="${ss_basic_server}"
	local _xray_ss_port="${ss_basic_port}"
	local _xray_ss_network="raw"
	local _xray_ss_tcp_settings=""
	local _xray_ss_tcp_settings_line=""

	if [ "${ss_basic_ss_obfs}" = "http" ]; then
		echo_date "检测到SS http obfs，使用Xray原生HTTP伪装运行。"
		_xray_ss_network="tcp"
		_xray_ss_tcp_settings="$(get_xray_ss_http_obfs_tcp_settings "${ss_basic_ss_obfs_host}")"
		_xray_ss_tcp_settings_line=',"tcpSettings": '"${_xray_ss_tcp_settings}"
	elif [ "${ss_basic_ss_obfs}" = "tls" ]; then
		echo_date "检测到SS tls obfs，生成/koolshare/ss/start-obfs.sh辅助启动脚本。"
		if [ "${ss_basic_tfo}" == "1" -a "${LINUX_VER}" != "26" ]; then
			local OBFS_ARG="--fast-open"
			echo 3 >/proc/sys/net/ipv4/tcp_fastopen
		else
			local OBFS_ARG=""
		fi
		local obfs_port=$(get_rand_port)
		write_ss_obfs_start_script "/koolshare/ss/start-obfs.sh" "${ss_basic_server}" "${ss_basic_port}" "${obfs_port}" "${ss_basic_ss_obfs}" "${ss_basic_ss_obfs_host}" "${OBFS_ARG}"
		start_ss_obfs_helper
		_xray_ss_server="127.0.0.1"
		_xray_ss_port="${obfs_port}"
	fi

	if [ "${ss_basic_ss_obfs}" = "http" -o "${ss_basic_ss_obfs}" = "tls" ]; then
		# gen xray outbound
		cat >>"${SS_CONFIG_TEMP}" <<-EOF
			"outbounds": [
				{
					"tag": "proxy",
					"protocol": "shadowsocks",
					"settings": {
						"servers": [
							{
								"address": "${_xray_ss_server}"
								,"port": ${_xray_ss_port}
								,"password": "$(json_escape_str "${ss_basic_password}")"
								,"method": "${ss_basic_method}"
							}
						]
					},
					"streamSettings": {
						"network": "${_xray_ss_network}"
						${_xray_ss_tcp_settings_line}
						,"sockopt": {
							"tcpFastOpen": $(get_function_switch ${ss_basic_tfo}),
							"tcpMptcp": false,
							"tcpcongestion": "bbr"
						}
					}
				}
			]
			}
		EOF
	else
		# gen xray outbound
		cat >>"${SS_CONFIG_TEMP}" <<-EOF
			"outbounds": [
				{
					"tag": "proxy",
					"protocol": "shadowsocks",
					"settings": {
						"servers": [
							{
								"address": "${ss_basic_server}"
								,"port": ${ss_basic_port}
								,"password": "$(json_escape_str "${ss_basic_password}")"
								,"method": "${ss_basic_method}"
							}
						]
					},
					"streamSettings": {
						"network": "raw",
						"sockopt": {
							"tcpFastOpen": $(get_function_switch ${ss_basic_tfo}),
							"tcpMptcp": false,
							"tcpcongestion": "bbr"
						}
					}
				}
			]
			}
		EOF
	fi
	if [ "${ss_basic_ss_obfs}" = "tls" ]; then
		# The bundled Xray Shadowsocks client has no UoT implementation and
		# ignores the legacy "uot" field. TCP must use the local obfs-local
		# helper, but sending native UDP to that loopback TCP-only helper
		# fails. Route UDP directly to the real server:port, where the
		# Shadowsocks server owns the UDP socket while the obfs server owns
		# only TCP. This is native UDP, not UoT.
		local _xray_ss_udp_tmp="${SS_CONFIG_TEMP}.udp.$$"
		if ! run jq \
			--arg addr "${ss_basic_server}" \
			--argjson port "${ss_basic_port}" \
			--arg password "${ss_basic_password}" \
			--arg method "${ss_basic_method}" '
			.outbounds += [{
				"tag": "proxy-udp",
				"protocol": "shadowsocks",
				"settings": {
					"servers": [{
						"address": $addr,
						"port": $port,
						"password": $password,
						"method": $method
					}]
				},
				"streamSettings": {"network": "raw"}
			}]
			| .routing = (
				(.routing // {})
				| .domainStrategy = (.domainStrategy // "AsIs")
				| .rules = ((.rules // []) + [{
					"type": "field",
					"ruleTag": "fss_ss_native_udp",
					"network": "udp",
					"outboundTag": "proxy-udp"
				}])
			)
		' "${SS_CONFIG_TEMP}" > "${_xray_ss_udp_tmp}"; then
			rm -f "${_xray_ss_udp_tmp}" >/dev/null 2>&1
			echo_date "错误：生成SS tls obfs原生UDP回退出站失败。"
			close_in_five flag
		fi
		mv -f "${_xray_ss_udp_tmp}" "${SS_CONFIG_TEMP}" || close_in_five flag
	fi
	
	echo_date "解析Xray配置文件..."
	run jq 'del(.. | nulls)' ${SS_CONFIG_TEMP} > /tmp/jq_strip_tmp.txt 2>/dev/null && mv /tmp/jq_strip_tmp.txt ${SS_CONFIG_TEMP}
	if [ "${LINUX_VER}" == "26" ]; then
		sed -i '/tcpFastOpen/d' ${SS_CONFIG_TEMP} 2>/dev/null
	fi
	run jq --tab . $SS_CONFIG_TEMP >/tmp/jq_para_tmp.txt 2>&1
	if [ "$?" != "0" ];then
		echo_date "json配置解析错误，错误信息如下："
		echo_date $(cat /tmp/jq_para_tmp.txt) 
		echo_date "请更正你的错误然后重试！！"
		rm -rf /tmp/jq_para_tmp.txt
		close_in_five flag
	fi
	run jq --tab . ${SS_CONFIG_TEMP} >${SS_CONFIG_FILE}
	echo_date "Xray配置文件写入成功到${SS_CONFIG_FILE}"
	if ! apply_xray_chain_proxy_to_config "${SS_CONFIG_FILE}" "${ssconf_basic_node}"; then
		echo_date "错误：注入链式代理配置到Xray配置文件失败！"
		close_in_five flag
	fi
	if ! append_xray_ipv6_tproxy_inbound "${SS_CONFIG_FILE}"; then
		echo_date "错误：追加IPv6透明代理入口到Xray配置文件失败！"
		close_in_five flag
	fi
	type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${SS_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
	fss_xray_apply_longrun_tuning "${SS_CONFIG_FILE}" || true
}

creat_vless_json() {
	if [ -z "${WEB_ACTION}" ]; then
		if can_reuse_wan_xray_config "${VLESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "检测到网络拨号/开机触发启动，不创建$(__get_type_abbr_name)配置文件，使用上次的配置文件！"
			record_chain_bypass_addrs_from_config "${VLESS_CONFIG_FILE}"
			return 0
		fi
	else
		echo_date "创建$(__get_type_abbr_name)节点配置文件到${VLESS_CONFIG_FILE}"
	fi

	local tmp xray_server_ip
	rm -rf "${VLESS_CONFIG_TEMP}"
	rm -rf "${VLESS_CONFIG_FILE}"
	if [ "${ss_basic_xray_use_json}" != "1" ]; then
		echo_date "生成Xray配置文件..."
		local tcp="null"
		local kcp="null"
		local ws="null"
		local h2="null"
		local qc="null"
		local gr="null"
		local tls="null"
		local reali="null"
		local xht="null"
		local htup="null"

		if [ -z "$ss_basic_xray_network_security" ];then
			local ss_basic_xray_network_security="none"
		fi
		[ -z "${ss_basic_xray_prot}" ] && ss_basic_xray_prot="vless"
		[ -z "${ss_basic_xray_encryption}" ] && ss_basic_xray_encryption="none"

		if [ "${ss_basic_xray_network_security}" == "none" ];then
			if [ "${ss_basic_xray_prot}" != "vless" ] || [ "${ss_basic_xray_encryption}" = "none" ];then
				ss_basic_xray_flow=""
			fi
			ss_basic_xray_network_security_ai=""
			ss_basic_xray_network_security_alpn_h2=""
			ss_basic_xray_network_security_alpn_h3=""
			ss_basic_xray_network_security_alpn_http=""
			ss_basic_xray_network_security_sni=""
		fi

		#if [ "${ss_basic_xray_network_security}" == "tls" ];then
		#	ss_basic_xray_flow=""
		#fi

		local apln=$(fss_xray_alpn_json "${ss_basic_xray_network_security_alpn_h3}" "${ss_basic_xray_network_security_alpn_h2}" "${ss_basic_xray_network_security_alpn_http}" "${ss_basic_xray_network}" "${ss_basic_xray_network_security}")

		# 如果sni空，host不空，用host代替
		if [ -z "${ss_basic_xray_network_security_sni}" ];then
			if [ -n "${ss_basic_xray_network_host}" ];then
				local ss_basic_xray_network_security_sni="${ss_basic_xray_network_host}"
			else
				local ss_basic_xray_network_security_sni=""
			fi
		fi

		# 如果sni空，host空，用server domain代替
		if [ -z "${ss_basic_xray_network_security_sni}" -a -z "${ss_basic_xray_network_host}" ];then
			# 判断是否域名，是就填入
			tmp=$(__valid_ip "${ss_basic_server_orig}")
			if [ $? == 0 ]; then
				# server is ip address format
				local ss_basic_xray_network_security_sni=""
			else
				# likely to be domain
				local ss_basic_xray_network_security_sni="${ss_basic_server_orig}"
			fi
		fi

		if [ "${ss_basic_xray_network_security}" == "tls" ];then
			warn_xray_allow_insecure_removed "Xray(${ss_basic_xray_prot})" "${ss_basic_xray_network_security_ai}" "${ss_basic_xray_pcs}"
			if [ -z "${ss_basic_xray_fingerprint}" ];then
				echo_date "fingerprint为空，默认使用chrome作为指纹"
				ss_basic_xray_fingerprint="chrome"
				fss_set_current_node_field_plain xray_fingerprint "chrome"
			fi
			local tls="{
					\"alpn\": ${apln}
					,\"serverName\": $(get_value_null ${ss_basic_xray_network_security_sni})
					,\"fingerprint\": $(get_value_empty ${ss_basic_xray_fingerprint})
					,\"pinnedPeerCertSha256\": $(get_value_empty ${ss_basic_xray_pcs})
					,\"verifyPeerCertByName\": $(get_value_empty ${ss_basic_xray_vcn})
					}"
		else
			local tls="null"
		fi

		if [ "${ss_basic_xray_network_security}" == "reality" ];then
			local reali="{
					\"show\": $(get_function_switch $ss_basic_xray_show)
					,\"fingerprint\": $(get_value_empty $ss_basic_xray_fingerprint)
					,\"serverName\": $(get_value_null $ss_basic_xray_network_security_sni)
					,\"publicKey\": $(get_value_null $ss_basic_xray_publickey)
					,\"shortId\": $(get_value_empty $ss_basic_xray_shortid)
					,\"spiderX\": $(get_value_empty $ss_basic_xray_spiderx)
					}"
		else
			local reali="null"		
		fi
		local ss_basic_xray_network_host_raw="${ss_basic_xray_network_host}"
		local ss_basic_xray_network_host_list="${ss_basic_xray_network_host_raw}"
		# incase multi-domain input
		if [ "$(echo $ss_basic_xray_network_host_list | grep ",")" ]; then
			ss_basic_xray_network_host_list=$(echo ${ss_basic_xray_network_host_list} | sed 's/,/", "/g')
		fi

		case "${ss_basic_xray_network}" in
		tcp)
			if [ "${ss_basic_xray_headtype_tcp}" == "http" ]; then
				local tcp="{
					\"header\": {
					\"type\": \"http\"
					,\"request\": {
					\"version\": \"1.1\"
					,\"method\": \"GET\"
					,\"path\": $(get_path_empty $ss_basic_xray_network_path)
					,\"headers\": {
					\"Host\": $(get_host_empty $ss_basic_xray_network_host_list),
					\"User-Agent\": [
					\"Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/55.0.2883.75 Safari/537.36\"
					,\"Mozilla/5.0 (iPhone; CPU iPhone OS 10_0_2 like Mac OS X) AppleWebKit/601.1 (KHTML, like Gecko) CriOS/53.0.2785.109 Mobile/14A456 Safari/601.1.46\"
					]
					,\"Accept-Encoding\": [\"gzip, deflate\"]
					,\"Connection\": [\"keep-alive\"]
					,\"Pragma\": \"no-cache\"
					}
					}
					}
					}"
			else
				local tcp="null"
			fi
			;;
		kcp)
			local kcp="{
				\"mtu\": 1350
				,\"tti\": 50
				,\"uplinkCapacity\": 12
				,\"downlinkCapacity\": 100
				,\"congestion\": false
				,\"readBufferSize\": 2
				,\"writeBufferSize\": 2
				,\"header\": {
				\"type\": \"$ss_basic_xray_headtype_kcp\"
				}
				,\"seed\": $(get_value_null $ss_basic_xray_kcp_seed)
				}"
			;;
		ws)
			local ws="$(get_xray_ws_settings "${ss_basic_xray_network_path}" "${ss_basic_xray_network_host_raw}")"
			;;
		h2)
			local h2="{
				\"path\": $(get_value_empty $ss_basic_xray_network_path)
				,\"host\": $(get_host $ss_basic_xray_network_host_list)
				}"
			;;
		quic)
			local qc="{
				\"security\": $(get_value_empty $ss_basic_xray_network_host_raw),
				\"key\": $(get_value_empty $ss_basic_xray_network_path),
				\"header\": {
				\"type\": \"${ss_basic_xray_headtype_quic}\"
				}
				}"
			;;
		grpc)
			local gr="{
				\"serviceName\": $(get_value_empty $ss_basic_xray_network_path),
				\"authority\": $(get_value_empty $ss_basic_xray_grpc_authority),
				\"multiMode\": $(get_grpc_multimode ${ss_basic_xray_grpc_mode})
				}"
			;;
		xhttp)
			local xht="{
				\"path\": $(get_value_empty $ss_basic_xray_network_path)
				,\"host\": $(get_value_empty $ss_basic_xray_network_host_raw)
				,\"mode\": \"${ss_basic_xray_xhttp_mode}\"
				}"
			;;
		httpupgrade)
			local htup="{
				\"path\": $(get_value_empty $ss_basic_xray_network_path)
				,\"host\": $(get_value_empty $ss_basic_xray_network_host_raw)
				}"
			;;
		esac
		# log area
		cat >"${VLESS_CONFIG_TEMP}" <<-EOF
			{
			"log": {
				"access": "none",
				"error": "none",
				"loglevel": "none"
			},
		EOF
		
		# inbounds area (23456 for socks5)
		cat >>"${VLESS_CONFIG_TEMP}" <<-EOF
			"inbounds": [
		EOF

		# when user use udp trust dns in chinadns-ng
		gen_xray_dns_inbound ${VLESS_CONFIG_TEMP}

		# continue
		cat >>"${VLESS_CONFIG_TEMP}" <<-EOF
				{
					"port": 23456,
					"listen": "127.0.0.1",
					"protocol": "socks",
					"settings": {
						"auth": "noauth",
						"udp": true,
						"ip": "127.0.0.1"
					}
				},
				{
					"listen": "0.0.0.0",
					"port": 3333,
					"protocol": "dokodemo-door",
					"settings": {
						"network": "tcp,udp",
						"followRedirect": true
					}
				}
			],
		EOF
		
		# outbounds area
		local xray_user_json
		if [ "${ss_basic_xray_prot}" = "vless" ];then
			xray_user_json=$(cat <<-EOF
									"id": "$ss_basic_xray_uuid"
									,"encryption": "$ss_basic_xray_encryption"
									,"flow": $(get_value_null $ss_basic_xray_flow)
			EOF
			)
		else
			[ -z "${ss_basic_xray_encryption}" -o "${ss_basic_xray_encryption}" = "none" ] && ss_basic_xray_encryption="auto"
			xray_user_json=$(cat <<-EOF
									"id": "$ss_basic_xray_uuid"
									,"security": "$ss_basic_xray_encryption"
			EOF
			)
		fi
		cat >>"${VLESS_CONFIG_TEMP}" <<-EOF
			"outbounds": [
				{
					"tag": "proxy",
					"protocol": "${ss_basic_xray_prot}",
					"settings": {
						"vnext": [
							{
								"address": "${ss_basic_server}",
								"port": ${ss_basic_port},
								"users": [
									{
${xray_user_json}
									}
								]
							}
						]
					},
					"streamSettings": {
						"network": "$ss_basic_xray_network"
						,"security": "$ss_basic_xray_network_security"
						,"tlsSettings": $tls
						,"realitySettings": $reali
						,"tcpSettings": $tcp
						,"kcpSettings": $kcp
						,"wsSettings": $ws
						,"httpSettings": $h2
						,"quicSettings": $qc
						,"grpcSettings": $gr
						,"httpupgradeSettings": $htup
						,"xhttpSettings": $xht
						,"sockopt": {"tcpFastOpen": $(get_function_switch ${ss_basic_tfo})}
					},
					"mux": {
						"enabled": false,
						"concurrency": -1
					}
				}
			]
			}
		EOF
		echo_date "解析Xray配置文件..."
		run jq 'del(.. | nulls)' ${VLESS_CONFIG_TEMP} > /tmp/jq_strip_tmp.txt 2>/dev/null && mv /tmp/jq_strip_tmp.txt ${VLESS_CONFIG_TEMP}
		if [ "${LINUX_VER}" == "26" ]; then
			sed -i '/tcpFastOpen/d' ${VLESS_CONFIG_TEMP} 2>/dev/null
		fi
		run jq --tab . $VLESS_CONFIG_TEMP >/tmp/jq_para_tmp.txt 2>&1
		if [ "$?" != "0" ];then
			echo_date "json配置解析错误，错误信息如下："
			echo_date $(cat /tmp/jq_para_tmp.txt) 
			echo_date "请更正你的错误然后重试！！"
			rm -rf /tmp/jq_para_tmp.txt
			close_in_five flag
		fi
		run jq --tab . ${VLESS_CONFIG_TEMP} >${VLESS_CONFIG_FILE}
		echo_date "Xray配置文件写入成功到${VLESS_CONFIG_FILE}"
		if ! apply_xray_chain_proxy_to_config "${VLESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "错误：注入链式代理配置到Xray配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_ipv6_tproxy_inbound "${VLESS_CONFIG_FILE}"; then
			echo_date "错误：追加IPv6透明代理入口到Xray配置文件失败！"
			close_in_five flag
		fi
		type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${VLESS_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
		fss_xray_apply_longrun_tuning "${VLESS_CONFIG_FILE}" || true
	else
		echo_date "使用自定义的Xray json配置文件..."
		echo "$ss_basic_xray_json" | base64_decode >"$VLESS_CONFIG_TEMP"
		if grep -Eq '"allowInsecure"[[:space:]]*:[[:space:]]*true' "$VLESS_CONFIG_TEMP"; then
			echo_date "⚠️警告：检测到自定义JSON配置包含 allowInsecure: true，新版 Xray-core 已移除该字段，可能导致配置测试或TLS握手失败，请改用 pinnedPeerCertSha256！"
		fi
		local OUTBOUND_LIST_FILE="${VLESS_CONFIG_TEMP}.outbounds.$$"
		local OUTBOUND_COUNT="0"
		if ! run jq '
			if (.outbounds | type) == "array" and ((.outbounds | length) > 0) then
				.outbounds | map(select(type == "object" and (keys | length) > 0))
			elif (.outbound | type) == "object" then
				[.outbound]
			else
				[]
			end
		' "$VLESS_CONFIG_TEMP" > "${OUTBOUND_LIST_FILE}" 2>/dev/null; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：自定义Xray JSON 配置解析失败，请检查 JSON 格式！"
			close_in_five flag
		fi
		OUTBOUND_COUNT="$(run jq 'length' "${OUTBOUND_LIST_FILE}" 2>/dev/null)" || OUTBOUND_COUNT="0"
		if [ "${OUTBOUND_COUNT}" -lt 1 ] 2>/dev/null; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：自定义Xray JSON 缺少有效的 outbound/outbounds 出站配置！"
			close_in_five flag
		fi
		local TEMPLATE="{
							\"log\": {
								\"access\": \"none\",
								\"error\": \"none\",
								\"loglevel\": \"none\"
							},
							\"inbounds\": [
								{
									\"port\": 23456,
									\"listen\": \"127.0.0.1\",
									\"protocol\": \"socks\",
									\"settings\": {
										\"auth\": \"noauth\",
										\"udp\": true,
										\"ip\": \"127.0.0.1\",
										\"clients\": null
									},
									\"streamSettings\": null
								},
								{
									\"listen\": \"0.0.0.0\",
									\"port\": 3333,
									\"protocol\": \"dokodemo-door\",
									\"settings\": {
										\"network\": \"tcp,udp\",
										\"followRedirect\": true
									}
								}
							]
						}"
		
		echo_date "解析Xray配置文件..."
		if ! printf '%s' "${TEMPLATE}" | run jq --slurpfile obs "${OUTBOUND_LIST_FILE}" '. + {outbounds: $obs[0]}' >"${VLESS_CONFIG_FILE}"; then
			rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
			echo_date "错误：写入Xray自定义JSON配置文件失败！"
			close_in_five flag
		fi
		rm -f "${OUTBOUND_LIST_FILE}" >/dev/null 2>&1
		if [ "${OUTBOUND_COUNT}" -gt 1 ] 2>/dev/null; then
			echo_date "🔗检测到自定义Xray JSON 包含 ${OUTBOUND_COUNT} 个出站（支持多出站链式代理），已完整保留。"
		fi
		echo_date "Xray配置文件写入成功到${VLESS_CONFIG_FILE}"
		if [ "${OUTBOUND_COUNT}" = "1" ] && [ -n "${ss_basic_server}" ];then
			rewrite_xray_like_outbound_server "${VLESS_CONFIG_FILE}" "${ss_basic_server}"
		fi
		if ! apply_xray_chain_proxy_to_config "${VLESS_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "错误：注入链式代理配置到Xray配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_dns_relay_inbounds "${VLESS_CONFIG_FILE}"; then
			echo_date "错误：追加DNS UDP relay入口到Xray配置文件失败！"
			close_in_five flag
		fi
		if ! append_xray_ipv6_tproxy_inbound "${VLESS_CONFIG_FILE}"; then
			echo_date "错误：追加IPv6透明代理入口到Xray配置文件失败！"
			close_in_five flag
		fi
		type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${VLESS_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
		fss_xray_apply_longrun_tuning "${VLESS_CONFIG_FILE}" || true

		if [ -n "${ss_basic_server_orig}" ]; then
			fss_set_current_node_field_plain server "${ss_basic_server_orig}"
		else
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
			echo_date "+       没有检测到你的Xray服务器地址，如果你确定你的配置是正确的        +"
			echo_date "+   请自行将Xray服务器的ip地址填入【IP/CIDR】黑名单中，以确保正常使用   +"
			echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		fi
	fi
	
	# test xray Configuration run by xray
	test_xray_conf $VLESS_CONFIG_FILE
	case $? in
	0)
		echo_date "测试结果：${_test_ret}"
		echo_date "Xray配置文件通过测试!!!"
		;;
	2)
		#echo_date "测试结果：${_test_ret}"
		echo_date "Xray配置文件没有通过测试，尝试删除fingerprint配置后重试！"
		run jq 'del(.. | .fingerprint?)' $VLESS_CONFIG_FILE | run sponge $VLESS_CONFIG_FILE
		test_xray_conf $VLESS_CONFIG_FILE
		case $? in
		0)
			echo_date "测试结果：${_test_ret}"
			echo_date "Xray配置文件通过测试!!!"
			;;
		*)
			echo_date "测试结果：${_test_ret}"
			echo_date "Xray配置文件没有通过测试，请检查设置!!!"
			rm -rf "$VLESS_CONFIG_TEMP"
			rm -rf "$VLESS_CONFIG_FILE"
			close_in_five flag
			;;
		esac
		;;
	*)
		echo_date "测试结果：${_test_ret}"
		echo_date "Xray配置文件没有通过测试，请检查设置!!!"
		rm -rf "$VLESS_CONFIG_TEMP"
		rm -rf "$VLESS_CONFIG_FILE"
		close_in_five flag
		;;
	esac
}

creat_shunt_json() {
	local current_id=""
	local shunt_config="/koolshare/ss/xray.json"

	current_id="$(fss_shunt_get_default_node_id)"
	[ -n "${current_id}" ] || current_id="${ssconf_basic_node}"
	echo_date "创建xray分流配置文件到${shunt_config}"
	rm -f /koolshare/ss/start-obfs.sh >/dev/null 2>&1
	rm -f "${shunt_config}"
	fss_shunt_build_xray_config "${shunt_config}" "${current_id}" || {
		echo_date "错误：xray分流配置生成失败，请检查兜底节点和分流规则设置。"
		close_in_five flag
	}
	resolve_ipv6_exit_server_addr >/dev/null 2>&1 || true
	record_chain_bypass_addrs_from_config "${shunt_config}" >/dev/null 2>&1 || true
	fss_xray_apply_longrun_tuning "${shunt_config}" || true
	test_xray_conf "${shunt_config}"
	case "$?" in
	0)
		echo_date "测试结果：${_test_ret}"
		echo_date "xray分流配置文件通过测试。"
		;;
	2)
		echo_date "测试结果：${_test_ret}"
		echo_date "检测到当前Xray-core版本不支持fingerprint，自动移除后重试。"
		run jq 'del(.. | .fingerprint?)' "${shunt_config}" | run sponge "${shunt_config}"
		test_xray_conf "${shunt_config}"
		case "$?" in
		0)
			echo_date "测试结果：${_test_ret}"
			echo_date "xray分流配置文件通过测试。"
			;;
		*)
			echo_date "测试结果：${_test_ret}"
			echo_date "xray分流配置文件没有通过测试，请检查当前节点和分流规则。"
			rm -f "${shunt_config}"
			close_in_five flag
			;;
		esac
		;;
	*)
		echo_date "测试结果：${_test_ret}"
		echo_date "xray分流配置文件没有通过测试，请检查当前节点和分流规则。"
		rm -f "${shunt_config}"
		close_in_five flag
		;;
	esac
	fss_shunt_write_ipv6_dns_policy "${FSS_SHUNT_DNS_IPV6_FILE}" || {
		echo_date "错误：无法生成分流 IPv6 DNS 过滤配置。"
		close_in_five flag
	}
}

start_xray() {
	# tfo start
	if [ "${LINUX_VER}" != "26" ]; then
		if [ "$ss_basic_tfo" == "1" ]; then
			echo_date "开启tcp fast open支持."
			echo 3 >/proc/sys/net/ipv4/tcp_fastopen
		else
			echo 1 >/proc/sys/net/ipv4/tcp_fastopen
		fi
	fi
	# Always invalidate any prior Xray fingerprint before launching a new process
	type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
	# xray start
	echo_date "开启Xray主进程..."
	cd /koolshare/bin
	local xray_asset_dir=""
	local xray_memlimit=""
	xray_memlimit="$(fss_xray_gomemlimit)"
	if [ "$(get_runtime_proxy_mode)" = "7" ] && type fss_shunt_xray_asset_dir >/dev/null 2>&1; then
		xray_asset_dir="$(fss_shunt_xray_asset_dir 2>/dev/null || true)"
	fi
	if [ -n "${xray_asset_dir}" ]; then
		run_bg env "GOMEMLIMIT=${xray_memlimit}" "xray.location.asset=${xray_asset_dir}" /koolshare/bin/xray run -c /koolshare/ss/xray.json
	else
		run_bg env "GOMEMLIMIT=${xray_memlimit}" /koolshare/bin/xray run -c /koolshare/ss/xray.json
	fi
	detect_running_status3 xray 23456 0 force || {
		type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
		return 1
	}
	if [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && type fss_fp_xray_input_sig >/dev/null 2>&1; then
		local _fp_x_conf="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
		local _fp_x_sig="" _fp_x_jsig="" _fp_x_pid="" _fp_x_proc=""
		_fp_x_sig="$(fss_fp_xray_input_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_jsig="$(fss_fp_file_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_pid="$(pidof xray 2>/dev/null | awk 'NF == 1 {print $1}')"
		[ -n "${_fp_x_pid}" ] && _fp_x_proc="$(fss_fp_proc_identity "${_fp_x_pid}" 2>/dev/null || true)"
		if [ -n "${_fp_x_sig}" ] && [ -n "${_fp_x_jsig}" ] && [ -n "${_fp_x_proc}" ]; then
			fss_fp_publish xray "${_fp_x_sig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_json "${_fp_x_jsig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_proc_id "${_fp_x_proc}" >/dev/null 2>&1 || true
		fi
	fi
}

creat_trojan_json(){
	# do not create json file on start
	if [ -z "${WEB_ACTION}" ]; then
		if can_reuse_wan_xray_config "${TROJAN_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "检测到网络拨号/开机触发启动，不创建$(__get_type_abbr_name)配置文件，使用上次的配置文件！"
			record_chain_bypass_addrs_from_config "${TROJAN_CONFIG_FILE}"
			return 0
		fi
	else
		echo_date "创建xray的trojan配置文件到${TROJAN_CONFIG_FILE}"
	fi

	# trojan协议由xray来运行
	rm -rf "${TROJAN_CONFIG_TEMP}"
	rm -rf "${TROJAN_CONFIG_FILE}"
	warn_xray_allow_insecure_removed "Trojan" "${ss_basic_trojan_ai}" "${ss_basic_trojan_pcs}"
	# log area
	cat >"${TROJAN_CONFIG_TEMP}" <<-EOF
		{
		"log": {
			"access": "none",
			"error": "none",
			"loglevel": "none"
		},
	EOF

	# inbounds area (23456 for socks5)
	cat >>"$TROJAN_CONFIG_TEMP" <<-EOF
		"inbounds": [
	EOF

	# when user use udp trust dns in chinadns-ng
	gen_xray_dns_inbound ${TROJAN_CONFIG_TEMP}
	
	cat >>"$TROJAN_CONFIG_TEMP" <<-EOF
			{
				"port": 23456,
				"listen": "127.0.0.1",
				"protocol": "socks",
				"settings": {
					"auth": "noauth",
					"udp": true,
					"ip": "127.0.0.1"
				}
			},
			{
				"listen": "0.0.0.0",
				"port": 3333,
				"protocol": "dokodemo-door",
				"settings": {
					"network": "tcp,udp",
					"followRedirect": true
				}
			}
		],
	EOF
	
	if [ -n "${ss_basic_trojan_plugin}" -a "${ss_basic_trojan_plugin}" == "obfs-local" -a "${ss_basic_trojan_obfs}" == "websocket" ];then
		echo_date "检测到该trojan节点为obfs-local WebSocket伪装，继续！"
		local _trojan_network="ws"
		local _trojan_ws="{
			\"path\": \"${ss_basic_trojan_obfsuri}\",
			\"host\": \"${ss_basic_trojan_obfshost}\"
		}"
	else
		local _trojan_network="tcp"
		local _trojan_ws=null
	fi
	
	# outbounds area
	cat >>"${TROJAN_CONFIG_TEMP}" <<-EOF
		"outbounds": [
			{
				"protocol": "trojan",
				"settings": {
					"servers": [{
					"address": "$(json_escape_str "${ss_basic_server}")",
					"port": ${ss_basic_port},
					"password": "$(json_escape_str "${ss_basic_trojan_uuid}")"
					}]
				},
				"streamSettings": {
					"network": "${_trojan_network}",
					"security": "tls",
					"tlsSettings": {
						"serverName": $(get_value_null ${ss_basic_trojan_sni}),
						"pinnedPeerCertSha256": $(get_value_empty ${ss_basic_trojan_pcs}),
						"verifyPeerCertByName": $(get_value_empty ${ss_basic_trojan_vcn})
					}
					,"wsSettings": ${_trojan_ws}
					,"sockopt": {"tcpFastOpen": $(get_function_switch ${ss_basic_trojan_tfo})}
				}
			}
		]
		}
	EOF
	echo_date "解析xray的trojan配置文件..."
	if [ "${LINUX_VER}" == "26" ]; then
		sed -i '/tcpFastOpen/d' ${TROJAN_CONFIG_TEMP} 2>/dev/null
	fi
	run jq --tab . ${TROJAN_CONFIG_TEMP} >/tmp/trojan_para_tmp.txt 2>&1
	if [ "$?" != "0" ];then
		echo_date "json配置解析错误，错误信息如下："
		echo_date $(cat /tmp/trojan_para_tmp.txt) 
		echo_date "请更正你的错误然后重试！！"
		rm -rf /tmp/trojan_para_tmp.txt
		close_in_five flag
	fi
	run jq --tab . ${TROJAN_CONFIG_TEMP} >${TROJAN_CONFIG_FILE}
	echo_date "解析成功！xray的trojan配置文件成功写入到${TROJAN_CONFIG_FILE}"
	if ! apply_xray_chain_proxy_to_config "${TROJAN_CONFIG_FILE}" "${ssconf_basic_node}"; then
		echo_date "错误：注入链式代理配置到Xray配置文件失败！"
		close_in_five flag
	fi
	if ! append_xray_ipv6_tproxy_inbound "${TROJAN_CONFIG_FILE}"; then
		echo_date "错误：追加IPv6透明代理入口到Xray配置文件失败！"
		close_in_five flag
	fi
	type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${TROJAN_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
	fss_xray_apply_longrun_tuning "${TROJAN_CONFIG_FILE}" || true
}

start_trojan(){
	# tfo
	if [ "${LINUX_VER}" != "26" ]; then
		if [ "${ss_basic_trojan_tfo}" == "1" ]; then
			echo_date Trojan协议开启tcp fast open支持.
			echo 3 >/proc/sys/net/ipv4/tcp_fastopen
		else
			echo 1 >/proc/sys/net/ipv4/tcp_fastopen
		fi
	fi

	type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
	echo_date "开启Xray主进程，用以运行trojan协议节点..."
	cd /koolshare/bin
	local xray_memlimit=""
	xray_memlimit="$(fss_xray_gomemlimit)"
	run_bg env "GOMEMLIMIT=${xray_memlimit}" /koolshare/bin/xray run -c $TROJAN_CONFIG_FILE
	detect_running_status3 xray 23456 0 force || {
		type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
		return 1
	}
	if [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && type fss_fp_xray_input_sig >/dev/null 2>&1; then
		local _fp_x_conf="${TROJAN_CONFIG_FILE:-${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}}"
		local _fp_x_sig="" _fp_x_jsig="" _fp_x_pid="" _fp_x_proc=""
		_fp_x_sig="$(fss_fp_xray_input_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_jsig="$(fss_fp_file_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_pid="$(pidof xray 2>/dev/null | awk 'NF == 1 {print $1}')"
		[ -n "${_fp_x_pid}" ] && _fp_x_proc="$(fss_fp_proc_identity "${_fp_x_pid}" 2>/dev/null || true)"
		if [ -n "${_fp_x_sig}" ] && [ -n "${_fp_x_jsig}" ] && [ -n "${_fp_x_proc}" ]; then
			fss_fp_publish xray "${_fp_x_sig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_json "${_fp_x_jsig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_proc_id "${_fp_x_proc}" >/dev/null 2>&1 || true
		fi
	fi
}

creat_hy2_json(){
	# do not create json file on start
	if [ -z "${WEB_ACTION}" ]; then
		if can_reuse_wan_xray_config "${HY2_CONFIG_FILE}" "${ssconf_basic_node}"; then
			echo_date "检测到网络拨号/开机触发启动，不创建$(__get_type_abbr_name)配置文件，使用上次的配置文件！"
			record_chain_bypass_addrs_from_config "${HY2_CONFIG_FILE}"
			return 0
		fi
	else
		echo_date "创建xray的hysteria2配置文件到${HY2_CONFIG_FILE}"
	fi

	# hysteria2协议由xray来运行
	rm -rf "${HY2_CONFIG_TEMP}"
	rm -rf "${HY2_CONFIG_FILE}"
	warn_xray_allow_insecure_removed "Hysteria2" "${ss_basic_hy2_ai}" "${ss_basic_hy2_pcs}"
	
	# log area
	cat >"${HY2_CONFIG_TEMP}" <<-EOF
		{
		"log": {
			"access": "none",
			"error": "none",
			"loglevel": "none"
		},
	EOF
	
	# inbounds area (23456 for socks5)
	cat >>"$HY2_CONFIG_TEMP" <<-EOF
		"inbounds": [
	EOF

	# when user use udp trust dns in chinadns-ng
	gen_xray_dns_inbound ${HY2_CONFIG_TEMP}
	
	# continue
	cat >>"$HY2_CONFIG_TEMP" <<-EOF
			{
				"port": 23456,
				"listen": "127.0.0.1",
				"protocol": "socks",
				"settings": {
					"auth": "noauth",
					"udp": true,
					"ip": "127.0.0.1"
				}
			},
			{
				"listen": "0.0.0.0",
				"port": 3333,
				"protocol": "dokodemo-door",
				"settings": {
					"network": "tcp,udp",
					"followRedirect": true
				}
			}
		],
	EOF

	if [ -z "${ss_basic_hy2_sni}" ];then
		__valid_ip_silent "${ss_basic_hy2_server}"
		if [ "$?" != "0" ];then
			# not ip, should be a domain
			ss_basic_hy2_sni=${ss_basic_hy2_server}
		else
			ss_basic_hy2_sni=""
		fi
	else
		ss_basic_hy2_sni="${ss_basic_hy2_sni}"
	fi

	validate_hy2_speed_settings
	local _hy2_norm_port=""
	_hy2_norm_port="$(fss_hy2_normalize_port_spec "${ss_basic_hy2_port}" 2>/dev/null)" || {
		echo_date "错误！当前hysteria2节点端口/端口跳跃配置无效：${ss_basic_hy2_port}"
		close_in_five flag
	}
	ss_basic_hy2_port="${_hy2_norm_port}"
	
	# outbounds area
	cat >>"${HY2_CONFIG_TEMP}" <<-EOF
		"outbounds": [
			{
				"protocol": "hysteria",
				"settings": {
					"version": 2,
					"address": "$(json_escape_str "${ss_basic_server}")",
					"port": $(get_hy2_port "${ss_basic_hy2_port}")
				},
				"streamSettings": {
					"network": "hysteria",
					"hysteriaSettings": {
						"version": 2
						,"auth": $(get_value_empty "${ss_basic_hy2_pass}")
					}
					,"security": "tls"
					,"tlsSettings": {
						"serverName": "$(json_escape_str "${ss_basic_hy2_sni}")"
	EOF

	cat >>"${HY2_CONFIG_TEMP}" <<-EOF
						,"pinnedPeerCertSha256": $(get_value_empty "${ss_basic_hy2_pcs}")
						,"verifyPeerCertByName": $(get_value_empty "${ss_basic_hy2_vcn}")
	EOF
	
	cat >>"${HY2_CONFIG_TEMP}" <<-EOF
						,"alpn": ["h3"]
					}
					,"sockopt": {"tcpFastOpen": $(get_function_switch ${ss_basic_hy2_tfo})}
	EOF

	append_hy2_finalmask "${HY2_CONFIG_TEMP}"
					
	cat >>"${HY2_CONFIG_TEMP}" <<-EOF
				}
			}
		]
		}
	EOF
	echo_date "解析xray的hysteria2配置文件..."
	if [ "${LINUX_VER}" == "26" ]; then
		sed -i '/tcpFastOpen/d' ${HY2_CONFIG_TEMP} 2>/dev/null
	fi
	run jq --tab . ${HY2_CONFIG_TEMP} >/tmp/hy2_para_tmp.txt 2>&1
	if [ "$?" != "0" ];then
		echo_date "json配置解析错误，错误信息如下："
		echo_date $(cat /tmp/hy2_para_tmp.txt) 
		echo_date "请更正你的错误然后重试！！"
		#rm -rf /tmp/hy2_para_tmp.txt
		close_in_five flag
	fi
	run jq --tab . ${HY2_CONFIG_TEMP} >${HY2_CONFIG_FILE}
	echo_date "解析成功！xray的hysteria2配置文件成功写入到${HY2_CONFIG_FILE}"
	if ! apply_xray_chain_proxy_to_config "${HY2_CONFIG_FILE}" "${ssconf_basic_node}"; then
		echo_date "错误：注入链式代理配置到Xray配置文件失败！"
		close_in_five flag
	fi
	if ! append_xray_ipv6_tproxy_inbound "${HY2_CONFIG_FILE}"; then
		echo_date "错误：追加IPv6透明代理入口到Xray配置文件失败！"
		close_in_five flag
	fi
	type fss_xray_attach_hot_switch_skeleton >/dev/null 2>&1 && { fss_xray_attach_hot_switch_skeleton "${HY2_CONFIG_FILE}" "${ssconf_basic_node}" || true; }
	fss_xray_apply_longrun_tuning "${HY2_CONFIG_FILE}" || true
}

validate_hy2_speed_settings() {
	if [ -n "${ss_basic_hy2_up}" ] && [ "$(number_test "${ss_basic_hy2_up}")" != "0" ];then
		echo_date "错误！当前hysteria2节点上行速度设置不正确，请输入纯数字！"
		close_in_five
	fi
	if [ -n "${ss_basic_hy2_dl}" ] && [ "$(number_test "${ss_basic_hy2_dl}")" != "0" ];then
		echo_date "错误！当前hysteria2节点下行速度设置不正确，请输入纯数字！"
		close_in_five
	fi

	if [ -n "${ss_basic_hy2_up}" -a -z "${ss_basic_hy2_dl}" ]; then
		echo_date "错误！当前hysteria2节点设置了上行速度未设置下行！请更正！"
		close_in_five
	elif [ -z "${ss_basic_hy2_up}" -a -n "${ss_basic_hy2_dl}" ]; then
		echo_date "错误！当前hysteria2节点设置了下行速度未设置上行！请更正！"
		close_in_five
	elif [ -z "${ss_basic_hy2_up}" -a -z "${ss_basic_hy2_dl}" ]; then
		if [ -z "${ss_basic_hy2_cg}" ];then
			echo_date "提醒！hysteria2协议未设置上行和下行速度，拥塞算法将采用：bbr！"
		else
			echo_date "提醒！hysteria2协议未设置上行和下行速度，拥塞算法将采用：bbr，而不是你设置的：${ss_basic_hy2_cg}"
		fi
	elif [ -n "${ss_basic_hy2_up}" -a -n "${ss_basic_hy2_dl}" ]; then
		if [ -z "${ss_basic_hy2_cg}" ];then
			echo_date "hysteria2协议拥塞算法将采用有上下行情况下的默认设置：brutal"
		else
			echo_date "hysteria2协议拥塞算法将采用你设置的：${ss_basic_hy2_cg}"
		fi
	fi
}

start_hy2(){
	# tfo
	if [ "${LINUX_VER}" != "26" ]; then
		if [ "${ss_basic_hy2_tfo}" == "1" ]; then
			echo_date "hysteria2协议开启tcp fast open支持"
			echo 3 >/proc/sys/net/ipv4/tcp_fastopen
		else
			echo 1 >/proc/sys/net/ipv4/tcp_fastopen
		fi
	fi

	type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
	echo_date "开启Xray主进程，用以运行hysteria2协议节点..."
	cd /koolshare/bin
	local xray_memlimit=""
	xray_memlimit="$(fss_xray_gomemlimit)"
	run_bg env "GOMEMLIMIT=${xray_memlimit}" /koolshare/bin/xray run -c $HY2_CONFIG_FILE
	detect_running_status3 xray 23456 0 force || {
		type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
		return 1
	}
	if [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && type fss_fp_xray_input_sig >/dev/null 2>&1; then
		local _fp_x_conf="${HY2_CONFIG_FILE:-${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}}"
		local _fp_x_sig="" _fp_x_jsig="" _fp_x_pid="" _fp_x_proc=""
		_fp_x_sig="$(fss_fp_xray_input_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_jsig="$(fss_fp_file_sig "${_fp_x_conf}" 2>/dev/null || true)"
		_fp_x_pid="$(pidof xray 2>/dev/null | awk 'NF == 1 {print $1}')"
		[ -n "${_fp_x_pid}" ] && _fp_x_proc="$(fss_fp_proc_identity "${_fp_x_pid}" 2>/dev/null || true)"
		if [ -n "${_fp_x_sig}" ] && [ -n "${_fp_x_jsig}" ] && [ -n "${_fp_x_proc}" ]; then
			fss_fp_publish xray "${_fp_x_sig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_json "${_fp_x_jsig}" >/dev/null 2>&1 || true
			fss_fp_publish xray_proc_id "${_fp_x_proc}" >/dev/null 2>&1 || true
		fi
	fi
}


start_naive(){
	if [ -f "/koolshare/bin/naive" ];then
		chmod +x /koolshare/bin/naive
		local ret=$(run /koolshare/bin/naive --version 2>&1)
		if [ -z "${ret}" ];then
			echo_date "检测到/koolshare/bin/目录下存在naive文件，但是无法运行！"
			echo_date "请确保你下载了正确的二进制文件！"
			close_in_five flag
		fi
	else
		local pkg_arch=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_ARCH=.+"|awk -F "=" '{print $2}'|sed 's/"//g')
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		echo_date "重要提醒！！"
		echo_date ""
		echo_date "检测到你需要使用naive！但是本插件默认没有提供相关的二进制文件！"
		echo_date "请前往下面的链接下载naive二进制，并将其放置在路由器的/koolshare/bin目录后重启插件！"
		echo_date "https://raw.githubusercontent.com/astralmagic/fancyss_hnd_LTS/lts/fancyss/bin-${pkg_arch}/naive"
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		close_in_five flag
	fi
	
	echo_date "开启ipt2socks进程..."
	run_bg ipt2socks -p 23456 -l 3333 -b 0.0.0.0 -B :: -n 10000 -R
	detect_running_status2 ipt2socks 23456
	
	echo_date "开启NaïveProxy主进程..."
	case "${ss_basic_naive_prot}" in
	https|quic) ;;
	*)
		echo_date "NaïveProxy 协议参数非法：${ss_basic_naive_prot}"
		close_in_five flag
		;;
	esac
	case "${ss_basic_naive_port}" in
	''|*[!0-9]*)
		echo_date "NaïveProxy 端口参数非法：${ss_basic_naive_port}"
		close_in_five flag
		;;
	esac
	rm -f /tmp/naive.json >/dev/null 2>&1
	local _naive_proxy_uri=""
	if type fss_naive_build_proxy_uri >/dev/null 2>&1; then
		_naive_proxy_uri="$(fss_naive_build_proxy_uri "${ss_basic_naive_prot}" "${ss_basic_naive_user}" "${ss_basic_password}" "${ss_basic_server}" "${ss_basic_naive_port}")" || {
			echo_date "NaïveProxy 代理地址构造失败！"
			close_in_five flag
		}
	else
		_naive_proxy_uri="$(run jq -rn \
			--arg prot "${ss_basic_naive_prot}" \
			--arg user "${ss_basic_naive_user}" \
			--arg pass "${ss_basic_password}" \
			--arg host "${ss_basic_server}" \
			--arg port "${ss_basic_naive_port}" \
			'($host | if test(":") and (startswith("[") | not) then "[\(.)]" else . end) as $h | "\($prot)://\($user | @uri):\($pass | @uri)@\($h):\($port)"')" || {
			echo_date "NaïveProxy 代理地址构造失败！"
			close_in_five flag
		}
	fi
	(
		umask 077
		run jq -n \
			--arg listen "socks://127.0.0.1:23456" \
			--arg proxy "${_naive_proxy_uri}" \
			'{listen: $listen, proxy: $proxy}' > /tmp/naive.json
	)
	run_bg naive /tmp/naive.json
	detect_running_status2 naive 23456
}

start_tuic(){
	if [ -f "/koolshare/bin/tuic-client" ];then
		chmod +x /koolshare/bin/tuic-client
		local ret=$(run /koolshare/bin/tuic-client --help 2>&1)
		if [ -z "${ret}" ];then
			echo_date "检测到/koolshare/bin/目录下存在tuic-client文件，但是无法运行！"
			echo_date "请确保你下载了正确的二进制文件！"
			close_in_five flag
		fi
	else
		local pkg_arch=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_ARCH=.+"|awk -F "=" '{print $2}'|sed 's/"//g')
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		echo_date "重要提醒！！"
		echo_date ""
		echo_date "检测到你需要使用tuic-client！但是当前/koolshare/bin目录下缺少此二进制文件！"
		echo_date "请前往下面的链接下载对应平台的tuic-client，并将其放置在路由器的/koolshare/bin目录后重启插件！"
		echo_date "https://raw.githubusercontent.com/astralmagic/fancyss_hnd_LTS/lts/fancyss/bin-${pkg_arch}/tuic-client"
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		close_in_five flag
	fi
	
	rm -rf /koolshare/ss/tuic.json 2>/dev/null
	echo "${ss_basic_tuic_json}" | base64_decode >/tmp/tuic_tmp_1.json
	local RELAY=$(cat /tmp/tuic_tmp_1.json | run jq '.relay')

	echo_date "解析tuic配置文件..."
	echo "{\"local\": {\"server\": \"127.0.0.1:23456\"},\"log_level\": \"warn\"}" | run jq --argjson args "$RELAY" '. + {relay: ($args + {startup_mode: "eager"})}' >/koolshare/ss/tuic.json

	# 检测用户是否配置了ip地址
	local tuic_server_raw=$(cat /koolshare/ss/tuic.json | run jq -r '.relay.server')
	local tuic_server=""
	case "${tuic_server_raw}" in
	\[*\]:*)
		tuic_server="${tuic_server_raw#\[}"
		tuic_server="${tuic_server%\]:*}"
		;;
	\[*\])
		tuic_server="${tuic_server_raw#\[}"
		tuic_server="${tuic_server%\]}"
		;;
	*:* )
		tuic_server="${tuic_server_raw%:*}"
		;;
	*)
		tuic_server="${tuic_server_raw}"
		;;
	esac
	if [ -z "${tuic_server}" -o "${tuic_server}" == "null" ];then
		echo_date "检测到你的tuic配置文件未配置服务器地址/域名，请修改配置，退出！"
		close_in_five
	fi

	local tuic_server_is_domain=""
	[ -n "$(is_domain "${tuic_server}")" ] && tuic_server_is_domain="1"
	cat /koolshare/ss/tuic.json | run jq 'del(.relay.ip)' | run sponge /koolshare/ss/tuic.json
	if [ -n "${tuic_server_is_domain}" ];then
		echo_date "检测到tuic节点使用【动态解析】模式，移除 relay.ip，保留 relay.server 域名直连解析。"
	else
		echo_date "检测到tuic配置server已直接使用ip地址：${tuic_server}，跳过域名解析。"
	fi
	
	echo_date "开启ipt2socks进程..."
	run_bg ipt2socks -p 23456 -l 3333 -b 0.0.0.0 -B :: -n 10000 -R
	detect_running_status2 ipt2socks 23456
	
	echo_date "开启tuic-client主进程..."
	run_bg tuic-client -c /koolshare/ss/tuic.json
	detect_running_status tuic-client
}

anytls_hostport() {
	local host="$1"
	local port="$2"

	case "${host}" in
	*:* )
		case "${host}" in
		\[*\])
			printf '%s:%s' "${host}" "${port}"
			;;
		*)
			printf '[%s]:%s' "${host}" "${port}"
			;;
		esac
		;;
	*)
		printf '%s:%s' "${host}" "${port}"
		;;
	esac
}

start_anytls(){
	local ret=""
	local server_addr=""
	local pass_file="/tmp/anytls_pass"
	local verify_arg=""

	if [ -f "/koolshare/bin/anytls-zig" ];then
		chmod +x /koolshare/bin/anytls-zig
		ret=$(run /koolshare/bin/anytls-zig --version 2>&1)
		if [ -z "${ret}" ];then
			echo_date "检测到/koolshare/bin/目录下存在anytls-zig文件，但是无法运行！"
			echo_date "请确保你下载了正确的二进制文件！"
			close_in_five flag
		fi
		type sync_anytls_udp_capability_dbus >/dev/null 2>&1 && sync_anytls_udp_capability_dbus || true
	else
		local pkg_arch=$(cat /koolshare/webs/Module_shadowsocks.asp | tr -d '\r' | grep -Eo "PKG_ARCH=.+"|awk -F "=" '{print $2}'|sed 's/"//g')
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		echo_date "重要提醒！！"
		echo_date ""
		echo_date "检测到你需要使用AnyTLS！但是当前/koolshare/bin目录下缺少anytls-zig二进制文件！"
		echo_date "请安装fancyss full版本，或确认对应平台的anytls-zig已经正确安装。"
		echo_date "当前平台：${pkg_arch}"
		echo_date ""
		echo_date "+++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++"
		echo_date ""
		close_in_five flag
	fi

	[ -n "${ss_basic_anytls_server}" ] || {
		echo_date "检测到AnyTLS节点未配置服务器地址/域名，请修改配置，退出！"
		close_in_five flag
	}
	[ -n "${ss_basic_anytls_port}" ] || ss_basic_anytls_port="443"
	[ -n "${ss_basic_anytls_pass}" ] || {
		echo_date "检测到AnyTLS节点未配置密码，请修改配置，退出！"
		close_in_five flag
	}

	server_addr="$(anytls_hostport "${ss_basic_anytls_server}" "${ss_basic_anytls_port}")"
	if ! (umask 077; rm -f "${pass_file}" && set -C && printf '%s' "${ss_basic_anytls_pass}" > "${pass_file}"); then
		echo_date "无法安全写入AnyTLS密码文件，退出！"
		close_in_five flag
		return 1
	fi
	if [ "${ss_basic_anytls_ai}" = "1" ]; then
		verify_arg="--insecure"
	else
		verify_arg="--verify"
	fi

	echo_date "开启ipt2socks进程..."
	run_bg_detached ipt2socks -p 23456 -l 3333 -b 0.0.0.0 -B :: -n 10000 -R
	detect_running_status2 ipt2socks 23456

	echo_date "开启AnyTLS客户端进程..."
	if [ -n "${ss_basic_anytls_sni}" ]; then
		run_bg_detached /koolshare/bin/anytls-zig -server "${server_addr}" --password-file "${pass_file}" -l 127.0.0.1:23456 -sni "${ss_basic_anytls_sni}" "${verify_arg}"
	else
		run_bg_detached /koolshare/bin/anytls-zig -server "${server_addr}" --password-file "${pass_file}" -l 127.0.0.1:23456 "${verify_arg}"
	fi
	detect_running_status3 anytls-zig 23456 1 force
}

is_cron_int_range() {
	local val="$1" min="$2" max="$3"
	case "${val}" in
	''|*[!0-9]*) return 1 ;;
	esac
	[ "${val}" -ge "${min}" ] && [ "${val}" -le "${max}" ]
}

is_cron_hour_csv() {
	local raw="$1" item="" old_ifs="${IFS}"
	[ -n "${raw}" ] || return 1
	case "${raw}" in
	*[!0-9,]*|,*|*,|*,,*) return 1 ;;
	esac
	IFS=','
	for item in ${raw}; do
		IFS="${old_ifs}"
		is_cron_int_range "${item}" 0 23 || return 1
		IFS=','
	done
	IFS="${old_ifs}"
	return 0
}

write_cron_job() {
	# 定时规则更新
	sed -i '/ssupdate/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	if [ "1" == "${ss_basic_rule_update}" ]; then
		if is_cron_int_range "${ss_basic_rule_update_time}" 0 23; then
			echo_date "⏰️fancyss规则定时更新任务启用，每天${ss_basic_rule_update_time}点自动检测更新规则."
			cru a ssupdate "0 ${ss_basic_rule_update_time} * * * /bin/sh /koolshare/scripts/ss_rule_update.sh"
		else
			echo_date "⚠️fancyss规则定时更新时间参数非法，已跳过。"
		fi
	else
		echo_date "❎️fancyss规则定时更新任务未启用！"
	fi
	
	# 定时订阅
	if type subprof_rebuild_cron_jobs >/dev/null 2>&1 && subprof_has_profiles; then
		subprof_rebuild_cron_jobs >/dev/null 2>&1 || echo_date "订阅定时任务恢复失败，请重新保存订阅配置。"
	else
		sed -i '/ssnodeupdate/d;/ssnodeprof_/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
		if [ "${ss_basic_node_update}" == "1" ]; then
			if is_cron_int_range "${ss_basic_node_update_hr}" 0 23 && is_cron_int_range "${ss_basic_node_update_day}" 0 7; then
				if [ "${ss_basic_node_update_day}" == "0" ]; then
					cru a ssnodeupdate "0 ${ss_basic_node_update_hr} * * * /koolshare/scripts/ss_node_subscribe.sh fancyss 3"
					echo_date "⏰️fancyss定时更新订阅任务启用，每天${ss_basic_node_update_hr}点自动更新订阅。"
				else
					cru a ssnodeupdate "0 ${ss_basic_node_update_hr} * * ${ss_basic_node_update_day} /koolshare/scripts/ss_node_subscribe.sh fancyss 3"
					echo_date "⏰️fancyss定时更新订阅任务启用，每周${ss_basic_node_update_day}的${ss_basic_node_update_hr}点自动更新订阅。"
				fi
			else
				echo_date "⚠️fancyss定时更新订阅时间参数非法，已跳过。"
			fi
		else
			echo_date "❎️fancyss定时更新订阅节点任务未启用！"
		fi
	fi
	
	# 定时webtest
	sed -i '/sslatencyjob/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	if [ "${ss_basic_lt_cru_opts}" == "1" ]; then
		if is_cron_int_range "${ss_basic_lt_cru_time}" 1 59; then
			echo_date "⏰️fancyss 节点web落地延迟检测任务启用，设置每隔${ss_basic_lt_cru_time}分钟检测一次..."
			sed -i '/sslatencyjob/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
			cru a sslatencyjob "*/${ss_basic_lt_cru_time} * * * * /koolshare/scripts/ss_webtest.sh 2"
		else
			echo_date "⚠️fancyss节点web落地延迟检测间隔非法，已跳过。"
		fi
	else
		echo_date "❎️fancyss节点web落地延迟检测任务未启用！"
	fi
}

kill_cron_job() {
	if [ -n "$(cru l | grep ssupdate)" ]; then
		echo_date "删除fancyss规则定时更新任务..."
		sed -i '/ssupdate/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	fi
	if [ -n "$(cru l | grep -E 'ssnodeupdate|ssnodeprof_')" ]; then
		echo_date "删除定时订阅任务..."
		sed -i '/ssnodeupdate/d;/ssnodeprof_/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	fi
	if [ -n "$(cru l | grep sslatencyjob)" ]; then
		echo_date 删除SSR定时订阅任务...
		sed -i '/sslatencyjob/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	fi
}
#--------------------------------------nat part begin------------------------------------------------
load_tproxy() {
	MODULES="xt_TPROXY xt_socket xt_comment"
	for MODULE in ${MODULES}
	do
		lsmod | grep ${MODULE} &>/dev/null
		if [ "$?" != "0" ]; then
			echo_date "加载${MODULE}模块..."
			modprobe ${MODULE}.ko
		else
			echo_date "${MODULE}模块已加载..."
		fi
	done
}

flush_ipset() {
	# flush ipset
	local existing_sets=""
	local set_name=""
	local restore_file="/tmp/fss_ipset_flush.$$"
	local restore_ok="0"

	existing_sets="$(ipset list -name 2>/dev/null)"
	if [ -n "${existing_sets}" ]; then
		: > "${restore_file}" || true
		while IFS= read -r set_name
		do
			case "${set_name}" in
			ignlist|ignlist6|white_list|white_list6|white_static|white_static6|black_list|black_list6|black_static|black_static6|chnlist|chnlist6|gfwlist|gfwlist6|router|router6|chnroute|chnroute6|fss_shunt_rule6|fss_shunt_rule6_tmp|fss_shunt_dns6|fss_shunt_dns_net6)
				printf 'flush %s\ndestroy %s\n' "${set_name}" "${set_name}" >> "${restore_file}"
				;;
			esac
		done <<EOF
${existing_sets}
EOF
		if [ -s "${restore_file}" ]; then
			echo_date "清除ipset规则集..."
			if ipset -R < "${restore_file}" >/dev/null 2>&1; then
				restore_ok="1"
			fi
		fi
		rm -f "${restore_file}" >/dev/null 2>&1
	fi

	if [ "${restore_ok}" != "1" ]; then
		echo_date "清除ipset规则集..."
		ipset -F ignlist >/dev/null 2>&1 && ipset -X ignlist >/dev/null 2>&1
		ipset -F ignlist6 >/dev/null 2>&1 && ipset -X ignlist6 >/dev/null 2>&1

		ipset -F white_list >/dev/null 2>&1 && ipset -X white_list >/dev/null 2>&1
		ipset -F white_list6 >/dev/null 2>&1 && ipset -X white_list6 >/dev/null 2>&1

		ipset -F black_list >/dev/null 2>&1 && ipset -X black_list >/dev/null 2>&1
		ipset -F black_list6 >/dev/null 2>&1 && ipset -X black_list6 >/dev/null 2>&1

		ipset -F chnlist >/dev/null 2>&1 && ipset -X chnlist >/dev/null 2>&1
		ipset -F chnlist6 >/dev/null 2>&1 && ipset -X chnlist6 >/dev/null 2>&1

		ipset -F gfwlist >/dev/null 2>&1 && ipset -X gfwlist >/dev/null 2>&1
		ipset -F gfwlist6 >/dev/null 2>&1 && ipset -X gfwlist6 >/dev/null 2>&1

		ipset -F router >/dev/null 2>&1 && ipset -X router >/dev/null 2>&1
		ipset -F router6 >/dev/null 2>&1 && ipset -X router6 >/dev/null 2>&1

		ipset -F chnroute >/dev/null 2>&1 && ipset -X chnroute >/dev/null 2>&1
		ipset -F chnroute6 >/dev/null 2>&1 && ipset -X chnroute6 >/dev/null 2>&1
		for set_name in fss_shunt_rule6 fss_shunt_rule6_tmp fss_shunt_dns6 fss_shunt_dns_net6; do
			ipset -F "${set_name}" >/dev/null 2>&1 && ipset -X "${set_name}" >/dev/null 2>&1
		done
	fi
	#remove_redundant_rule
	local ip_rule_exist=$(ip rule show | grep "lookup 310" | grep -c 310)
	if [ -n "${ip_rule_exist}" ]; then
		#echo_date 清除重复的ip rule规则.
		until [ "${ip_rule_exist}" == "0" ]; do
			IP_ARG=$(ip rule show | grep "lookup 310" | head -n 1 | cut -d " " -f3,4,5,6)
			ip rule del $IP_ARG
			ip_rule_exist=$(expr $ip_rule_exist - 1)
		done
	fi
	#remove_route_table
	#echo_date 删除ip route规则.
	ip route del local 0.0.0.0/0 dev lo table 310 >/dev/null 2>&1
}

flush_iptables_restore_append() {
	local ipt="$1"
	local table="$2"
	local match="$3"
	local label="$4"
	local restore_file="$5"
	local rules=""
	local line=""
	local chain=""

	[ -n "${ipt}" ] || return 1
	[ -n "${restore_file}" ] || return 1
	if type fss_fw_filter_plugin_rules >/dev/null 2>&1; then
		local _fam="v4"
		[ "${ipt}" = "ip6tables" ] && _fam="v6"
		rules="$("${ipt}" -t "${table}" -S 2>/dev/null | fss_fw_filter_plugin_rules "${_fam}" "${table}")"
	else
		rules="$("${ipt}" -t "${table}" -S 2>/dev/null | grep -E "${match}")"
	fi
	[ -n "${rules}" ] || return 1
	echo_date "${label}"
	{
		printf '*%s\n' "${table}"
		while IFS= read -r line
		do
			case "${line}" in
			-A\ *)
				printf -- '-D %s\n' "${line#-A }"
				;;
			esac
		done <<EOF
${rules}
EOF
		while IFS= read -r line
		do
			case "${line}" in
			-N\ *)
				chain="${line#-N }"
				printf -- '-F %s\n-X %s\n' "${chain}" "${chain}"
				;;
			esac
		done <<EOF
${rules}
EOF
		echo COMMIT
	} >> "${restore_file}"
	return 0
}

flush_iptables_legacy_table() {
	local ipt="$1"
	local table="$2"
	local match="$3"
	local label="$4"
	local rules=""
	local line=""
	local chain=""

	if type fss_fw_filter_plugin_rules >/dev/null 2>&1; then
		local _fam="v4"
		[ "${ipt}" = "ip6tables" ] && _fam="v6"
		rules="$("${ipt}" -t "${table}" -S 2>/dev/null | fss_fw_filter_plugin_rules "${_fam}" "${table}" | sort)"
	else
		rules="$("${ipt}" -t "${table}" -S 2>/dev/null | grep -E "${match}" | sort)"
	fi
	[ -n "${rules}" ] || return 0
	echo_date "${label}"
	while IFS= read -r line
	do
		case "${line}" in
		-A\ *)
			set -- ${line}
			shift
			run_bg "${ipt}" -t "${table}" -D "$@"
			;;
		-N\ *)
			chain="${line#-N }"
			run_bg "${ipt}" -t "${table}" -F "${chain}"
			run_bg "${ipt}" -t "${table}" -X "${chain}"
			;;
		esac
	done <<EOF
${rules}
EOF
}

# creat ipset rules
creat_ipset() {
	echo_date "创建ipset名单"
	local chnroute4_file="${FSS_CHNROUTE4_FILE:-/koolshare/ss/rules/chnroute.txt}"
	local chnroute6_file="${FSS_CHNROUTE6_FILE:-/koolshare/ss/rules/chnroute6.txt}"
	if [ "${ss_basic_mode}" = "7" ] && type fss_shunt_get_runtime_chnroute4_file >/dev/null 2>&1; then
		local runtime_chnroute4=""
		local runtime_chnroute6=""
		runtime_chnroute4="$(fss_shunt_get_runtime_chnroute4_file 2>/dev/null || true)"
		runtime_chnroute6="$(fss_shunt_get_runtime_chnroute6_file 2>/dev/null || true)"
		[ -n "${runtime_chnroute4}" ] && chnroute4_file="${runtime_chnroute4}"
		[ -n "${runtime_chnroute6}" ] && chnroute6_file="${runtime_chnroute6}"
	fi

	# 纯 DNS 动态写入的集合启用 24h timeout，避免 Cloudflare/Akamai/AWS 共享 CDN IP 长期残留导致错分流；
	# 保留 ignlist*/chnroute*/white_static*/black_static*/white_list*/black_list* 永不过期。
	local _dyn_set="" _dyn_hdr="" _dyn_opts=""
	local _fss_dyn_opts_chnlist="" _fss_dyn_opts_chnlist6="" _fss_dyn_opts_gfwlist="" _fss_dyn_opts_gfwlist6="" _fss_dyn_opts_router="" _fss_dyn_opts_router6=""
	for _dyn_set in chnlist chnlist6 gfwlist gfwlist6 router router6; do
		_dyn_opts="timeout 86400"
		_dyn_hdr="$(ipset list -t "${_dyn_set}" </dev/null 2>/dev/null | sed -n '/^Header:/p')"
		if [ -n "${_dyn_hdr}" ]; then
			case "${_dyn_hdr}" in
			*timeout*) ;;
			*)
				if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
					_dyn_opts=""
				else
					ipset destroy "${_dyn_set}" </dev/null >/dev/null 2>&1 || _dyn_opts=""
				fi
				;;
			esac
		fi
		eval "_fss_dyn_opts_${_dyn_set}=\"${_dyn_opts}\""
	done

	local _fp_skip_chn4="0"
	local _fp_skip_chn6="0"
	local _fp_chn4_sig=""
	local _fp_chn6_sig=""
	if [ "${ss_basic_fp_reuse_chnroute:-0}" = "1" ] && type fss_fp_chnroute_sig >/dev/null 2>&1; then
		_fp_chn4_sig="$(fss_fp_chnroute_sig inet "${chnroute4_file}" 2>/dev/null || true)"
		local _fp_chn4_prev="" _fp_chn4_cnt="" _fp_chn4_msig=""
		_fp_chn4_prev="$(fss_fp_read chnroute 2>/dev/null || true)"
		_fp_chn4_cnt="$(fss_fp_read chnroute_entries 2>/dev/null || true)"
		_fp_chn4_msig="$(fss_fp_read chnroute_members 2>/dev/null || true)"
		if fss_fp_matches "${_fp_chn4_sig}" "${_fp_chn4_prev}" && fss_fp_chnroute_runtime_ok chnroute inet "${_fp_chn4_cnt}" "${_fp_chn4_msig}"; then
			_fp_skip_chn4="1"
			echo_date "[fp-reuse] chnroute 签名命中且内核集合内容一致（entries=${_fp_chn4_cnt}），跳过重建。"
		else
			echo_date "[fp-reuse] chnroute 未命中或集合需重建（原因：$([ -z "${_fp_chn4_sig}" ] && echo 无签名 || { fss_fp_matches "${_fp_chn4_sig}" "${_fp_chn4_prev}" && echo 集合异常或内容漂移 || echo 输入变化; })）。"
		fi
		_fp_chn6_sig="$(fss_fp_chnroute_sig inet6 "${chnroute6_file}" 2>/dev/null || true)"
		local _fp_chn6_prev="" _fp_chn6_cnt="" _fp_chn6_msig=""
		_fp_chn6_prev="$(fss_fp_read chnroute6 2>/dev/null || true)"
		_fp_chn6_cnt="$(fss_fp_read chnroute6_entries 2>/dev/null || true)"
		_fp_chn6_msig="$(fss_fp_read chnroute6_members 2>/dev/null || true)"
		if fss_fp_matches "${_fp_chn6_sig}" "${_fp_chn6_prev}" && fss_fp_chnroute_runtime_ok chnroute6 inet6 "${_fp_chn6_cnt}" "${_fp_chn6_msig}"; then
			_fp_skip_chn6="1"
			echo_date "[fp-reuse] chnroute6 签名命中且内核集合内容一致（entries=${_fp_chn6_cnt}），跳过重建。"
		else
			echo_date "[fp-reuse] chnroute6 未命中或集合需重建（原因：$([ -z "${_fp_chn6_sig}" ] && echo 无签名 || { fss_fp_matches "${_fp_chn6_sig}" "${_fp_chn6_prev}" && echo 集合异常或内容漂移 || echo 输入变化; })）。"
		fi
	elif type fss_fp_clear >/dev/null 2>&1; then
		fss_fp_clear chnroute; fss_fp_clear chnroute_entries; fss_fp_clear chnroute_members
		fss_fp_clear chnroute6; fss_fp_clear chnroute6_entries; fss_fp_clear chnroute6_members
	fi

	# 使用暂存文件先验证 chnroute/chnroute6 输入完整性，再调用 ipset -R 原子替换，
	# 防止输入缺失或管道上游 sed 读取失败导致空集合/残缺集合被交换入现网或错误发布指纹。
	local _stage_dir="/tmp/fss_ipset_stage.$$"
	rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
	if ! mkdir -p "${_stage_dir}" 2>/dev/null; then
		echo_date "错误：无法创建 ipset 暂存目录 ${_stage_dir}！"
		return 1
	fi
	chmod 700 "${_stage_dir}" >/dev/null 2>&1 || true

	local _stage_c4="${_stage_dir}/chnroute4.add"
	local _stage_c6="${_stage_dir}/chnroute6.add"
	local _stage_restore="${_stage_dir}/restore.ipset"
	local _c4_exp_cnt="" _c4_exp_msig=""
	local _c6_exp_cnt="" _c6_exp_msig=""

	if [ "${_fp_skip_chn4}" != "1" ]; then
		if [ ! -r "${chnroute4_file}" ] || [ ! -s "${chnroute4_file}" ] || ! sed -e "s/^/add chnroute_tmp &/g" "${chnroute4_file}" > "${_stage_c4}"; then
			echo_date "错误：读取 chnroute 输入文件（${chnroute4_file}）失败，拒绝交换不完整集合！"
			if type fss_fp_clear >/dev/null 2>&1; then
				fss_fp_clear chnroute; fss_fp_clear chnroute_entries; fss_fp_clear chnroute_members
			fi
			rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
			return 1
		fi
		awk '$1 == "add" && NF >= 3 {sub(/\r$/, "", $3); print $3}' "${_stage_c4}" | LC_ALL=C sort -u > "${_stage_dir}/c4.members"
		_c4_exp_cnt="$(wc -l < "${_stage_dir}/c4.members" 2>/dev/null | tr -d ' ')"
		if [ "${_c4_exp_cnt:-0}" -le 0 ]; then
			echo_date "错误：chnroute 暂存结果为空（${chnroute4_file}），拒绝交换空集合！"
			if type fss_fp_clear >/dev/null 2>&1; then
				fss_fp_clear chnroute; fss_fp_clear chnroute_entries; fss_fp_clear chnroute_members
			fi
			rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
			return 1
		fi
		if [ "${ss_basic_fp_reuse_chnroute:-0}" = "1" ] && type fss_fp_hash_stdin >/dev/null 2>&1; then
			_c4_exp_msig="$(fss_fp_hash_stdin < "${_stage_dir}/c4.members" 2>/dev/null || true)"
		fi
	fi

	if [ "${_fp_skip_chn6}" != "1" ]; then
		if [ ! -r "${chnroute6_file}" ] || [ ! -s "${chnroute6_file}" ] || ! sed -e "s/^/add chnroute6_tmp &/g" "${chnroute6_file}" > "${_stage_c6}"; then
			echo_date "错误：读取 chnroute6 输入文件（${chnroute6_file}）失败，拒绝交换不完整集合！"
			if type fss_fp_clear >/dev/null 2>&1; then
				fss_fp_clear chnroute6; fss_fp_clear chnroute6_entries; fss_fp_clear chnroute6_members
			fi
			rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
			return 1
		fi
		awk '$1 == "add" && NF >= 3 {sub(/\r$/, "", $3); print $3}' "${_stage_c6}" | LC_ALL=C sort -u > "${_stage_dir}/c6.members"
		_c6_exp_cnt="$(wc -l < "${_stage_dir}/c6.members" 2>/dev/null | tr -d ' ')"
		if [ "${_c6_exp_cnt:-0}" -le 0 ]; then
			echo_date "错误：chnroute6 暂存结果为空（${chnroute6_file}），拒绝交换空集合！"
			if type fss_fp_clear >/dev/null 2>&1; then
				fss_fp_clear chnroute6; fss_fp_clear chnroute6_entries; fss_fp_clear chnroute6_members
			fi
			rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
			return 1
		fi
		if [ "${ss_basic_fp_reuse_chnroute:-0}" = "1" ] && type fss_fp_hash_stdin >/dev/null 2>&1; then
			_c6_exp_msig="$(fss_fp_hash_stdin < "${_stage_dir}/c6.members" 2>/dev/null || true)"
		fi
	fi

	# 使用ipset restore批量创建/原子替换网段；Fail-Closed 重启期间不清空正在被防火墙链引用的既有集合，防止 GFWList/黑名单瞬间变空导致流量直连放行
	if ! {
		echo "create ignlist nethash -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush ignlist"
		echo "create ignlist6 nethash family inet6 -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush ignlist6"

		echo "create white_list nethash -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush white_list"
		echo "create white_list6 nethash family inet6 -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush white_list6"
		echo "create white_static nethash -exist"
		echo "create white_static6 nethash family inet6 -exist"

		echo "create black_list nethash -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush black_list"
		echo "create black_list6 nethash family inet6 -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush black_list6"
		echo "create black_static nethash -exist"
		echo "create black_static6 nethash family inet6 -exist"

		echo "create chnlist nethash${_fss_dyn_opts_chnlist:+ ${_fss_dyn_opts_chnlist}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush chnlist"
		echo "create chnlist6 nethash family inet6${_fss_dyn_opts_chnlist6:+ ${_fss_dyn_opts_chnlist6}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush chnlist6"

		echo "create gfwlist nethash${_fss_dyn_opts_gfwlist:+ ${_fss_dyn_opts_gfwlist}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush gfwlist"
		echo "create gfwlist6 nethash family inet6${_fss_dyn_opts_gfwlist6:+ ${_fss_dyn_opts_gfwlist6}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush gfwlist6"

		echo "create router nethash${_fss_dyn_opts_router:+ ${_fss_dyn_opts_router}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush router"
		echo "create router6 nethash family inet6${_fss_dyn_opts_router6:+ ${_fss_dyn_opts_router6}} -exist"
		[ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] || echo "flush router6"

		if [ "${_fp_skip_chn4}" != "1" ]; then
			echo "create chnroute nethash -exist"
			echo "create chnroute_tmp nethash -exist"
			echo "flush chnroute_tmp"
			cat "${_stage_c4}"
			echo "swap chnroute chnroute_tmp"
			echo "destroy chnroute_tmp"
		fi

		if [ "${_fp_skip_chn6}" != "1" ]; then
			echo "create chnroute6 nethash family inet6 -exist"
			echo "create chnroute6_tmp nethash family inet6 -exist"
			echo "flush chnroute6_tmp"
			cat "${_stage_c6}"
			echo "swap chnroute6 chnroute6_tmp"
			echo "destroy chnroute6_tmp"
		fi

		echo "COMMIT"
	} > "${_stage_restore}" || ! ipset -R < "${_stage_restore}"; then
		if type fss_fp_clear >/dev/null 2>&1; then
			[ "${_fp_skip_chn4}" != "1" ] && { fss_fp_clear chnroute; fss_fp_clear chnroute_entries; fss_fp_clear chnroute_members; }
			[ "${_fp_skip_chn6}" != "1" ] && { fss_fp_clear chnroute6; fss_fp_clear chnroute6_entries; fss_fp_clear chnroute6_members; }
		fi
		rm -rf "${_stage_dir}" >/dev/null 2>&1 || true
		return 1
	fi
	rm -rf "${_stage_dir}" >/dev/null 2>&1 || true

	if [ "${ss_basic_fp_reuse_chnroute:-0}" = "1" ] && type fss_fp_publish >/dev/null 2>&1; then
		if [ "${_fp_skip_chn4}" != "1" ] && [ -n "${_fp_chn4_sig}" ]; then
			if fss_fp_chnroute_runtime_ok chnroute inet "${_c4_exp_cnt}" "${_c4_exp_msig}"; then
				fss_fp_publish chnroute "${_fp_chn4_sig}" >/dev/null 2>&1 || true
				fss_fp_publish chnroute_entries "${_c4_exp_cnt}" >/dev/null 2>&1 || true
				fss_fp_publish chnroute_members "${_c4_exp_msig}" >/dev/null 2>&1 || true
			else
				fss_fp_clear chnroute; fss_fp_clear chnroute_entries; fss_fp_clear chnroute_members
			fi
		fi
		if [ "${_fp_skip_chn6}" != "1" ] && [ -n "${_fp_chn6_sig}" ]; then
			if fss_fp_chnroute_runtime_ok chnroute6 inet6 "${_c6_exp_cnt}" "${_c6_exp_msig}"; then
				fss_fp_publish chnroute6 "${_fp_chn6_sig}" >/dev/null 2>&1 || true
				fss_fp_publish chnroute6_entries "${_c6_exp_cnt}" >/dev/null 2>&1 || true
				fss_fp_publish chnroute6_members "${_c6_exp_msig}" >/dev/null 2>&1 || true
			else
				fss_fp_clear chnroute6; fss_fp_clear chnroute6_entries; fss_fp_clear chnroute6_members
			fi
		fi
	fi
}

get_action_chain() {
	case "$1" in
	0)
		echo "RETURN"
		;;
	1)
		echo "SHADOWSOCKS_GFW"
		;;
	2)
		echo "SHADOWSOCKS_CHN"
		;;
	3)
		echo "SHADOWSOCKS_GAM"
		;;
	5)
		echo "SHADOWSOCKS_GLO"
		;;
	6)
		echo "SHADOWSOCKS_HOM"
		;;
	7)
		if [ "${ss_basic_mode}" = "7" ]; then
			echo "SHADOWSOCKS_SHU"
		else
			get_action_chain "$(get_runtime_proxy_mode)"
		fi
		;;
	esac
}

get_action_chain6() {
	case "$1" in
	0)
		echo "RETURN"
		;;
	1)
		echo "SHADOWSOCKS6_GFW"
		;;
	2)
		echo "SHADOWSOCKS6_CHN"
		;;
	3)
		echo "SHADOWSOCKS6_GAM"
		;;
	5)
		echo "SHADOWSOCKS6_GLO"
		;;
	6)
		echo "SHADOWSOCKS6_HOM"
		;;
	7)
		if [ "${ss_basic_mode}" = "7" ]; then
			echo "SHADOWSOCKS6_SHU"
		else
			get_action_chain6 "$(get_runtime_proxy_mode)"
		fi
		;;
	esac
}

get_action_chain6_block() {
	case "$1" in
	0)
		echo "RETURN"
		;;
	1)
		echo "SHADOWSOCKS6_BLOCK_GFW"
		;;
	2)
		echo "SHADOWSOCKS6_BLOCK_CHN"
		;;
	3)
		echo "SHADOWSOCKS6_BLOCK_GAM"
		;;
	5)
		echo "SHADOWSOCKS6_BLOCK_GLO"
		;;
	6)
		echo "SHADOWSOCKS6_BLOCK_HOM"
		;;
	7)
		if [ "${ss_basic_mode}" = "7" ]; then
			echo "SHADOWSOCKS6_BLOCK_SHU"
		else
			get_action_chain6_block "$(get_runtime_proxy_mode)"
		fi
		;;
	*)
		echo "SHADOWSOCKS6_BLOCK_CHN"
		;;
	esac
}

get_mode_name() {
	case "$1" in
	0)
		echo "不通过代理"
		;;
	1)
		echo "gfwlist模式"
		;;
	2)
		echo "大陆白名单模式"
		;;
	3)
		echo "游戏模式"
		;;
	5)
		echo "全局模式"
		;;
	6)
		echo "回国模式"
		;;
	7)
		echo "xray分流模式"
		;;
	esac
}

factor() {
	if [ -z "$1" -o -z "$2" ]; then
		echo ""
	else
		echo "$2 $1"
	fi
}

get_jump_mode() {
	case "$1" in
	0)
		echo "j"
		;;
	*)
		echo "g"
		;;
	esac
}

acl_proxy_supports_udp() {
	proxy_core_supports_udp || return 1
	return 0
}

note_acl_udp_unsupported_once() {
	if [ "${ACL_UDP_UNSUPPORTED_NOTICE}" != "1" ]; then
		echo_date "⚠️因当前节点协议不支持UDP代理，访问控制中的UDP代理开关将被忽略，并默认屏蔽对应规则的QUIC流量。"
		ACL_UDP_UNSUPPORTED_NOTICE="1"
	fi
}

note_acl_quic_forced_once() {
	if [ "${ACL_QUIC_FORCED_NOTICE}" != "1" ]; then
		echo_date "⚠️检测到访问控制存在“UDP代理关闭且未屏蔽QUIC”的组合，已自动按“屏蔽QUIC”处理。"
		ACL_QUIC_FORCED_NOTICE="1"
	fi
}

get_acl_udp_flag() {
	local acl="$1"
	local proxy_mode="$2"
	local udp_flag=""
	if ! acl_proxy_supports_udp; then
		if [ "${proxy_mode}" != "0" ]; then
			note_acl_udp_unsupported_once
		fi
		echo "0"
		return
	fi
	if [ "${proxy_mode}" == "3" ];then
		echo "1"
		return
	fi
	if [ -n "${acl}" ];then
		eval udp_flag=\$ss_acl_udp_${acl}
	else
		udp_flag="$(resolve_acl_default_udp_raw)"
	fi
	if [ -z "${udp_flag}" ];then
		if [ -n "${acl}" ];then
			if [ "${ss_basic_udpall}" == "1" ];then
				udp_flag="1"
			else
				udp_flag="0"
			fi
		else
			udp_flag="0"
		fi
	fi
	echo "${udp_flag}"
}

get_acl_quic_flag() {
	local acl="$1"
	local proxy_mode="$2"
	local udp_flag="$3"
	local quic_flag=""
	if [ -n "${acl}" ];then
		eval quic_flag=\$ss_acl_quic_${acl}
	else
		quic_flag="${ss_acl_default_quic}"
	fi
	if [ -z "${quic_flag}" ];then
		if [ -n "${acl}" ];then
			if [ -n "${ss_basic_block_quic}" ];then
				quic_flag="${ss_basic_block_quic}"
			else
				quic_flag="1"
			fi
		else
			quic_flag="1"
		fi
	fi
	if [ "${proxy_mode}" != "0" ]; then
		if ! acl_proxy_supports_udp; then
			note_acl_udp_unsupported_once
			quic_flag="1"
		elif [ "${udp_flag}" != "1" ] && [ "${quic_flag}" != "1" ]; then
			note_acl_quic_forced_once
			quic_flag="1"
		fi
	fi
	echo "${quic_flag}"
}

get_acl_source_rule4() {
	local acl="$1"
	local ipaddr=""
	local acl_mac=""
	local raw_match=""
	if type resolve_acl_rule_spec >/dev/null 2>&1; then
		resolve_acl_rule_spec "${acl}" || return 1
		[ -n "${ACL_SPEC_RULE4}" ] || return 1
		echo "${ACL_SPEC_RULE4}"
		return 0
	fi
	eval "ipaddr=\${ss_acl_ip_${acl}:-}"
	eval "raw_match=\${ss_acl_match_${acl}:-}"
	case "${raw_match}" in
	mac)
		acl_mac=$(resolve_acl_mac "${acl}")
		[ -n "${acl_mac}" ] || return 1
		echo "-m mac --mac-source ${acl_mac}"
		return 0
		;;
	ip)
		[ -n "${ipaddr}" ] && is_valid_acl_source "${ipaddr}" || return 1
		echo "-s ${ipaddr}"
		return 0
		;;
	ip_mac)
		[ -n "${ipaddr}" ] && ! acl_is_cidr_rule "${ipaddr}" && is_valid_acl_source "${ipaddr}" || return 1
		acl_mac=$(resolve_acl_mac "${acl}")
		[ -n "${acl_mac}" ] || return 1
		echo "-s ${ipaddr} -m mac --mac-source ${acl_mac}"
		return 0
		;;
	"")
		if acl_is_cidr_rule "${ipaddr}"; then
			if type is_valid_acl_source >/dev/null 2>&1; then
				is_valid_acl_source "${ipaddr}" || return 1
			fi
			echo "$(factor "${ipaddr}" "-s")"
			return 0
		fi
		acl_mac=$(resolve_acl_mac "${acl}")
		if [ -n "${acl_mac}" ]; then
			echo "-m mac --mac-source ${acl_mac}"
		else
			[ -n "${ipaddr}" ] || return 1
			if type is_valid_acl_source >/dev/null 2>&1; then
				is_valid_acl_source "${ipaddr}" || return 1
			fi
			echo "$(factor "${ipaddr}" "-s")"
		fi
		return 0
		;;
	*)
		return 1
		;;
	esac
}

get_acl_source_rule6() {
	local acl="$1"
	local ipaddr=""
	local acl_mac=""
	local raw_match=""
	if type resolve_acl_rule_spec >/dev/null 2>&1; then
		resolve_acl_rule_spec "${acl}" || return 1
		[ -n "${ACL_SPEC_RULE6}" ] || return 1
		echo "${ACL_SPEC_RULE6}"
		return 0
	fi
	eval "ipaddr=\${ss_acl_ip_${acl}:-}"
	eval "raw_match=\${ss_acl_match_${acl}:-}"
	case "${raw_match}" in
	ip|ip_mac)
		return 1
		;;
	mac)
		acl_mac=$(resolve_acl_mac "${acl}")
		[ -n "${acl_mac}" ] || return 1
		echo "-m mac --mac-source ${acl_mac}"
		return 0
		;;
	"")
		acl_is_cidr_rule "${ipaddr}" && return 1
		acl_mac=$(resolve_acl_mac "${acl}")
		[ -n "${acl_mac}" ] || return 1
		echo "-m mac --mac-source ${acl_mac}"
		return 0
		;;
	*)
		return 1
		;;
	esac
}

apply_acl_udp_rule() {
	local acl_desc="$1"
	local source_rule="$2"
	local ports="$3"
	local proxy_mode="$4"
	local udp_flag="$5"
	local quic_flag="$6"

	if [ "${proxy_mode}" != "0" ] && [ "${udp_flag}" = "1" ];then
		echo_date "UDP代理规则：【${acl_desc}】开启UDP代理，模式：$(get_mode_name ${proxy_mode})"
		if [ "${quic_flag}" = "1" ];then
			echo_date "UDP 443处理：【${acl_desc}】屏蔽QUIC流量，先直连放行至filter表进一步处理。"
			iptables -t mangle -A SHADOWSOCKS ${source_rule} -p udp --dport 443 -j RETURN || return 1
		else
			echo_date "UDP 443处理：【${acl_desc}】不屏蔽QUIC流量。"
		fi
		iptables -t mangle -A SHADOWSOCKS ${source_rule} -p udp $(factor ${ports} "-m multiport --dport") -$(get_jump_mode ${proxy_mode}) $(get_action_chain ${proxy_mode}) || return 1
	else
		if [ "${proxy_mode}" = "0" ];then
			echo_date "UDP代理规则：【${acl_desc}】不通过代理，UDP流量直连。"
		elif ! acl_proxy_supports_udp; then
			echo_date "UDP代理规则：【${acl_desc}】当前节点不支持UDP代理，已忽略UDP代理设置。"
		else
			echo_date "UDP代理规则：【${acl_desc}】关闭UDP代理。"
		fi
		iptables -t mangle -A SHADOWSOCKS ${source_rule} -p udp -j RETURN || return 1
	fi
}

apply_acl_quic_filter_rule() {
	local acl_desc="$1"
	local source_rule="$2"
	local proxy_mode="$3"
	local quic_flag="$4"

	if [ "${proxy_mode}" = "0" ];then
		echo_date "UDP 443过滤规则：【${acl_desc}】不通过代理，UDP 443直连。"
		append_if_not_exists filter -A SHADOWSOCKS ${source_rule} -p udp --dport 443 -j RETURN
	elif ! acl_proxy_supports_udp; then
		echo_date "UDP 443过滤规则：【${acl_desc}】因当前节点不支持UDP代理，默认屏蔽QUIC流量，按$(get_mode_name ${proxy_mode})处理海外UDP 443。"
		append_if_not_exists filter -A SHADOWSOCKS ${source_rule} -p udp --dport 443 -$(get_jump_mode ${proxy_mode}) $(get_action_chain ${proxy_mode})
	elif [ "${quic_flag}" = "1" ];then
		echo_date "UDP 443过滤规则：【${acl_desc}】屏蔽QUIC流量，按$(get_mode_name ${proxy_mode})处理海外UDP 443。"
		append_if_not_exists filter -A SHADOWSOCKS ${source_rule} -p udp --dport 443 -$(get_jump_mode ${proxy_mode}) $(get_action_chain ${proxy_mode})
	else
		echo_date "UDP 443过滤规则：【${acl_desc}】不屏蔽QUIC流量。"
		append_if_not_exists filter -A SHADOWSOCKS ${source_rule} -p udp --dport 443 -j RETURN
	fi
}

append_acl_desc_list() {
	local current="$1"
	local value="$2"
	if [ -z "${value}" ];then
		echo "${current}"
	elif [ -n "${current}" ];then
		echo "${current}、${value}"
	else
		echo "${value}"
	fi
}

resolve_ipv6_default_acl() {
	local acl_nu=$(get_acl_rule_indexes)
	local acl=""
	local ipaddr=""
	local acl_desc=""
	local raw_match=""
	local source_rule6=""

	IPV6_ACL_RULES=""
	IPV6_ACL_SKIP_CIDR=""
	IPV6_ACL_SKIP_IP_MODE=""
	IPV6_ACL_SKIP_IP_MAC=""
	IPV6_ACL_SKIP_NOMAC=""
	IPV6_ACL_TOTAL_COUNT="0"
	IPV6_ACL_ACTIVE_COUNT="0"

	if [ -n "${acl_nu}" ]; then
		IPV6_ACL_HAS_CUSTOM="1"
		IPV6_ACL_DEFAULT_MODE="$(resolve_acl_default_mode 1)"
		for acl in ${acl_nu}
		do
			eval "ipaddr=\${ss_acl_ip_${acl}:-}"
			eval "raw_match=\${ss_acl_match_${acl}:-}"
			acl_desc="${ipaddr}"
			if type resolve_acl_rule_spec >/dev/null 2>&1 && resolve_acl_rule_spec "${acl}"; then
				acl_desc="${ACL_SPEC_DESC:-${ipaddr}}"
			fi
			IPV6_ACL_TOTAL_COUNT=$((${IPV6_ACL_TOTAL_COUNT} + 1))
			if [ "${raw_match}" = "ip" ]; then
				IPV6_ACL_SKIP_IP_MODE=$(append_acl_desc_list "${IPV6_ACL_SKIP_IP_MODE}" "${acl_desc}")
				continue
			fi
			if [ "${raw_match}" = "ip_mac" ]; then
				IPV6_ACL_SKIP_IP_MAC=$(append_acl_desc_list "${IPV6_ACL_SKIP_IP_MAC}" "${acl_desc}")
				continue
			fi
			if [ -z "${raw_match}" ] && acl_is_cidr_rule "${ipaddr}"; then
				IPV6_ACL_SKIP_CIDR=$(append_acl_desc_list "${IPV6_ACL_SKIP_CIDR}" "${acl_desc}")
				continue
			fi
			source_rule6=$(get_acl_source_rule6 ${acl})
			if [ -n "${source_rule6}" ];then
				IPV6_ACL_RULES="${IPV6_ACL_RULES} ${acl}"
				IPV6_ACL_ACTIVE_COUNT=$((${IPV6_ACL_ACTIVE_COUNT} + 1))
			else
				IPV6_ACL_SKIP_NOMAC=$(append_acl_desc_list "${IPV6_ACL_SKIP_NOMAC}" "${acl_desc}")
			fi
		done
		if [ "${IPV6_ACL_ACTIVE_COUNT}" -gt "0" ];then
			IPV6_ACL_DEFAULT_LABEL="剩余IPv6主机"
		else
			IPV6_ACL_DEFAULT_LABEL="全部IPv6主机"
		fi
	else
		IPV6_ACL_DEFAULT_LABEL="全部IPv6主机"
		IPV6_ACL_HAS_CUSTOM="0"
		IPV6_ACL_DEFAULT_MODE="$(resolve_acl_default_mode 0)"
	fi
	IPV6_ACL_DEFAULT_PORTS="$(resolve_acl_ports "$(resolve_acl_default_ports_raw)" "${IPV6_ACL_DEFAULT_MODE}")"
}

apply_acl_udp_rule6() {
	local acl_desc="$1"
	local source_rule="$2"
	local ports="$3"
	local proxy_mode="$4"
	local udp_flag="$5"
	local quic_flag="$6"

	if [ "${proxy_mode}" != "0" ] && [ "${udp_flag}" = "1" ];then
		echo_date "IPv6 UDP代理规则：【${acl_desc}】开启UDP代理，模式：$(get_mode_name ${proxy_mode})"
		if [ "${quic_flag}" = "1" ];then
			echo_date "IPv6 UDP 443处理：【${acl_desc}】屏蔽QUIC流量，先直连放行至filter表进一步处理。"
			append_if_not_exists6 mangle -A SHADOWSOCKS6 ${source_rule} -p udp --dport 443 -j RETURN || return 1
		else
			echo_date "IPv6 UDP 443处理：【${acl_desc}】不屏蔽QUIC流量。"
		fi
		append_if_not_exists6 mangle -A SHADOWSOCKS6 ${source_rule} -p udp $(factor ${ports} "-m multiport --dport") -$(get_jump_mode ${proxy_mode}) $(get_action_chain6 ${proxy_mode}) || return 1
	else
		if [ "${proxy_mode}" = "0" ];then
			echo_date "IPv6 UDP代理规则：【${acl_desc}】不通过代理，UDP流量直连。"
		elif ! acl_proxy_supports_udp; then
			echo_date "IPv6 UDP代理规则：【${acl_desc}】当前节点不支持UDP代理，已忽略UDP代理设置。"
		else
			echo_date "IPv6 UDP代理规则：【${acl_desc}】关闭UDP代理。"
		fi
		append_if_not_exists6 mangle -A SHADOWSOCKS6 ${source_rule} -p udp -j RETURN || return 1
	fi
}

apply_acl_quic_filter_rule6() {
	local acl_desc="$1"
	local source_rule="$2"
	local proxy_mode="$3"
	local quic_flag="$4"

	if [ "${proxy_mode}" = "0" ];then
		echo_date "IPv6 UDP 443过滤规则：【${acl_desc}】不通过代理，UDP 443直连。"
		append_if_not_exists6 filter -A SHADOWSOCKS6 ${source_rule} -p udp --dport 443 -j RETURN || return 1
	elif ! acl_proxy_supports_udp; then
		echo_date "IPv6 UDP 443过滤规则：【${acl_desc}】因当前节点不支持UDP代理，默认屏蔽QUIC流量，按$(get_mode_name ${proxy_mode})处理海外UDP 443。"
		append_if_not_exists6 filter -A SHADOWSOCKS6 ${source_rule} -p udp --dport 443 -$(get_jump_mode ${proxy_mode}) $(get_action_chain6 ${proxy_mode}) || return 1
	elif [ "${quic_flag}" = "1" ];then
		echo_date "IPv6 UDP 443过滤规则：【${acl_desc}】屏蔽QUIC流量，按$(get_mode_name ${proxy_mode})处理海外UDP 443。"
		append_if_not_exists6 filter -A SHADOWSOCKS6 ${source_rule} -p udp --dport 443 -$(get_jump_mode ${proxy_mode}) $(get_action_chain6 ${proxy_mode}) || return 1
	else
		echo_date "IPv6 UDP 443过滤规则：【${acl_desc}】不屏蔽QUIC流量。"
		append_if_not_exists6 filter -A SHADOWSOCKS6 ${source_rule} -p udp --dport 443 -j RETURN || return 1
	fi
}

apply_quic_block() {
	# lan access control
	local default_mode=""
	acl_nu=$(get_acl_rule_indexes)
	if [ -n "$acl_nu" ]; then
		# 先设定访问控制内的主机
		for acl in $acl_nu; do
			eval "ipaddr=\${ss_acl_ip_${acl}:-}"
			source_rule=""
			acl_desc="${ipaddr}"
			if type resolve_acl_rule_spec >/dev/null 2>&1; then
				resolve_acl_rule_spec "${acl}" || continue
				source_rule="${ACL_SPEC_RULE4}"
				acl_desc="${ACL_SPEC_DESC:-${ipaddr}}"
			else
				source_rule=$(get_acl_source_rule4 ${acl}) || continue
			fi
			[ -n "${source_rule}" ] || continue
			proxy_mode=$(eval echo \$ss_acl_mode_$acl)
			udp_flag=$(get_acl_udp_flag ${acl} ${proxy_mode})
			quic_flag=$(get_acl_quic_flag ${acl} ${proxy_mode} "${udp_flag}")
			apply_acl_quic_filter_rule "${acl_desc}" "${source_rule}" "${proxy_mode}" "${quic_flag}" || return 1
		done
		default_mode="$(resolve_acl_default_mode 1)"
		udp_flag=$(get_acl_udp_flag "" "${default_mode}")
		quic_flag=$(get_acl_quic_flag "" "${default_mode}" "${udp_flag}")
		apply_acl_quic_filter_rule "剩余主机" "" "${default_mode}" "${quic_flag}" || return 1
	else
		default_mode="$(resolve_acl_default_mode 0)"
		udp_flag=$(get_acl_udp_flag "" "${default_mode}")
		quic_flag=$(get_acl_quic_flag "" "${default_mode}" "${udp_flag}")
		apply_acl_quic_filter_rule "全部主机" "" "${default_mode}" "${quic_flag}" || return 1
	fi
}

get_webrtc_block_ports_mode() {
	case "${ss_basic_block_webrtc_ports}" in
	all)
		echo "all"
		;;
	*)
		echo "common"
		;;
	esac
}

get_webrtc_block_action() {
	case "${ss_basic_block_webrtc_action}" in
	proxy)
		echo "proxy"
		;;
	*)
		echo "reject"
		;;
	esac
}

apply_webrtc_block4() {
	[ "${ss_basic_block_webrtc}" = "1" ] || return 0
	local ports_mode="$(get_webrtc_block_ports_mode)"
	local action="$(get_webrtc_block_action)"
	local common_ports="3478:3481,5349,19302:19309"

	if [ "${action}" = "proxy" ]; then
		if proxy_core_supports_udp && [ "${mangle}" = "1" ]; then
			ensure_chain mangle SHADOWSOCKS_WEBRTC || return 1
			iptables -t mangle -F SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_WEBRTC -p udp -m set --match-set ignlist dst -j RETURN || return 1
			if [ "${ports_mode}" = "all" ]; then
				echo_date "WebRTC防泄漏（IPv4）：通过节点转发所有出站UDP端口（保留DNS/DHCP/NTP）。"
				append_if_not_exists mangle -A SHADOWSOCKS_WEBRTC -p udp -m multiport --dport 53,67:68,123 -j RETURN || return 1
				append_if_not_exists mangle -A SHADOWSOCKS_WEBRTC -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
			else
				echo_date "WebRTC防泄漏（IPv4）：通过节点转发常见STUN/TURN UDP端口（${common_ports}）。"
				append_if_not_exists mangle -A SHADOWSOCKS_WEBRTC -p udp -m multiport --dport "${common_ports}" -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
			fi
			if ! iptables -t mangle -C PREROUTING -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1; then
				iptables -t mangle -I PREROUTING 1 -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
			fi
			return 0
		else
			echo_date "⚠️WebRTC防泄漏（IPv4）：当前代理核心不支持UDP或未启用TPROXY，已自动回退为直接拦截（reject）。"
		fi
	fi

	ensure_chain filter SHADOWSOCKS_WEBRTC || return 1
	iptables -t filter -F SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
	append_if_not_exists filter -A SHADOWSOCKS_WEBRTC -p udp -m set --match-set ignlist dst -j RETURN || return 1
	if [ "${ports_mode}" = "all" ]; then
		echo_date "WebRTC防泄漏（IPv4）：拦截所有出站直连UDP端口（保留DNS/DHCP/NTP）。"
		append_if_not_exists filter -A SHADOWSOCKS_WEBRTC -p udp -m multiport --dport 53,67:68,123 -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_WEBRTC -p udp -j REJECT --reject-with icmp-port-unreachable || return 1
	else
		echo_date "WebRTC防泄漏（IPv4）：拦截常见STUN/TURN UDP端口（${common_ports}）。"
		append_if_not_exists filter -A SHADOWSOCKS_WEBRTC -p udp -m multiport --dport "${common_ports}" -j REJECT --reject-with icmp-port-unreachable || return 1
	fi
	if ! iptables -t filter -C FORWARD -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1; then
		iptables -t filter -I FORWARD 1 -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
	fi
	return 0
}

install_webrtc_proxy6() {
	local ports_mode="$(get_webrtc_block_ports_mode)"
	local tproxy_port6="$(get_tproxy_port6)"
	local common_ports="3478:3481,5349,19302:19309"

	ensure_chain6 mangle SHADOWSOCKS6_WEBRTC || return 1
	ip6tables -t mangle -F SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || return 1
	append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -m set --match-set ignlist6 dst -j RETURN || return 1
	append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -d fc00::/7 -j RETURN || return 1
	append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -d ff00::/8 -j RETURN || return 1
	if [ "${ports_mode}" = "all" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -m multiport --dport 53,123,546:547 -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -j TPROXY --on-port "${tproxy_port6}" --tproxy-mark 0x07 || return 1
	else
		append_if_not_exists6 mangle -A SHADOWSOCKS6_WEBRTC -p udp -m multiport --dport "${common_ports}" -j TPROXY --on-port "${tproxy_port6}" --tproxy-mark 0x07 || return 1
	fi
	if ! ip6tables -t mangle -C PREROUTING -i br+ -p udp -j SHADOWSOCKS6_WEBRTC >/dev/null 2>&1; then
		ip6tables -t mangle -I PREROUTING 1 -i br+ -p udp -j SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || return 1
	fi
	echo_date "WebRTC防泄漏（IPv6）：已启用节点转发（端口范围：${ports_mode}）。"
	return 0
}

apply_webrtc_block6() {
	[ "${ss_basic_block_webrtc}" = "1" ] || return 0
	[ "${ss_basic_block_webrtc_ipv6}" = "1" ] || return 0
	local ports_mode="$(get_webrtc_block_ports_mode)"
	local action="$(get_webrtc_block_action)"
	local common_ports="3478:3481,5349,19302:19309"

	if [ "${action}" = "proxy" ]; then
		if { type ipv6_proxy_uses_tproxy >/dev/null 2>&1 && ipv6_proxy_uses_tproxy || { ! type ipv6_proxy_uses_tproxy >/dev/null 2>&1 && ipv6_proxy_enabled; }; } && proxy_core_supports_udp && [ "${mangle}" = "1" ] && ip6tables -t mangle -L PREROUTING >/dev/null 2>&1; then
			if install_webrtc_proxy6; then
				return 0
			fi
			# Remove any partially installed proxy chain before falling back to REJECT.
			ip6tables -t mangle -D PREROUTING -i br+ -p udp -j SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || true
			ip6tables -t mangle -F SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || true
			ip6tables -t mangle -X SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || true
			echo_date "⚠️WebRTC防泄漏（IPv6）：写入ip6tables mangle转发规则失败，回退为直接拦截（reject）。"
		else
			echo_date "⚠️WebRTC防泄漏（IPv6）：未开启IPv6代理或当前核心不支持UDP，IPv6已自动回退为直接拦截（reject）。"
		fi
	fi

	if ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
		echo_date "⚠️当前系统不支持ip6tables filter表，跳过IPv6 WebRTC防泄漏规则。"
		return 0
	fi
	if ! ensure_chain6 filter SHADOWSOCKS6_WEBRTC; then
		echo_date "⚠️创建ip6tables SHADOWSOCKS6_WEBRTC链失败，跳过IPv6 WebRTC防泄漏规则。"
		return 0
	fi
	ip6tables -t filter -F SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || true
	if ! append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -m set --match-set ignlist6 dst -j RETURN; then
		echo_date "⚠️写入IPv6 WebRTC防泄漏规则失败，已跳过。"
		return 0
	fi
	append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -d fc00::/7 -j RETURN || true
	append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -d ff00::/8 -j RETURN || true
	if [ "${ports_mode}" = "all" ]; then
		echo_date "WebRTC防泄漏（IPv6）：拦截所有出站直连UDP端口（保留DNS/DHCPv6/NTP）。"
		append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -m multiport --dport 53,123,546:547 -j RETURN || return 0
		append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -j REJECT --reject-with icmp6-port-unreachable || return 0
	else
		echo_date "WebRTC防泄漏（IPv6）：拦截常见STUN/TURN UDP端口（${common_ports}）。"
		append_if_not_exists6 filter -A SHADOWSOCKS6_WEBRTC -p udp -m multiport --dport "${common_ports}" -j REJECT --reject-with icmp6-port-unreachable || return 0
	fi
	if ! ip6tables -t filter -C FORWARD -i br+ -p udp -j SHADOWSOCKS6_WEBRTC >/dev/null 2>&1; then
		ip6tables -t filter -I FORWARD 1 -i br+ -p udp -j SHADOWSOCKS6_WEBRTC >/dev/null 2>&1 || true
	fi
	return 0
}

lan_access_control() {
	# lan access control
	local default_mode=""
	local default_ports=""
	local raw_acl_nu=""
	local raw_acl=""
	local raw_match=""
	if type resolve_acl_rule_spec >/dev/null 2>&1; then
		raw_acl_nu=$(dbus list ss_acl_mode_ 2>/dev/null | cut -d "=" -f 1 | cut -d "_" -f 4 | grep -E '^[0-9]+$' | sort -n | uniq)
		for raw_acl in ${raw_acl_nu}; do
			if ! resolve_acl_rule_spec "${raw_acl}"; then
				echo_date "⚠️跳过无效ACL规则 #${raw_acl}（原因：${ACL_SPEC_REASON:-invalid}），保留原配置不编译为全客户端规则。"
			fi
		done
	fi
	acl_nu=$(get_acl_rule_indexes)
	if [ -n "$acl_nu" ]; then
		acl_default_label="剩余主机"
		for acl in $acl_nu; do
			eval "ipaddr=\${ss_acl_ip_${acl}:-}"
			eval "raw_match=\${ss_acl_match_${acl}:-}"
			source_rule=""
			ipaddr_hex=""
			acl_desc="${ipaddr}"
			acl_match_label="legacy"
			if type resolve_acl_rule_spec >/dev/null 2>&1; then
				if ! resolve_acl_rule_spec "${acl}"; then
					echo_date "⚠️跳过无效ACL规则 #${acl}（原因：${ACL_SPEC_REASON:-invalid}），保留原配置不编译为全客户端规则。"
					continue
				fi
				source_rule="${ACL_SPEC_RULE4}"
				ipaddr_hex="${ACL_SPEC_EXT_MARK}"
				acl_desc="${ACL_SPEC_DESC:-${ipaddr}}"
				acl_match_label="${ACL_SPEC_MATCH:-legacy}"
			else
				source_rule=$(get_acl_source_rule4 ${acl}) || continue
				if [ -n "${ipaddr}" ] && { [ -z "${raw_match}" ] || [ "${raw_match}" = "ip" ]; }; then
					ipaddr_hex=$(get_acl_ip_mark "${ipaddr}")
				fi
			fi
			[ -n "${source_rule}" ] || continue
			proxy_mode=$(eval echo \$ss_acl_mode_$acl)
			ports=$(resolve_acl_ports "$(eval echo \$ss_acl_port_$acl)" "${proxy_mode}")
			eval "proxy_name=\${ss_acl_name_${acl}:-}"
			udp_flag=$(get_acl_udp_flag ${acl} ${proxy_mode})
			quic_flag=$(get_acl_quic_flag ${acl} ${proxy_mode} "${udp_flag}")
			if [ "$ports" = "all" ]; then
				ports=""
				echo_date "加载ACL规则：【${acl_desc}】【全部端口】模式为：$(get_mode_name $proxy_mode)"
			else
				echo_date "加载ACL规则：【${acl_desc}】【${ports}】模式为：$(get_mode_name $proxy_mode)"
			fi
			# 1 acl in SHADOWSOCKS for nat
			iptables -t nat -A SHADOWSOCKS ${source_rule} -p tcp $(factor $ports "-m multiport --dport") -$(get_jump_mode $proxy_mode) $(get_action_chain $proxy_mode) || return 1
			
			# 2 acl in OUTPUT（used by koolproxy）
			if [ -n "${ipaddr_hex}" ]; then
				iptables -t nat -A SHADOWSOCKS_EXT -p tcp $(factor $ports "-m multiport --dport") -m mark --mark "$ipaddr_hex" -$(get_jump_mode $proxy_mode) $(get_action_chain $proxy_mode) || return 1
			else
				echo_date "ACL提示：【${acl_desc}】（匹配方式：${acl_match_label}）无法在SHADOWSOCKS_EXT中按单IP mark精确表达，已跳过EXT映射以避免扩大匹配范围。"
			fi
			
			# 3 acl in SHADOWSOCKS for mangle
			apply_acl_udp_rule "${acl_desc}" "${source_rule}" "${ports}" "${proxy_mode}" "${udp_flag}" "${quic_flag}" || return 1
		done

		default_mode="$(resolve_acl_default_mode 1)"
		default_ports="$(resolve_acl_ports "$(resolve_acl_default_ports_raw)" "${default_mode}")"
		if [ "${default_ports}" = "all" ]; then
			default_ports=""
			echo_date "加载ACL规则：【${acl_default_label}】【全部端口】模式为：$(get_mode_name ${default_mode})"
		else
			echo_date "加载ACL规则：【${acl_default_label}】【${default_ports}】模式为：$(get_mode_name ${default_mode})"
		fi
	else
		acl_default_label="全部主机"
		default_mode="$(resolve_acl_default_mode 0)"
		default_ports="$(resolve_acl_ports "$(resolve_acl_default_ports_raw)" "${default_mode}")"
		if [ "${default_ports}" = "all" ]; then
			default_ports=""
			echo_date "加载ACL规则：【${acl_default_label}】【全部端口】模式为：$(get_mode_name ${default_mode})"
		else
			echo_date "加载ACL规则：【${acl_default_label}】【${default_ports}】模式为：$(get_mode_name ${default_mode})"
		fi
	fi
	dbus remove ss_acl_ip
	dbus remove ss_acl_mac
	dbus remove ss_acl_name
	dbus remove ss_acl_mode
	dbus remove ss_acl_port
	dbus remove ss_acl_udp
	dbus remove ss_acl_quic
	dbus remove ss_acl_match
	return 0
}

cleanup_dns_hijack_bridge() {
	local type="${1:-4}"
	local vlan_index="$2"
	local iptab="iptables"
	local chain_prefix="SHADOWSOCKS_DNS"
	local mangle_chain="SHADOWSOCKS"
	if [ "${type}" = "6" ]; then
		iptab="ip6tables"
		chain_prefix="SHADOWSOCKS6_DNS"
		mangle_chain="SHADOWSOCKS6"
	fi
	[ -n "${vlan_index}" ] || return 0
	while "${iptab}" -t nat -C PREROUTING -i "br${vlan_index}" -p udp -m udp --dport 53 -j "${chain_prefix}_${vlan_index}" >/dev/null 2>&1; do
		"${iptab}" -t nat -D PREROUTING -i "br${vlan_index}" -p udp -m udp --dport 53 -j "${chain_prefix}_${vlan_index}" >/dev/null 2>&1 || break
	done
	"${iptab}" -t nat -F "${chain_prefix}_${vlan_index}" >/dev/null 2>&1 || true
	"${iptab}" -t nat -X "${chain_prefix}_${vlan_index}" >/dev/null 2>&1 || true
	while "${iptab}" -t mangle -C "${mangle_chain}" -i "br${vlan_index}" -p udp -m udp --dport 53 -j RETURN >/dev/null 2>&1; do
		"${iptab}" -t mangle -D "${mangle_chain}" -i "br${vlan_index}" -p udp -m udp --dport 53 -j RETURN >/dev/null 2>&1 || break
	done
}

dns_hijack_control() {
	local type="${1:-4}"
	local inset_nu="${2:-1}"
	local iptab="iptables"
	local chain_prefix="SHADOWSOCKS_DNS"
	local mangle_chain="SHADOWSOCKS"
	local ensure_fn="ensure_chain"
	local vlan_indexes="${VLAN_INDEXS:-}"
	local vlan_index="" dest_ipaddr="" acl_nu="" acl="" proxy_mode="" source_rule=""
	local failed="0"

	if [ "${type}" = "6" ]; then
		iptab="ip6tables"
		chain_prefix="SHADOWSOCKS6_DNS"
		mangle_chain="SHADOWSOCKS6"
		ensure_fn="ensure_chain6"
	fi

	[ "${ss_basic_dns_hijack}" = "1" ] || return 0
	if [ -z "${vlan_indexes}" ]; then
		vlan_indexes="$(ifconfig 2>/dev/null | grep -E "^br" | awk '{print $1}' | sed 's/^br//g')"
	fi

	for vlan_index in ${vlan_indexes}
	do
		[ -n "${vlan_index}" ] || continue
		if [ "${type}" = "4" ]; then
			dest_ipaddr="$(ifconfig "br${vlan_index}" 2>/dev/null | grep "inet addr" | awk '{print $2}' | awk -F ":" '{print $2}' | head -n1)"
			if [ -z "${dest_ipaddr}" ]; then
				echo_date "IPv4 DNS劫持：未获取到br${vlan_index}的IPv4地址，跳过该接口。"
				continue
			fi
		else
			dest_ipaddr="$(ip -6 addr show dev "br${vlan_index}" scope global 2>/dev/null | awk '/inet6/ {print $2}' | head -n1 | awk -F "/" '{print $1}')"
			if [ -z "${dest_ipaddr}" ]; then
				echo_date "IPv6 DNS劫持：未获取到br${vlan_index}的IPv6地址，跳过该接口。"
				continue
			fi
		fi

		failed="0"
		if ! "${ensure_fn}" nat "${chain_prefix}_${vlan_index}" || ! "${iptab}" -t nat -F "${chain_prefix}_${vlan_index}" >/dev/null 2>&1; then
			failed="1"
		fi

		if [ "${failed}" = "0" ]; then
			# 与透明代理链使用相同的 ACL 顺序。先命中的代理主机不能被后面的直连网段豁免。
			if [ "${type}" = "4" ]; then
				set -- -j DNAT --to "${dest_ipaddr}:53"
			else
				set -- -j DNAT --to-destination "[${dest_ipaddr}]:53"
			fi
			acl_nu="$(get_acl_rule_indexes)" || failed="1"
			for acl in ${acl_nu}; do
				proxy_mode="$(eval echo \$ss_acl_mode_${acl})"
				if [ "${type}" = "4" ]; then
					source_rule="$(get_acl_source_rule4 "${acl}")" || { failed="1"; break; }
					[ -n "${source_rule}" ] || { failed="1"; break; }
				else
					source_rule="$(get_acl_source_rule6 "${acl}")" || source_rule=""
				fi
				# IPv6 与 resolve_ipv6_default_acl 一致，跳过 CIDR 和无 MAC 的设备。
				[ -n "${source_rule}" ] || continue
				if [ "${proxy_mode}" = "0" ]; then
					"${iptab}" -t nat -A "${chain_prefix}_${vlan_index}" ${source_rule} -p udp -j RETURN || { failed="1"; break; }
				else
					"${iptab}" -t nat -A "${chain_prefix}_${vlan_index}" ${source_rule} -p udp "$@" || { failed="1"; break; }
				fi
			done
			if [ "${failed}" = "0" ]; then
				"${iptab}" -t nat -A "${chain_prefix}_${vlan_index}" -p udp "$@" || failed="1"
			fi
		fi

		if [ "${failed}" = "0" ]; then
			if ! "${iptab}" -t nat -C PREROUTING -i "br${vlan_index}" -p udp -m udp --dport 53 -j "${chain_prefix}_${vlan_index}" >/dev/null 2>&1; then
				"${iptab}" -t nat -I PREROUTING "${inset_nu}" -i "br${vlan_index}" -p udp -m udp --dport 53 -j "${chain_prefix}_${vlan_index}" || failed="1"
			fi
		fi

		if [ "${failed}" = "0" ] && [ "${mangle}" = "1" ]; then
			if ! "${iptab}" -t mangle -C "${mangle_chain}" -i "br${vlan_index}" -p udp -m udp --dport 53 -j RETURN >/dev/null 2>&1; then
				"${iptab}" -t mangle -I "${mangle_chain}" 1 -i "br${vlan_index}" -p udp -m udp --dport 53 -j RETURN || failed="1"
			fi
		fi

		if [ "${failed}" != "0" ]; then
			cleanup_dns_hijack_bridge "${type}" "${vlan_index}"
			echo_date "⚠️ IPv${type} DNS劫持在 br${vlan_index} 上配置失败，已清理半套规则避免仅绕过代理。"
			return 1
		fi

		inset_nu=$((inset_nu + 1))
	done
	return 0
}

flush_iptables() {
	# use different xtables libdir
	local restore_v4="/tmp/fss_iptables_flush.$$"
	local restore_v6="/tmp/fss_ip6tables_flush.$$"
	local need_v4="0"
	local need_v6="0"
	local restore_v4_ok="0"
	local restore_v6_ok="0"
	if [ -d "/tmp/.xt" ];then
		export XTABLES_LIBDIR=/tmp/.xt
	fi

	# AnyTLS 与 merlin-box 同时运行时，先移除上一次启动留下的 TCP 旁路规则。
	remove_anytls_merlinbox_compat

	: > "${restore_v4}" || true
	: > "${restore_v6}" || true
	flush_iptables_restore_append iptables nat "SHADOWSOCKS|3333" "清除iptables nat规则..." "${restore_v4}" && need_v4="1"
	flush_iptables_restore_append iptables mangle "SHADOWSOCKS|3333|0x7" "清除iptables mangle规则..." "${restore_v4}" && need_v4="1"
	flush_iptables_restore_append iptables filter "SHADOWSOCKS" "清除iptables filter规则..." "${restore_v4}" && need_v4="1"
	flush_iptables_restore_append ip6tables nat "SHADOWSOCKS6|3333|3334" "清除ip6tables nat规则..." "${restore_v6}" && need_v6="1"
	flush_iptables_restore_append ip6tables mangle "SHADOWSOCKS6|3333|3334|0x7" "清除ip6tables mangle规则..." "${restore_v6}" && need_v6="1"
	flush_iptables_restore_append ip6tables filter "SHADOWSOCKS6" "清除ip6tables filter规则..." "${restore_v6}" && need_v6="1"
	if [ "${need_v4}" = "1" ] && iptables-restore -n < "${restore_v4}" >/dev/null 2>&1; then
		restore_v4_ok="1"
	fi
	if [ "${need_v6}" = "1" ] && ip6tables-restore -n < "${restore_v6}" >/dev/null 2>&1; then
		restore_v6_ok="1"
	fi
	rm -f "${restore_v4}" "${restore_v6}" >/dev/null 2>&1
	if [ "${need_v4}" = "1" ] && [ "${restore_v4_ok}" != "1" ]; then
		flush_iptables_legacy_table iptables nat "SHADOWSOCKS|3333" "清除iptables nat规则..."
		flush_iptables_legacy_table iptables mangle "SHADOWSOCKS|3333|0x7" "清除iptables mangle规则..."
		flush_iptables_legacy_table iptables filter "SHADOWSOCKS" "清除iptables filter规则..."
	fi
	if [ "${need_v6}" = "1" ] && [ "${restore_v6_ok}" != "1" ]; then
		flush_iptables_legacy_table ip6tables nat "SHADOWSOCKS6|3333|3334" "清除ip6tables nat规则..."
		flush_iptables_legacy_table ip6tables mangle "SHADOWSOCKS6|3333|3334|0x7" "清除ip6tables mangle规则..."
		flush_iptables_legacy_table ip6tables filter "SHADOWSOCKS6" "清除ip6tables filter规则..."
	fi

	local ip6_rule_exist=$(ip -6 rule show 2>/dev/null | grep "lookup 310" | grep -c 310)
	if [ -n "${ip6_rule_exist}" ]; then
		until [ "${ip6_rule_exist}" == "0" ]; do
			IP6_ARG=$(ip -6 rule show 2>/dev/null | grep "lookup 310" | head -n 1 | cut -d " " -f3,4,5,6)
			ip -6 rule del $IP6_ARG >/dev/null 2>&1
			ip6_rule_exist=$(expr $ip6_rule_exist - 1)
		done
	fi
	ip -6 route del local ::/0 dev lo table 310 >/dev/null 2>&1
}

stop_dns_process() {
	killall fss-dns-filter >/dev/null 2>&1 || true
	local CHNG_PID=$(pidof chinadns-ng)
	if [ -n "${CHNG_PID}" ];then
		echo_date "关闭chinadns-ng进程..."
		if [ -d "/koolshare/perp/chinadns-ng" ];then
			perpctl d chinadns-ng >/dev/null 2>&1
			rm -rf /koolshare/perp/chinadns-ng >/dev/null 2>&1
		fi
		killall chinadns-ng >/dev/null 2>&1
		kill -9 ${CHNG_PID} >/dev/null 2>&1
	fi

	local smartdns_process=$(pidof smartdns)
	if [ -n "$smartdns_process" ]; then
		echo_date "关闭smartdns进程..."
		killall smartdns >/dev/null 2>&1
	fi

}

flush_ip6tables() {
	if [ -d "/tmp/.xt" ];then
		export XTABLES_LIBDIR=/tmp/.xt
	fi
	remove_anytls_merlinbox_compat_one ip6tables MERLINKBOX_PROXY_V6 FSS_ANYTLS_MB6

	local restore_v6="/tmp/fancyss_flush_ip6tables_$$.restore"
	local has_v6=0
	rm -f "${restore_v6}" >/dev/null 2>&1 || true

	flush_iptables_restore_append ip6tables nat "SHADOWSOCKS6|3333|3334" "清除ip6tables nat规则..." "${restore_v6}" && has_v6=1
	flush_iptables_restore_append ip6tables mangle "SHADOWSOCKS6|3333|3334|0x7" "清除ip6tables mangle规则..." "${restore_v6}" && has_v6=1
	flush_iptables_restore_append ip6tables filter "SHADOWSOCKS6" "清除ip6tables filter规则..." "${restore_v6}" && has_v6=1

	if [ "${has_v6}" = "1" ] && ! ip6tables-restore -n < "${restore_v6}" >/dev/null 2>&1; then
		echo_date "⚠️ip6tables-restore 批量清理失败，回退逐条清理..."
		flush_iptables_legacy_table ip6tables nat "SHADOWSOCKS6|3333|3334" "回退清除ip6tables nat规则..."
		flush_iptables_legacy_table ip6tables mangle "SHADOWSOCKS6|3333|3334|0x7" "回退清除ip6tables mangle规则..."
		flush_iptables_legacy_table ip6tables filter "SHADOWSOCKS6" "回退清除ip6tables filter规则..."
	fi
	rm -f "${restore_v6}" >/dev/null 2>&1 || true

	local ip6_rule_exist=$(ip -6 rule show 2>/dev/null | grep "lookup 310" | grep -c 310)
	if [ -n "${ip6_rule_exist}" ]; then
		until [ "${ip6_rule_exist}" = "0" ]; do
			IP6_ARG=$(ip -6 rule show 2>/dev/null | grep "lookup 310" | head -n 1 | cut -d " " -f3,4,5,6)
			ip -6 rule del $IP6_ARG >/dev/null 2>&1
			ip6_rule_exist=$(expr $ip6_rule_exist - 1)
		done
	fi
	ip -6 route del local ::/0 dev lo table 310 >/dev/null 2>&1
}

disable_ipv6_proxy_runtime() {
	ss_basic_proxy_ipv6="0"
	ss_basic_chng_ipv6_drop_proxy="1"
	dbus set ss_basic_proxy_ipv6="0"
	dbus set ss_basic_chng_ipv6_drop_proxy="1"
}

fallback_ipv6_proxy_to_ipv4() {
	echo_date "⚠️检测到IPv6透明代理规则写入失败，临时回退为IPv6防泄漏保护模式（保留持久开关）..."
	flush_ip6tables
	if type _start_ipv6_reject_iptables >/dev/null 2>&1; then
		if ! _start_ipv6_reject_iptables; then
			echo_date "错误：IPv6 防泄漏拦截规则安装失败，中止启动以防止 IPv6 泄漏。"
			return 1
		fi
	fi
	if [ -z "${FSS_IPV6_WANT_MODE:-}" ]; then
		if type ipv6_proxy_runtime_mode >/dev/null 2>&1; then
			FSS_IPV6_WANT_MODE="$(ipv6_proxy_runtime_mode 2>/dev/null)"
		else
			FSS_IPV6_WANT_MODE="tproxy"
		fi
	fi
	FSS_IPV6_RUNTIME_MODE="reject_fw"
	FSS_IPV6_WAIT_STATE="waiting"
	FSS_IPV6_WAIT_REASON="rule_install_failed"
	# 仅在当前进程内存生效，严禁改写持久化 dbus ss_basic_proxy_ipv6 / ss_basic_chng_ipv6_drop_proxy
	ss_basic_proxy_ipv6="0"
	ss_basic_chng_ipv6_drop_proxy="1"
	echo_date "↪ 已保留前端【IPv6代理】持久开关，本次运行临时开启代理域名IPv6过滤与防泄漏拦截。"
	stop_dns_process
	start_dns_x || close_in_five flag
	echo_date "✅ 已临时回退至IPv4代理+IPv6防泄漏模式，IPv4透明代理规则继续生效。"
}

fss_fw_batch_restore_enabled() {
	[ "${ss_basic_fw_batch_restore:-0}" = "1" ]
}

fss_fw_batch_mktemp_dir() {
	local out=""
	local attempt=0
	if type fss_mktemp_dir >/dev/null 2>&1; then
		out="$(fss_mktemp_dir fss_fw_batch 2>/dev/null)" || out=""
	fi
	if [ -z "${out}" ] && type mktemp >/dev/null 2>&1; then
		out="$(mktemp -d /tmp/fss_fw_batch.XXXXXX 2>/dev/null)" || out=""
	fi
	if [ -z "${out}" ]; then
		while [ "${attempt}" -lt 32 ]; do
			out="/tmp/fss_fw_batch.$$.${attempt}"
			if (umask 077 && mkdir "${out}" 2>/dev/null); then
				break
			fi
			out=""
			attempt=$((attempt + 1))
		done
	fi
	[ -n "${out}" ] && [ -d "${out}" ] || return 1
	printf '%s\n' "${out}"
}

fss_fw_batch_capabilities_ready() {
	type iptables-restore >/dev/null 2>&1 || return 1
	if ! iptables-restore --help 2>&1 | grep -Eq -- '--noflush|\[?-n'; then
		return 1
	fi
	local need_v6="0"
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1 && { ipv6_proxy_uses_tproxy || ipv6_proxy_uses_reject_fw; }; then
		need_v6="1"
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
		need_v6="1"
	fi
	if [ "${need_v6}" = "1" ]; then
		type ip6tables-restore >/dev/null 2>&1 || return 1
		if ! ip6tables-restore --help 2>&1 | grep -Eq -- '--noflush|\[?-n'; then
			return 1
		fi
	fi
	return 0
}

fss_fw_batch_match_pattern() {
	local fam="$1"
	local tbl="$2"
	case "${fam}:${tbl}" in
	v4:nat) echo "SHADOWSOCKS|3333" ;;
	v4:mangle) echo "SHADOWSOCKS|3333|0x7|FSS_ANYTLS_MB4" ;;
	v4:filter) echo "SHADOWSOCKS" ;;
	v6:nat) echo "SHADOWSOCKS6|3333|3334" ;;
	v6:mangle) echo "SHADOWSOCKS6|3333|3334|0x7|FSS_ANYTLS_MB6" ;;
	v6:filter) echo "SHADOWSOCKS6" ;;
	*) return 1 ;;
	esac
}

fss_fw_filter_plugin_rules() {
	local fam="$1"
	local tbl="$2"
	awk -v fam="${fam}" -v tbl="${tbl}" '
		{
			if (index($0, "FSS_FC_GUARD") > 0) next
			if ($1 == "-N") {
				if (fam == "v6") {
					if ($2 ~ /^(SHADOWSOCKS6|FSS_ANYTLS_MB6)/) print $0
				} else {
					if ($2 ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && $2 !~ /^SHADOWSOCKS6/) print $0
				}
				next
			}
			if ($1 != "-A") next
			ch = $2
			if (fam == "v6") {
				if (ch ~ /^(SHADOWSOCKS6|FSS_ANYTLS_MB6)/) { print $0; next }
			} else {
				if (ch ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && ch !~ /^SHADOWSOCKS6/) { print $0; next }
			}
			for (i = 3; i < NF; i++) {
				if ($i == "-j" || $i == "-g") {
					tgt = $(i + 1)
					if (fam == "v6") {
						if (tgt ~ /^(SHADOWSOCKS6|FSS_ANYTLS_MB6)/) { print $0; next }
					} else {
						if (tgt ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && tgt !~ /^SHADOWSOCKS6/) { print $0; next }
					}
				}
			}
			if (ch == "OUTPUT") {
				rset = (fam == "v6") ? "router6" : "router"
				has_rset = 0
				has_port = 0
				has_mark = 0
				for (i = 3; i <= NF; i++) {
					if ($i == "--match-set" && (i + 1) <= NF && $(i + 1) == rset) has_rset = 1
					if ($i == "--to-ports" && (i + 1) <= NF && ($(i + 1) == "3333" || $(i + 1) == "3334")) has_port = 1
					if (($i == "--set-mark" || $i == "--set-xmark") && (i + 1) <= NF && ($(i + 1) ~ /^0x0?7(\/0xffffffff)?$/)) has_mark = 1
				}
				if (tbl == "nat" && has_rset && has_port) { print $0; next }
				if (tbl == "mangle" && has_rset && has_mark) { print $0; next }
			}
		}
	'
}

fss_fw_batch_extract_positions() {
	local fam="$1"
	local tbl="$2"
	awk -v fam="${fam}" -v tbl="${tbl}" '
		{
			if ($1 != "-A") next
			ch = $2
			is_own_ch = (fam == "v6") ? (ch ~ /^(SHADOWSOCKS6|FSS_ANYTLS_MB6)/) : (ch ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && ch !~ /^SHADOWSOCKS6/)
			if (is_own_ch) {
				if (index($0, "FSS_FC_GUARD") > 0) next
				print "APPEND\t" ch "\t0\t" substr($0, 4)
				next
			}
			pos[ch]++
			if (index($0, "FSS_FC_GUARD") > 0) next
			matched = 0
			for (i = 3; i < NF; i++) {
				if ($i == "-j" || $i == "-g") {
					tgt = $(i + 1)
					if (fam == "v6") {
						if (tgt ~ /^(SHADOWSOCKS6|FSS_ANYTLS_MB6)/) matched = 1
					} else {
						if (tgt ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && tgt !~ /^SHADOWSOCKS6/) matched = 1
					}
				}
			}
			if (!matched && ch == "OUTPUT") {
				rset = (fam == "v6") ? "router6" : "router"
				has_rset = 0; has_port = 0; has_mark = 0
				for (i = 3; i <= NF; i++) {
					if ($i == "--match-set" && (i + 1) <= NF && $(i + 1) == rset) has_rset = 1
					if ($i == "--to-ports" && (i + 1) <= NF && ($(i + 1) == "3333" || $(i + 1) == "3334")) has_port = 1
					if (($i == "--set-mark" || $i == "--set-xmark") && (i + 1) <= NF && ($(i + 1) ~ /^0x0?7(\/0xffffffff)?$/)) has_mark = 1
				}
				if ((tbl == "nat" && has_rset && has_port) || (tbl == "mangle" && has_rset && has_mark)) matched = 1
			}
			if (matched) {
				# strip leading "-A <ch> "
				prefix = "-A " ch " "
				body = substr($0, length(prefix) + 1)
				print "INSERT\t" ch "\t" pos[ch] "\t" body
			}
		}
	'
}

fss_fw_batch_resolve_bin() {
	local name="$1"
	local old_ifs="${IFS}"
	local dir=""
	IFS=":"
	for dir in ${PATH}; do
		[ -n "${dir}" ] || dir="."
		if [ -f "${dir}/${name}" ] && [ -x "${dir}/${name}" ]; then
			IFS="${old_ifs}"
			printf '%s\n' "${dir}/${name}"
			return 0
		fi
	done
	IFS="${old_ifs}"
	return 1
}

fss_fw_batch_wait_nat_ready() {
	local nat_ready=""
	local i=300
	nat_ready="$(iptables -t nat -L PREROUTING -v -n --line-numbers 2>/dev/null | grep -v PREROUTING | grep -v destination || true)"
	until [ -n "${nat_ready}" ]; do
		i=$((i - 1))
		if [ "${i}" -lt 1 ]; then
			echo_date "错误：批量准备阶段等待 nat/PREROUTING 就绪超时。"
			return 1
		fi
		usleep 100000 2>/dev/null || sleep 1
		nat_ready="$(iptables -t nat -L PREROUTING -v -n --line-numbers 2>/dev/null | grep -v PREROUTING | grep -v destination || true)"
	done
	return 0
}

fss_fw_batch_snapshot_table() {
	local fam="$1"
	local tbl="$2"
	local snap_dir="$3"
	local real_cmd="iptables"
	[ "${fam}" = "v6" ] && real_cmd="ip6tables"
	local live_f="${snap_dir}/${fam}_${tbl}.live"
	local err_f="${snap_dir}/${fam}_${tbl}.err"
	local matched_f="${snap_dir}/${fam}_${tbl}.matched"
	local pos_f="${snap_dir}/${fam}_${tbl}.pos"

	if ! type "${real_cmd}" >/dev/null 2>&1; then
		if [ "${fam}" = "v6" ] && ! { type ipv6_proxy_uses_tproxy >/dev/null 2>&1 && { ipv6_proxy_uses_tproxy || ipv6_proxy_uses_reject_fw; }; } && [ "${ss_basic_proxy_ipv6:-0}" != "1" ]; then
			: > "${live_f}"
			: > "${matched_f}"
			: > "${pos_f}"
			return 0
		fi
		echo_date "错误：批量快照缺少 ${real_cmd}，无法安全读取 ${fam}/${tbl}。"
		return 1
	fi

	if ! "${real_cmd}" -t "${tbl}" -S > "${live_f}" 2> "${err_f}"; then
		if [ "${fam}" = "v6" ] && ! { type ipv6_proxy_uses_tproxy >/dev/null 2>&1 && { ipv6_proxy_uses_tproxy || ipv6_proxy_uses_reject_fw; }; } && [ "${ss_basic_proxy_ipv6:-0}" != "1" ] && grep -Eiq "Table does not exist|can't initialize ip6tables table|Protocol not supported|Address family not supported|No such file" "${err_f}" 2>/dev/null; then
			: > "${live_f}"
			: > "${matched_f}"
			: > "${pos_f}"
			return 0
		fi
		echo_date "错误：读取 ${fam}/${tbl} 现网快照失败，拒绝跳过清理或盲目提交。"
		return 1
	fi

	fss_fw_filter_plugin_rules "${fam}" "${tbl}" < "${live_f}" > "${matched_f}"
	fss_fw_batch_extract_positions "${fam}" "${tbl}" < "${live_f}" > "${pos_f}"
	return 0
}

fss_fw_batch_build_cleanup_lines() {
	local matched_file="$1"
	local line=""
	local chain=""
	[ -s "${matched_file}" ] || return 0
	while IFS= read -r line; do
		case "${line}" in
		-A\ *)
			printf -- '-D %s\n' "${line#-A }"
			;;
		esac
	done < "${matched_file}"
	while IFS= read -r line; do
		case "${line}" in
		-N\ *)
			chain="${line#-N }"
			printf -- '-F %s\n-X %s\n' "${chain}" "${chain}"
			;;
		esac
	done < "${matched_file}"
}

fss_fw_batch_build_rollback_restore() {
	local fam="$1"
	local tbl="$2"
	local snap_dir="$3"
	local out_file="${snap_dir}/${fam}_${tbl}.rollback"
	local real_cmd="iptables"
	[ "${fam}" = "v6" ] && real_cmd="ip6tables"

	# Capture CURRENT partial state so rollback removes partial rules/chains first, then restores pre-commit rules in exact order
	local cur_matched_file="${snap_dir}/${fam}_${tbl}.cur_matched"
	if type "${real_cmd}" >/dev/null 2>&1; then
		"${real_cmd}" -t "${tbl}" -S 2>/dev/null | fss_fw_filter_plugin_rules "${fam}" "${tbl}" > "${cur_matched_file}" || true
	else
		: > "${cur_matched_file}"
	fi
	local prev_matched_file="${snap_dir}/${fam}_${tbl}.matched"
	local prev_pos_file="${snap_dir}/${fam}_${tbl}.pos"

	if [ ! -s "${cur_matched_file}" ] && [ ! -s "${prev_matched_file}" ]; then
		return 0
	fi
	{
		printf '*%s\n' "${tbl}"
		fss_fw_batch_build_cleanup_lines "${cur_matched_file}"
		if [ -s "${prev_matched_file}" ]; then
			local line=""
			while IFS= read -r line; do
				case "${line}" in
				-N\ *) printf '%s\n' "${line}" ;;
				esac
			done < "${prev_matched_file}"
			if [ -s "${prev_pos_file}" ]; then
				local kind="" ch="" rpos="" body=""
				local tab="$(printf '\t')"
				while IFS="${tab}" read -r kind ch rpos body; do
					[ "${kind}" = "APPEND" ] && printf -- '-A %s\n' "${body}"
				done < "${prev_pos_file}"
				while IFS="${tab}" read -r kind ch rpos body; do
					[ "${kind}" = "INSERT" ] && printf -- '-I %s %s %s\n' "${ch}" "${rpos}" "${body}"
				done < "${prev_pos_file}"
			else
				while IFS= read -r line; do
					case "${line}" in
					-A\ *) printf '%s\n' "${line}" ;;
					esac
				done < "${prev_matched_file}"
			fi
		fi
		echo "COMMIT"
	} > "${out_file}"
	return 0
}

fss_fw_batch_is_plugin_chain() {
	case "$1" in
	SHADOWSOCKS*|FSS_ANYTLS_MB*) return 0 ;;
	*) return 1 ;;
	esac
}

fss_fw_batch_capture_cmd() {
	local fam="$1"
	local real_cmd="$2"
	shift 2
	local tbl="filter"
	local op=""
	local chain=""
	local has_line_numbers="0"
	local arg=""
	local rest=""
	local prev_was_t="0"
	local prev_was_w="0"
	local pos_args=""

	# Safety invariant: candidate rules MUST NEVER reference Fail-Closed Guard chains.
	# Also detect non-plugin -C probes (e.g., MERLINKBOX_PROXY) and delegate them verbatim to real iptables/ip6tables.
	local _has_c="0"
	local _is_plugin_ref="0"
	for arg in "$@"; do
		case "${arg}" in
		*FSS_FC_GUARD*)
			echo_date "错误：批量防火墙候选规则违规引用保护链（${arg}），中止生成。"
			return 1
			;;
		-C)
			_has_c="1"
			;;
		SHADOWSOCKS*|FSS_ANYTLS_MB*|3333|3334|0x7|0x07|0x7/0xffffffff|0x07/0xffffffff|router|router6)
			_is_plugin_ref="1"
			;;
		esac
	done
	if [ "${_has_c}" = "1" ] && [ "${_is_plugin_ref}" = "0" ]; then
		[ -n "${real_cmd}" ] || return 1
		"${real_cmd}" "$@" >/dev/null 2>&1
		return $?
	fi

	# Parse -t <table> and strip -w / -n / -v
	while [ "$#" -gt 0 ]; do
		arg="$1"
		shift
		if [ "${arg}" = "-t" ] && [ "$#" -gt 0 ]; then
			tbl="$1"
			shift
			continue
		fi
		if [ "${arg}" = "-w" ]; then
			if [ "$#" -gt 0 ]; then
				case "$1" in
				''|*[!0-9]*) ;;
				*) shift ;;
				esac
			fi
			continue
		fi
		if [ "${arg}" = "--wait" ]; then
			continue
		fi
		if [ "${arg}" = "--line-numbers" ]; then
			has_line_numbers="1"
			continue
		fi
		if [ -z "${op}" ]; then
			case "${arg}" in
			-n|-v) continue ;;
			-N|-F|-X|-A|-I|-D|-C|-L|-nvL|-nL|-vL|-S)
				op="${arg}"
				continue
				;;
			esac
		fi
		if [ -z "${chain}" ]; then
			case "${arg}" in
			-n|-v) continue ;;
			*)
				chain="${arg}"
				continue
				;;
			esac
		fi
		rest="${rest}${rest:+ }${arg}"
	done

	local chains_file="${FSS_BATCH_DIR}/${fam}_${tbl}.chains"
	local rules_file="${FSS_BATCH_DIR}/${fam}_${tbl}.rules"
	local ops_file="${FSS_BATCH_DIR}/${fam}_${tbl}.ops"
	touch "${chains_file}" "${rules_file}" "${ops_file}"

	case "${op}" in
	-L|-nvL|-nL|-vL)
		if [ -n "${chain}" ] && fss_fw_batch_is_plugin_chain "${chain}"; then
			grep -Fxq "${chain}" "${chains_file}" 2>/dev/null
			return $?
		fi
		[ -n "${real_cmd}" ] || return 1
		if [ "${fam}" = "v4" ] && [ "${tbl}" = "nat" ] && [ "${chain}" = "PREROUTING" ]; then
			local _pre_s=""
			_pre_s="$("${real_cmd}" -t "${tbl}" -S PREROUTING 2>/dev/null)" || return 1
			printf '%s\n' "${_pre_s}" \
				| awk '
					BEGIN {
						print "Chain PREROUTING (policy ACCEPT)"
						print "num   pkts bytes target"
						n = 0
					}
					$1 == "-A" && $2 == "PREROUTING" {
						is_plugin = 0
						for (i = 3; i < NF; i++) {
							if ($i == "-j" || $i == "-g") {
								tgt = $(i + 1)
								if (tgt ~ /^(SHADOWSOCKS|FSS_ANYTLS_MB4)/ && tgt !~ /^SHADOWSOCKS6/) {
									is_plugin = 1
								}
							}
						}
						if (!is_plugin) {
							n++
							printf "%d 0 0 %s\n", n, $0
						}
					}
				'
			return 0
		fi
		if [ -n "${chain}" ]; then
			"${real_cmd}" -t "${tbl}" -L "${chain}" >/dev/null 2>&1
		else
			"${real_cmd}" -t "${tbl}" -L >/dev/null 2>&1
		fi
		return $?
		;;
	-S)
		[ -n "${real_cmd}" ] || return 1
		if [ -n "${chain}" ]; then
			"${real_cmd}" -t "${tbl}" -S "${chain}" 2>/dev/null
		else
			"${real_cmd}" -t "${tbl}" -S 2>/dev/null
		fi
		return $?
		;;
	-C)
		local cand_line="${chain} ${rest}"
		grep -Fxq -- "${cand_line}" "${rules_file}" 2>/dev/null
		return $?
		;;
	-N)
		[ -n "${chain}" ] || return 1
		if grep -Fxq "${chain}" "${chains_file}" 2>/dev/null; then
			return 1
		fi
		printf '%s\n' "${chain}" >> "${chains_file}"
		printf -- '-N %s\n' "${chain}" >> "${ops_file}"
		return 0
		;;
	-F)
		[ -n "${chain}" ] || return 0
		if grep -Fxq "${chain}" "${chains_file}" 2>/dev/null; then
			printf -- '-F %s\n' "${chain}" >> "${ops_file}"
			awk -v p="${chain} " 'index($0, p) != 1' "${rules_file}" > "${rules_file}.tmp" 2>/dev/null || true
			mv -f "${rules_file}.tmp" "${rules_file}"
		fi
		return 0
		;;
	-X)
		[ -n "${chain}" ] || return 0
		if grep -Fxq "${chain}" "${chains_file}" 2>/dev/null; then
			printf -- '-X %s\n' "${chain}" >> "${ops_file}"
			grep -Fxv -- "${chain}" "${chains_file}" > "${chains_file}.tmp" 2>/dev/null || true
			mv -f "${chains_file}.tmp" "${chains_file}"
		fi
		return 0
		;;
	-A)
		[ -n "${chain}" ] || return 1
		printf -- '-A %s %s\n' "${chain}" "${rest}" >> "${ops_file}"
		printf '%s %s\n' "${chain}" "${rest}" >> "${rules_file}"
		return 0
		;;
	-I)
		[ -n "${chain}" ] || return 1
		# Strip optional numeric index when recording into candidate rules_file for -C dedup
		local first_tok="${rest%% *}"
		local rule_body="${rest}"
		case "${first_tok}" in
		''|*[!0-9]*) ;;
		*)
			if [ "${rest}" != "${first_tok}" ]; then
				rule_body="${rest#* }"
			fi
			;;
		esac
		printf -- '-I %s %s\n' "${chain}" "${rest}" >> "${ops_file}"
		printf '%s %s\n' "${chain}" "${rule_body}" >> "${rules_file}"
		return 0
		;;
	-D)
		[ -n "${chain}" ] || return 1
		local cand_line="${chain} ${rest}"
		if grep -Fxq -- "${cand_line}" "${rules_file}" 2>/dev/null; then
			printf -- '-D %s %s\n' "${chain}" "${rest}" >> "${ops_file}"
			grep -Fxv -- "${cand_line}" "${rules_file}" > "${rules_file}.tmp" 2>/dev/null || true
			mv -f "${rules_file}.tmp" "${rules_file}"
			return 0
		fi
		return 1
		;;
	*)
		return 0
		;;
	esac
}

fss_fw_batch_capture_ip() {
	local real_ip="$1"
	shift
	local ip_ops="${FSS_BATCH_DIR}/ip_ops.txt"
	case " $* " in
	*" rule add "*|*" rule del "*|*" route add "*|*" route del "*|*" route replace "*)
		printf '%s\n' "$*" >> "${ip_ops}"
		return 0
		;;
	*)
		[ -n "${real_ip}" ] || return 1
		"${real_ip}" "$@"
		return $?
		;;
	esac
}

fss_fw_batch_prepare_candidates() {
	local batch_dir="$1"
	local fam="" tbl=""
	local real_ipt="" real_ip6t="" real_ip=""

	fss_fw_batch_wait_nat_ready || return 1
	real_ipt="$(fss_fw_batch_resolve_bin iptables 2>/dev/null || true)"
	real_ip6t="$(fss_fw_batch_resolve_bin ip6tables 2>/dev/null || true)"
	real_ip="$(fss_fw_batch_resolve_bin ip 2>/dev/null || true)"
	[ -n "${real_ipt}" ] && [ -n "${real_ip}" ] || return 1

	for fam in v4 v6; do
		for tbl in nat mangle filter; do
			fss_fw_batch_snapshot_table "${fam}" "${tbl}" "${batch_dir}" || return 1
		done
	done

	# Generate candidate ops in an isolated subshell shadowing iptables/ip6tables/ip.
	# Disable in-subshell IPv6 DNS fallback so any IPv6 capture failure degrades pre-commit (rc=2).
	(
		FSS_BATCH_DIR="${batch_dir}"
		FSS_GUARDED_FW_ALLOW_V6_FALLBACK="0"
		iptables() { fss_fw_batch_capture_cmd v4 "${real_ipt}" "$@"; }
		ip6tables() { fss_fw_batch_capture_cmd v6 "${real_ip6t}" "$@"; }
		ip() { fss_fw_batch_capture_ip "${real_ip}" "$@"; }
		_start_iptables
	) || return 1

	# Assemble per-family, per-table atomic restore scripts
	for fam in v4 v6; do
		for tbl in nat mangle filter; do
			local matched_f="${batch_dir}/${fam}_${tbl}.matched"
			local ops_f="${batch_dir}/${fam}_${tbl}.ops"
			local restore_f="${batch_dir}/${fam}_${tbl}.restore"
			if [ ! -s "${matched_f}" ] && [ ! -s "${ops_f}" ]; then
				continue
			fi
			{
				printf '*%s\n' "${tbl}"
				fss_fw_batch_build_cleanup_lines "${matched_f}"
				[ -s "${ops_f}" ] && cat "${ops_f}"
				echo "COMMIT"
			} > "${restore_f}"
		done
	done
	return 0
}

fss_fw_batch_validate_candidates() {
	local batch_dir="$1"
	local fam="" tbl="" rf="" last_line=""
	local v4_nat_rf="${batch_dir}/v4_nat.restore"
	local v4_nat_ops="${batch_dir}/v4_nat.ops"
	local has_v6_restore="0"

	[ -s "${v4_nat_rf}" ] && [ -s "${v4_nat_ops}" ] || return 1
	grep -Eq '^-(A|I) PREROUTING .*-j SHADOWSOCKS($|[[:space:]])' "${v4_nat_ops}" || return 1

	for fam in v4 v6; do
		for tbl in nat mangle filter; do
			rf="${batch_dir}/${fam}_${tbl}.restore"
			[ -f "${rf}" ] || continue
			[ "${fam}" = "v6" ] && [ -s "${rf}" ] && has_v6_restore="1"
			# Never touch Fail-Closed Guard chains
			if grep -Fq "FSS_FC_GUARD" "${rf}"; then
				echo_date "错误：候选批量规则 ${fam}/${tbl} 含保护链引用，拒绝提交。"
				return 1
			fi
			# Never flush or rewrite built-in chain policies
			if grep -Eq '^:(PREROUTING|INPUT|FORWARD|OUTPUT|POSTROUTING)[[:space:]]' "${rf}"; then
				echo_date "错误：候选批量规则 ${fam}/${tbl} 含内建表策略覆盖，拒绝提交。"
				return 1
			fi
			last_line="$(tail -n 1 "${rf}" 2>/dev/null)"
			if [ "${last_line}" != "COMMIT" ]; then
				echo_date "错误：候选批量规则 ${fam}/${tbl} 缺少 COMMIT 结束标记，拒绝提交。"
				return 1
			fi
		done
	done

	# If any v6 restore payload was generated (e.g. cleanup on IPv6->IPv4 switch), require ip6tables-restore -n pre-commit
	if [ "${has_v6_restore}" = "1" ]; then
		if ! type ip6tables-restore >/dev/null 2>&1 || ! ip6tables-restore --help 2>&1 | grep -Eq -- '--noflush|\[?-n'; then
			echo_date "⚠️检测到 IPv6 候选规则或清理任务但缺少 ip6tables-restore -n，回退受保护逐条路径。"
			return 1
		fi
	fi

	local v6_tproxy="0"
	local v6_reject="0"
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
		ipv6_proxy_uses_tproxy && v6_tproxy="1"
		ipv6_proxy_uses_reject_fw && v6_reject="1"
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
		v6_tproxy="1"
	fi
	if [ "${v6_tproxy}" = "1" ]; then
		[ -s "${batch_dir}/v6_nat.ops" ] && grep -Eq '^-(A|I) PREROUTING .*-j SHADOWSOCKS6($|[[:space:]])' "${batch_dir}/v6_nat.ops" || return 1
	fi
	if [ "${v6_reject}" = "1" ] || { [ "${v6_tproxy}" = "1" ] && [ "${ss_basic_mode:-}" = "7" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "reject" ]; }; then
		[ -s "${batch_dir}/v6_filter.ops" ] && grep -Eq '^-(A|I) FORWARD .*-j SHADOWSOCKS6_BLOCK($|[[:space:]])' "${batch_dir}/v6_filter.ops" || return 1
	fi
	return 0
}

fss_fw_has_policy_rule() {
	local fam="${1:-v4}"
	type ip >/dev/null 2>&1 || return 1
	local _out=""
	if [ "${fam}" = "v6" ]; then
		_out="$(ip -6 rule show table 310 2>/dev/null)" || return 2
	else
		_out="$(ip rule show table 310 2>/dev/null)" || return 2
	fi
	printf '%s\n' "${_out}" | awk '
		{
			has_mark = 0
			has_table = 0
			for (i = 1; i < NF; i++) {
				if ($i == "fwmark" && $(i + 1) ~ /^0[xX]0*7(\/0[xX][fF][fF][fF][fF][fF][fF][fF][fF])?$/) {
					has_mark = 1
				}
				if (($i == "lookup" || $i == "table") && $(i + 1) == "310") {
					has_table = 1
				}
			}
			if (has_mark && has_table) {
				found = 1
				exit 0
			}
		}
		END { exit (found ? 0 : 1) }
	'
}

fss_fw_has_policy_route() {
	local fam="${1:-v4}"
	type ip >/dev/null 2>&1 || return 1
	local _out=""
	if [ "${fam}" = "v6" ]; then
		_out="$(ip -6 route show table 310 2>/dev/null)" || return 2
	else
		_out="$(ip route show table 310 2>/dev/null)" || return 2
	fi
	printf '%s\n' "${_out}" | awk -v fam="${fam}" '
		{
			target_ok = 0
			if (fam == "v6") {
				if ($1 == "local" && ($2 == "::/0" || $2 == "default") && $3 == "dev" && $4 == "lo") target_ok = 1
			} else {
				if ($1 == "local" && ($2 == "0.0.0.0/0" || $2 == "default") && $3 == "dev" && $4 == "lo") target_ok = 1
			}
			if (!target_ok) next
			table_ok = 1
			for (i = 1; i < NF; i++) {
				if ($i == "table" && $(i + 1) != "310") table_ok = 0
			}
			if (table_ok) {
				found = 1
				exit 0
			}
		}
		END { exit (found ? 0 : 1) }
	'
}

verify_tproxy_policy_routes() {
	type ip >/dev/null 2>&1 || return 0
	if [ "${mangle:-0}" = "1" ]; then
		fss_fw_has_policy_rule v4 || return 1
		fss_fw_has_policy_route v4 || return 1
		local v6_tproxy="0"
		if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
			ipv6_proxy_uses_tproxy && v6_tproxy="1"
		elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
			v6_tproxy="1"
		fi
		if [ "${v6_tproxy}" = "1" ]; then
			fss_fw_has_policy_rule v6 || return 1
			fss_fw_has_policy_route v6 || return 1
		fi
	fi
	return 0
}

verify_disabled_ipv6_cleaned() {
	local v6_tproxy="0" v6_reject="0"
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
		ipv6_proxy_uses_tproxy && v6_tproxy="1"
		ipv6_proxy_uses_reject_fw && v6_reject="1"
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
		v6_tproxy="1"
	fi
	[ "${v6_tproxy}" = "0" ] && [ "${v6_reject}" = "0" ] || return 0
	type ip6tables >/dev/null 2>&1 || return 0
	local _tbl="" _out="" _rem="" _try=0 _rc=0 _err="" _err_f=""
	for _tbl in nat mangle filter; do
		_try=0
		_rc=1
		_out=""
		_err=""
		while [ "${_try}" -lt 2 ]; do
			_err_f="/tmp/fss_v6_verify.$$.${_tbl}.err"
			if _out="$(ip6tables -t "${_tbl}" -S 2>"${_err_f}")"; then
				rm -f "${_err_f}"
				_rc=0
				break
			else
				_rc=$?
				[ "${_rc}" = "0" ] && _rc=1
			fi
			_err="$(cat "${_err_f}" 2>/dev/null || true)"
			rm -f "${_err_f}"
			if printf '%s\n' "${_err}" | grep -Eiq "Table does not exist|can't initialize ip6tables table|Protocol not supported|Address family not supported|No such file"; then
				_out=""
				_rc=0
				break
			fi
			_try=$((_try + 1))
		done
		if [ "${_rc}" != "0" ]; then
			echo_date "错误：IPv6 代理已关闭，但读取 ip6tables/${_tbl} 规则失败，无法确认旧 SHADOWSOCKS6 规则已清理！"
			return 1
		fi
		[ -n "${_out}" ] || continue
		_rem="$(printf '%s\n' "${_out}" | fss_fw_filter_plugin_rules v6 "${_tbl}")"
		if [ "${ss_basic_block_webrtc:-0}" = "1" ] && [ "${ss_basic_block_webrtc_ipv6:-1}" = "1" ]; then
			_rem="$(printf '%s\n' "${_rem}" | grep -Fv "SHADOWSOCKS6_WEBRTC" || true)"
		fi
		if [ -n "${_rem}" ]; then
			echo_date "错误：IPv6 代理已关闭，但 ip6tables/${_tbl} 仍残留旧 SHADOWSOCKS6 规则！"
			return 1
		fi
	done
	return 0
}

fss_fw_batch_rollback_ip_ops() {
	local committed_ip_file="$1"
	[ -s "${committed_ip_file}" ] || return 0
	local rev_lines="" ip_line="" inv_line=""
	rev_lines="$(awk '{a[NR]=$0} END {for(i=NR;i>=1;i--) print a[i]}' "${committed_ip_file}")"
	while IFS= read -r ip_line; do
		[ -n "${ip_line}" ] || continue
		inv_line=""
		case "${ip_line}" in
		*" rule add "*) inv_line="$(printf '%s\n' "${ip_line}" | sed 's/ rule add / rule del /')" ;;
		*" route add "*) inv_line="$(printf '%s\n' "${ip_line}" | sed 's/ route add / route del /')" ;;
		*" route replace "*) inv_line="$(printf '%s\n' "${ip_line}" | sed 's/ route replace / route del /')" ;;
		"rule add "*) inv_line="rule del ${ip_line#rule add }" ;;
		"route add "*) inv_line="route del ${ip_line#route add }" ;;
		"route replace "*) inv_line="route del ${ip_line#route replace }" ;;
		esac
		if [ -n "${inv_line}" ]; then
			# shellcheck disable=SC2086
			ip ${inv_line} >/dev/null 2>&1 || true
		fi
	done <<-EOF
${rev_lines}
	EOF
}

fss_fw_cleanup_unused_policy_routes() {
	type ip >/dev/null 2>&1 || return 0
	local _rc=0 _chk=0 _iter=0
	if [ "${mangle:-0}" != "1" ]; then
		_iter=0
		while [ "${_iter}" -lt 16 ]; do
			fss_fw_has_policy_rule v4
			_chk=$?
			[ "${_chk}" = "1" ] && break
			if [ "${_chk}" = "2" ]; then
				echo_date "错误：读取 IPv4 table 310 策略规则失败，无法确认清理！"
				_rc=1
				break
			fi
			ip rule del fwmark 0x07 table 310 >/dev/null 2>&1 || ip rule del fwmark 0x7 lookup 310 >/dev/null 2>&1 || break
			_iter=$((_iter + 1))
		done
		fss_fw_has_policy_rule v4
		_chk=$?
		if [ "${_chk}" != "1" ]; then
			echo_date "错误：清理 IPv4 table 310 策略规则失败，仍检测到残留！"
			_rc=1
		fi

		fss_fw_has_policy_route v4
		_chk=$?
		if [ "${_chk}" = "0" ]; then
			ip route del local 0.0.0.0/0 dev lo table 310 >/dev/null 2>&1 || true
			fss_fw_has_policy_route v4
			_chk=$?
		fi
		if [ "${_chk}" != "1" ]; then
			echo_date "错误：清理 IPv4 table 310 本地回环路由失败，仍检测到残留！"
			_rc=1
		fi
	fi
	local v6_tproxy="0"
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
		ipv6_proxy_uses_tproxy && v6_tproxy="1"
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
		v6_tproxy="1"
	fi
	if [ "${mangle:-0}" != "1" ] || [ "${v6_tproxy}" != "1" ]; then
		_iter=0
		while [ "${_iter}" -lt 16 ]; do
			fss_fw_has_policy_rule v6
			_chk=$?
			[ "${_chk}" = "1" ] && break
			if [ "${_chk}" = "2" ]; then
				local _v6_err=""
				_v6_err="$(ip -6 rule show table 310 2>&1 || true)"
				if printf '%s\n' "${_v6_err}" | grep -Eiq "Address family not supported|Protocol not supported|Operation not supported"; then
					break
				fi
				echo_date "错误：读取 IPv6 table 310 策略规则失败，无法确认清理！"
				_rc=1
				break
			fi
			ip -6 rule del fwmark 0x07 table 310 >/dev/null 2>&1 || ip -6 rule del fwmark 0x7 lookup 310 >/dev/null 2>&1 || break
			_iter=$((_iter + 1))
		done
		fss_fw_has_policy_rule v6
		_chk=$?
		if [ "${_chk}" = "0" ]; then
			echo_date "错误：清理 IPv6 table 310 策略规则失败，仍检测到残留！"
			_rc=1
		fi

		fss_fw_has_policy_route v6
		_chk=$?
		if [ "${_chk}" = "0" ]; then
			ip -6 route del local ::/0 dev lo table 310 >/dev/null 2>&1 || true
			fss_fw_has_policy_route v6
			_chk=$?
		fi
		if [ "${_chk}" = "0" ]; then
			echo_date "错误：清理 IPv6 table 310 本地回环路由失败，仍检测到残留！"
			_rc=1
		elif [ "${_chk}" = "2" ]; then
			local _v6_rerr=""
			_v6_rerr="$(ip -6 route show table 310 2>&1 || true)"
			if ! printf '%s\n' "${_v6_rerr}" | grep -Eiq "Address family not supported|Protocol not supported|Operation not supported"; then
				echo_date "错误：读取 IPv6 table 310 路由失败，无法确认清理！"
				_rc=1
			fi
		fi
	fi
	return "${_rc}"
}

verify_firewall_batch_postchecks() {
	verify_proxy_ingress_rules || return 1
	verify_tproxy_policy_routes || return 1
	verify_disabled_ipv6_cleaned || return 1
	if [ "${mangle:-0}" = "1" ]; then
		iptables -t mangle -C PREROUTING -p udp -j SHADOWSOCKS >/dev/null 2>&1 || return 1
	fi
	iptables -t filter -C FORWARD -p udp --dport 443 -j SHADOWSOCKS >/dev/null 2>&1 || return 1
	if [ "${ss_basic_block_webrtc:-0}" = "1" ]; then
		if [ "$(get_webrtc_block_action 2>/dev/null || echo reject)" = "proxy" ] && [ "${mangle:-0}" = "1" ] && proxy_core_supports_udp; then
			iptables -t mangle -C PREROUTING -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
		else
			iptables -t filter -C FORWARD -i br+ -p udp -j SHADOWSOCKS_WEBRTC >/dev/null 2>&1 || return 1
		fi
	fi
	if [ "${ss_basic_dns_hijack:-0}" = "1" ]; then
		iptables -t nat -S PREROUTING 2>/dev/null | grep -Fq -- "SHADOWSOCKS_DNS_" || return 1
	fi
	if type ipset >/dev/null 2>&1; then
		ipset list ignlist >/dev/null 2>&1 || return 1
	fi
	return 0
}

fss_fw_batch_rollback_committed() {
	local batch_dir="$1"
	local committed="$2"
	local item="" fam="" tbl="" restore_cmd="" rb_file=""
	local rc=0

	for item in ${committed}; do
		fam="${item%%:*}"
		tbl="${item#*:}"
		restore_cmd="iptables-restore"
		[ "${fam}" = "v6" ] && restore_cmd="ip6tables-restore"
		fss_fw_batch_build_rollback_restore "${fam}" "${tbl}" "${batch_dir}" || { rc=1; continue; }
		rb_file="${batch_dir}/${fam}_${tbl}.rollback"
		if [ -s "${rb_file}" ]; then
			if ! "${restore_cmd}" -n < "${rb_file}" >/dev/null 2>&1; then
				echo_date "错误：回滚 ${fam}/${tbl} 上次有效防火墙规则失败！"
				rc=1
			fi
		fi
	done
	return "${rc}"
}

fss_fw_batch_apply() {
	local batch_dir=""
	local committed=""
	local fam="" tbl="" rf="" restore_cmd=""
	local ip_line=""

	if ! fss_fw_batch_capabilities_ready; then
		echo_date "⚠️当前系统缺少批量 restore -n 能力，改用受保护的现有逐条装载路径。"
		return 2
	fi

	batch_dir="$(fss_fw_batch_mktemp_dir)" || {
		echo_date "⚠️无法创建批量防火墙暂存目录，改用受保护的现有逐条装载路径。"
		return 2
	}

	if ! fss_fw_batch_prepare_candidates "${batch_dir}"; then
		rm -rf "${batch_dir}" >/dev/null 2>&1 || true
		echo_date "⚠️生成批量防火墙候选规则失败（尚未改动现网表），改用受保护的现有逐条装载路径。"
		return 2
	fi

	if ! fss_fw_batch_validate_candidates "${batch_dir}"; then
		rm -rf "${batch_dir}" >/dev/null 2>&1 || true
		echo_date "⚠️候选批量规则预检未通过（尚未改动现网表），改用受保护的现有逐条装载路径。"
		return 2
	fi

	# Stage 3: Commit policy routes first (if any), recording newly added ops for inverse rollback
	local ip_committed_f="${batch_dir}/ip_committed.txt"
	: > "${ip_committed_f}"
	if [ -s "${batch_dir}/ip_ops.txt" ]; then
		while IFS= read -r ip_line; do
			[ -n "${ip_line}" ] || continue
			# shellcheck disable=SC2086
			if ! ip ${ip_line} >/dev/null 2>&1; then
				echo_date "错误：批量提交策略路由失败（ip ${ip_line}），回滚已添加策略路由并保留保护链。"
				fss_fw_batch_rollback_ip_ops "${ip_committed_f}"
				rm -rf "${batch_dir}" >/dev/null 2>&1 || true
				return 1
			fi
			printf '%s\n' "${ip_line}" >> "${ip_committed_f}"
		done < "${batch_dir}/ip_ops.txt"
	fi

	# Commit each family/table atomically; record progress to forbid blind legacy append on partial commit
	for fam in v4 v6; do
		restore_cmd="iptables-restore"
		[ "${fam}" = "v6" ] && restore_cmd="ip6tables-restore"
		for tbl in nat mangle filter; do
			rf="${batch_dir}/${fam}_${tbl}.restore"
			[ -s "${rf}" ] || continue
			if ! "${restore_cmd}" -n < "${rf}" >/dev/null 2>&1; then
				echo_date "错误：批量提交 ${fam}/${tbl} 失败（已提交表：${committed:-无}），禁止追加旧路径，开始受保护恢复..."
				if [ -n "${committed}" ]; then
					fss_fw_batch_rollback_committed "${batch_dir}" "${committed}" || true
				fi
				fss_fw_batch_rollback_ip_ops "${ip_committed_f}"
				rm -rf "${batch_dir}" >/dev/null 2>&1 || true
				return 1
			fi
			committed="${committed}${committed:+ }${fam}:${tbl}"
		done
	done

	if ! verify_firewall_batch_postchecks; then
		echo_date "错误：批量提交后入口与规则核验失败，开始受保护恢复..."
		if [ -n "${committed}" ]; then
			fss_fw_batch_rollback_committed "${batch_dir}" "${committed}" || true
		fi
		fss_fw_batch_rollback_ip_ops "${ip_committed_f}"
		rm -rf "${batch_dir}" >/dev/null 2>&1 || true
		return 1
	fi

	if ! fss_fw_cleanup_unused_policy_routes; then
		echo_date "错误：批量提交后清理冗余 TPROXY 策略路由（table 310）失败，保留保护链。"
		rm -rf "${batch_dir}" >/dev/null 2>&1 || true
		return 1
	fi
	rm -rf "${batch_dir}" >/dev/null 2>&1 || true
	return 0
}

fss_apply_guarded_firewall_reload() {
	local caller_label="${1:-firewall_reload}"
	local FSS_FAIL_CLOSED_RESTART=1
	local batch_rc=2

	if ! install_fail_closed_guard; then
		echo_date "错误：[${caller_label}] 安装 Fail-Closed 保护链失败，中止防火墙重载以保留既有状态。"
		return 1
	fi

	if fss_fw_batch_restore_enabled; then
		fss_fw_batch_apply
		batch_rc=$?
		if [ "${batch_rc}" = "0" ]; then
			firewall_profile > "${FIREWALL_PROFILE}" 2>/dev/null || true
			if ! remove_fail_closed_guard; then
				echo_date "警告：[${caller_label}] 批量提交成功但卸载临时保护链失败！"
				return 1
			fi
			return 0
		fi
		if [ "${batch_rc}" = "1" ]; then
			# Partial commit failed: Guard stays active until explicitly verified or user/caller recovers
			echo_date "错误：[${caller_label}] 批量提交异常，已保留 Fail-Closed 保护链（FSS_FC_GUARD/FSS_FC_GUARD6）防止直连泄漏；请执行 /koolshare/ss/ssconfig.sh restart 或关闭插件恢复。"
			return 1
		fi
		# batch_rc == 2: capability/pre-commit validation fallback (ZERO live tables touched) -> safe to run guarded legacy path
	fi

	flush_iptables
	if ! load_iptables; then
		echo_date "错误：[${caller_label}] 防火墙规则装载失败，保留 Fail-Closed 保护链（FSS_FC_GUARD/FSS_FC_GUARD6）；请执行 /koolshare/ss/ssconfig.sh restart 或关闭插件恢复。"
		return 1
	fi
	if ! verify_proxy_ingress_rules; then
		echo_date "错误：[${caller_label}] 透明代理入口核验失败，保留 Fail-Closed 保护链不予卸载！"
		return 1
	fi
	if ! verify_tproxy_policy_routes; then
		echo_date "错误：[${caller_label}] TPROXY 策略路由（table 310）核验失败，保留 Fail-Closed 保护链不予卸载！"
		return 1
	fi
	if ! verify_disabled_ipv6_cleaned; then
		echo_date "错误：[${caller_label}] 已关闭的 IPv6 代理仍有残留规则，保留 Fail-Closed 保护链不予卸载！"
		return 1
	fi
	if ! fss_fw_cleanup_unused_policy_routes; then
		echo_date "错误：[${caller_label}] 清理冗余 TPROXY 策略路由（table 310）失败，保留 Fail-Closed 保护链不予卸载！"
		return 1
	fi
	if ! remove_fail_closed_guard; then
		echo_date "警告：[${caller_label}] 卸载临时 Fail-Closed 保护链失败！"
		return 1
	fi
	return 0
}

load_iptables() {
	#local nat_ready=$(ip6tables -t nat -L PREROUTING -v -n --line-numbers | grep -v PREROUTING | grep -v destination)
	local nat_ready=$(iptables -t nat -L PREROUTING -v -n --line-numbers | grep -v PREROUTING | grep -v destination)
	i=300
	until [ -n "$nat_ready" ]; do
		i=$(($i - 1))
		if [ "$i" -lt 1 ]; then
			echo_date "错误：不能正确加载nat规则!"
			close_in_five
		fi
		usleep 100000
		local nat_ready=$(iptables -t nat -L PREROUTING -v -n --line-numbers | grep -v PREROUTING | grep -v destination)
	done
	rm -f "${FIREWALL_PROFILE}"
	if ! _start_iptables; then
		if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
			echo_date "错误：写入iptables透明代理规则失败，为防止出口IP泄漏，保留现有Fail-Closed拦截状态（如需直连请手动关闭插件）。"
			close_in_five flag
			return 1
		fi
		echo_date "错误：写入iptables透明代理规则失败，正在回滚..."
		flush_iptables
		flush_ipset
		close_in_five flag
	fi
	firewall_profile > "${FIREWALL_PROFILE}" || echo_date "未能记录防火墙配置，下次切换使用完整重启。"
}

ensure_chain() {
	ensure_chain_with_cmd iptables "$@"
}

ensure_chain6() {
	ensure_chain_with_cmd ip6tables "$@"
}

ensure_chain_with_cmd() {
	local cmd="$1"
	local table="$2"
	local chain="$3"
	if ! ${cmd} -t "$table" -L "$chain" >/dev/null 2>&1; then
		${cmd} -t "$table" -N "$chain" >/dev/null 2>&1 || return 1
	fi
}

append_if_not_exists() {
	append_if_not_exists_with_cmd iptables "$@"
}

append_if_not_exists6() {
	append_if_not_exists_with_cmd ip6tables "$@"
}

append_if_not_exists_with_cmd() {
	local cmd="$1"
	local table="$2"
	shift 2
	set -- "$@"
	if [ "$1" = "-A" ]; then
		local chain="$2"
		shift 2
		if ! ${cmd} -t "$table" -C "$chain" "$@" >/dev/null 2>&1; then
			${cmd} -t "$table" -A "$chain" "$@" >/dev/null 2>&1 || return 1
		fi
	else
		echo "append_if_not_exists 需要以 -A 开头的参数" >&2
		return 1
	fi
}

remove_anytls_merlinbox_compat_one() {
	local cmd="$1"
	local proxy_chain="$2"
	local bypass_chain="$3"

	while "${cmd}" -t mangle -C "${proxy_chain}" -j "${bypass_chain}" >/dev/null 2>&1; do
		"${cmd}" -t mangle -D "${proxy_chain}" -j "${bypass_chain}" >/dev/null 2>&1 || break
	done
	"${cmd}" -t mangle -F "${bypass_chain}" >/dev/null 2>&1
	"${cmd}" -t mangle -X "${bypass_chain}" >/dev/null 2>&1
}

remove_anytls_merlinbox_compat() {
	remove_anytls_merlinbox_compat_one iptables MERLINKBOX_PROXY FSS_ANYTLS_MB4
	remove_anytls_merlinbox_compat_one ip6tables MERLINKBOX_PROXY_V6 FSS_ANYTLS_MB6
}

prepare_anytls_merlinbox_compat() {
	local detected="0"
	# 清除旧的 IPv6 绕行规则；仅在 IPv6 接管成功后重新安装。
	remove_anytls_merlinbox_compat_one ip6tables MERLINKBOX_PROXY_V6 FSS_ANYTLS_MB6

	if [ "${ss_basic_type}" != "9" ]; then
		remove_anytls_merlinbox_compat
		return 0
	fi

	# merlin-box 在 mangle PREROUTING 中先于 fancyss 的 nat REDIRECT 执行 TPROXY。
	# AnyTLS 只接管 TCP；UDP 仍交由 merlin-box 处理。
	if iptables -t mangle -C PREROUTING -i br+ -j MERLINKBOX_PROXY >/dev/null 2>&1; then
		ensure_chain_with_cmd iptables mangle FSS_ANYTLS_MB4 || return 1
		iptables -t mangle -F FSS_ANYTLS_MB4 >/dev/null 2>&1 || return 1
		iptables -t mangle -A FSS_ANYTLS_MB4 -p tcp -j ACCEPT >/dev/null 2>&1 || return 1
		if ! iptables -t mangle -C MERLINKBOX_PROXY -j FSS_ANYTLS_MB4 >/dev/null 2>&1; then
			iptables -t mangle -I MERLINKBOX_PROXY 1 -j FSS_ANYTLS_MB4 >/dev/null 2>&1 || return 1
		fi
		detected="1"
	fi

	if [ "${detected}" = "1" ]; then
		echo_date "检测到 merlin-box TPROXY：AnyTLS 的 IPv4 TCP 流量交由 fancyss 处理，UDP 仍由 merlin-box 处理。"
	fi
	return 0
}

prepare_anytls_merlinbox_compat6() {
	if type ipv6_proxy_uses_tproxy >/dev/null 2>&1; then
		[ "${ss_basic_type}" = "9" ] && ipv6_proxy_uses_tproxy || return 0
	else
		[ "${ss_basic_type}" = "9" ] && ipv6_proxy_enabled || return 0
	fi
	if ip6tables -t mangle -C PREROUTING -i br+ -j MERLINKBOX_PROXY_V6 >/dev/null 2>&1; then
		ensure_chain_with_cmd ip6tables mangle FSS_ANYTLS_MB6 || return 1
		ip6tables -t mangle -F FSS_ANYTLS_MB6 >/dev/null 2>&1 || return 1
		ip6tables -t mangle -A FSS_ANYTLS_MB6 -p tcp -j ACCEPT >/dev/null 2>&1 || return 1
		if ! ip6tables -t mangle -C MERLINKBOX_PROXY_V6 -j FSS_ANYTLS_MB6 >/dev/null 2>&1; then
			ip6tables -t mangle -I MERLINKBOX_PROXY_V6 1 -j FSS_ANYTLS_MB6 >/dev/null 2>&1 || return 1
		fi
		echo_date "检测到 merlin-box TPROXY：AnyTLS 的 IPv6 TCP 流量交由 fancyss 处理，UDP 仍由 merlin-box 处理。"
	fi
	return 0
}

start_ipv6_proxy_rules() {
	local rt_mode="off"
	if type ipv6_proxy_runtime_mode >/dev/null 2>&1; then
		rt_mode="$(ipv6_proxy_runtime_mode)"
	elif ipv6_proxy_enabled; then
		rt_mode="tproxy"
	fi
	case "${rt_mode}" in
	tproxy|tproxy_v6)
		if ! _start_ipv6_iptables || ! prepare_anytls_merlinbox_compat6; then
			if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ] && [ "${FSS_GUARDED_FW_ALLOW_V6_FALLBACK:-0}" != "1" ]; then
				return 1
			fi
			if [ "${ss_basic_proxy_ipv6_outbound:-follow}" != "follow" ] ||
				{ type ipv6_proxy_has_rule_policy >/dev/null 2>&1 && ipv6_proxy_has_rule_policy; }; then
				return 1
			fi
			fallback_ipv6_proxy_to_ipv4 || return 1
		elif [ "${ss_basic_mode:-}" = "7" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "reject" ]; then
			# Packets handled by Xray leave via OUTPUT. Guard forwarded traffic left by UDP ACLs.
			_start_ipv6_reject_iptables || return 1
		fi
		;;
	reject_fw)
		if ! _start_ipv6_reject_iptables; then
			[ "${FSS_FAIL_CLOSED_RESTART}" != "1" ] || return 1
			echo_date "⚠️写入IPv6防泄漏拦截规则失败，请检查ip6tables filter表支持情况。"
			return 1
		fi
		;;
	direct_bypass)
		echo_date "ℹ️IPv6出口策略为【直连（direct）】，跳过ip6tables透明代理与拦截规则。"
		;;
	esac
	return 0
}

insert_if_not_exists() {
	table="$1"
	shift
	# 剩余参数为完整规则，例如：-A CHAIN ... -j ...
	# 先构造对应的 -C 检查：把 -A 改为 -C
	# 注意：iptables -C 格式为：iptables -t table -C chain rule-spec
	# 因此需要拆出链名和去掉 -A
	set -- "$@"
	if [ "$1" = "-I" ]; then
		chain="$2"
		# 去掉前两个参数 "-A chain"
		shift 2
		if ! iptables -t "$table" -C "$chain" "$@" >/dev/null 2>&1; then
		  iptables -t "$table" -I "$chain" "$@"
		fi
	else
		echo "append_if_not_exists 需要以 -I 开头的参数" >&2
		return 1
	fi
}

get_shunt_ingress_mode() {
	local mode="${ss_basic_shunt_ingress_mode:-2}"
	case "${mode}" in
	5)
		echo "5"
		;;
	*)
		echo "2"
		;;
	esac
}

init_shunt_chain_v4() {
	local ingress_mode="$(get_shunt_ingress_mode)"

	ensure_chain nat SHADOWSOCKS_SHU || return 1
	ensure_chain mangle SHADOWSOCKS_SHU || return 1
	ensure_chain filter SHADOWSOCKS_SHU || return 1
	if [ "${ingress_mode}" = "5" ]; then
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set white_list dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -j REDIRECT --to-ports 3333 || return 1
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set white_static dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set white_list dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		fi
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set white_list dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -j REJECT --reject-with icmp-port-unreachable || return 1
	else
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set black_static dst -j REDIRECT --to-ports 3333 || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set black_list dst -j REDIRECT --to-ports 3333 || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set chnlist dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set chnroute dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -m set --match-set white_list dst -j RETURN || return 1
		append_if_not_exists nat -A SHADOWSOCKS_SHU -p tcp -j REDIRECT --to-ports 3333 || return 1
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set black_static dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set black_list dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set chnlist dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set chnroute dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set white_static dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -m set --match-set white_list dst -j RETURN || return 1
			append_if_not_exists mangle -A SHADOWSOCKS_SHU -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		fi
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set black_static dst -j REJECT --reject-with icmp-port-unreachable || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set black_list dst -j REJECT --reject-with icmp-port-unreachable || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set chnlist dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set chnroute dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -m set --match-set white_list dst -j RETURN || return 1
		append_if_not_exists filter -A SHADOWSOCKS_SHU -p udp -j REJECT --reject-with icmp-port-unreachable || return 1
	fi
}

init_shunt_chain_v6() {
	local ingress_mode="$(get_shunt_ingress_mode)"
	local tproxy_port6="$(get_tproxy_port6)"
	local set_name=""

	ensure_chain6 nat SHADOWSOCKS6_SHU || return 1
	ensure_chain6 mangle SHADOWSOCKS6_SHU || return 1
	ensure_chain6 filter SHADOWSOCKS6_SHU || return 1
	if [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ]; then
		for set_name in fss_shunt_rule6 fss_shunt_dns_net6; do
			append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set "${set_name}" dst -j REDIRECT --to-ports "${tproxy_port6}" || return 1
			if [ "${mangle}" = "1" ]; then
				append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set "${set_name}" dst -j TPROXY --on-port "${tproxy_port6}" --tproxy-mark 0x07 || return 1
			fi
			append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set "${set_name}" dst -j REJECT --reject-with icmp6-port-unreachable || return 1
		done
	fi
	if [ "${ingress_mode}" = "5" ]; then
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -j REDIRECT --to-ports ${tproxy_port6} || return 1
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_static6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_list6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -j TPROXY --on-port ${tproxy_port6} --tproxy-mark 0x07 || return 1
		fi
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1
	else
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set black_static6 dst -j REDIRECT --to-ports ${tproxy_port6} || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set black_list6 dst -j REDIRECT --to-ports ${tproxy_port6} || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set chnlist6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set chnroute6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 nat -A SHADOWSOCKS6_SHU -p tcp -j REDIRECT --to-ports ${tproxy_port6} || return 1
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set black_static6 dst -j TPROXY --on-port ${tproxy_port6} --tproxy-mark 0x07 || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set black_list6 dst -j TPROXY --on-port ${tproxy_port6} --tproxy-mark 0x07 || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_static6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_list6 dst -j RETURN || return 1
			append_if_not_exists6 mangle -A SHADOWSOCKS6_SHU -p udp -j TPROXY --on-port ${tproxy_port6} --tproxy-mark 0x07 || return 1
		fi
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set black_static6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set black_list6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_SHU -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1
	fi
}

_start_iptables() {
	if ! prepare_anytls_merlinbox_compat; then
		echo_date "错误：配置 AnyTLS 与 merlin-box 的透明代理兼容规则失败。"
		return 1
	fi

	#----------------------BASIC RULES---------------------
	echo_date "写入iptables规则到nat表中..."
	local VLAN_INDEXS=$(ifconfig | grep -E "^br" | awk '{print $1}' | sed 's/^br//g')

	# 创建SHADOWSOCKS nat rule
	ensure_chain nat SHADOWSOCKS 

	# 扩展
	ensure_chain nat SHADOWSOCKS_EXT 
	
	# IP/cidr/白域名 白名单控制（不go proxy）
	append_if_not_exists nat -A SHADOWSOCKS -p tcp -m set --match-set ignlist dst -j RETURN
	append_if_not_exists nat -A SHADOWSOCKS_EXT -p tcp -m set --match-set ignlist dst -j RETURN
	
	#-----------------------FOR GLOABLE---------------------
	# 创建全局模式 nat rule
	ensure_chain nat SHADOWSOCKS_GLO || return 1
	# {white_static / white_list} 直连
	append_if_not_exists nat -A SHADOWSOCKS_GLO -p tcp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists nat -A SHADOWSOCKS_GLO -p tcp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GLO -p tcp -j REDIRECT --to-ports 3333 || return 1
	
	#-----------------------FOR GFWLIST---------------------
	# 创建gfwlist模式 nat rule
	ensure_chain nat SHADOWSOCKS_GFW || return 1
	# {white_static / white_list} 直连
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set white_list dst -j RETURN || return 1
	# {black_static / black_list} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set black_static dst -j REDIRECT --to-ports 3333 || return 1
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set black_list dst -j REDIRECT --to-ports 3333 || return 1
	# {gfwlist} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set gfwlist dst -j REDIRECT --to-ports 3333 || return 1
	# {rotlist} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GFW -p tcp -m set --match-set router dst -j REDIRECT --to-ports 3333 || return 1
	
	#-----------------------FOR CHNMODE---------------------
	# 创建大陆白名单模式nat rule
	ensure_chain nat SHADOWSOCKS_CHN || return 1
	# {black_static / black_list} 代理
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set black_static dst -j REDIRECT --to-ports 3333 || return 1
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set black_list dst -j REDIRECT --to-ports 3333 || return 1
	# {chnlist} 直连
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set chnlist dst -j RETURN || return 1
	# {chnroute} 直连
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set chnroute dst -j RETURN || return 1
	# {white_static / white_list} 直连
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 代理
	append_if_not_exists nat -A SHADOWSOCKS_CHN -p tcp -j REDIRECT --to-ports 3333 || return 1
	
	#-----------------------FOR GAMEMODE---------------------
	# 创建游戏模式nat rule
	ensure_chain nat SHADOWSOCKS_GAM || return 1
	# {black_static / black_list} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set black_static dst -j REDIRECT --to-ports 3333 || return 1
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set black_list dst -j REDIRECT --to-ports 3333 || return 1
	# {chnlist} 直连
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set chnlist dst -j RETURN || return 1
	# {chnroute} 直连
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set chnroute dst -j RETURN || return 1
	# {white_static / white_list} 直连
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 代理
	append_if_not_exists nat -A SHADOWSOCKS_GAM -p tcp -j REDIRECT --to-ports 3333 || return 1
	
	#-----------------------FOR HOMEMODE---------------------
	# 创建回国模式nat rule
	ensure_chain nat SHADOWSOCKS_HOM || return 1
	# {black_static / black_list} 代理
	append_if_not_exists nat -A SHADOWSOCKS_HOM -p tcp -m set --match-set black_static dst -j REDIRECT --to-ports 3333 || return 1
	append_if_not_exists nat -A SHADOWSOCKS_HOM -p tcp -m set --match-set black_list dst -j REDIRECT --to-ports 3333 || return 1
	# {gfwlist} 直连
	append_if_not_exists nat -A SHADOWSOCKS_HOM -p tcp -m set --match-set gfwlist dst -j RETURN || return 1
	# {white_static / white_list} 直连
	append_if_not_exists nat -A SHADOWSOCKS_HOM -p tcp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists nat -A SHADOWSOCKS_HOM -p tcp -m set --match-set white_list dst -j RETURN || return 1

	#-----------------------FOR TPROXY---------------------
	if [ "${mangle}" = "1" ]; then
		load_tproxy
		if ! ip rule show table 310 2>/dev/null | awk '{m=0;t=0;for(i=1;i<NF;i++){if($i=="fwmark"&&$(i+1)~/^0[xX]0*7(\/0[xX][fF][fF][fF][fF][fF][fF][fF][fF])?$/)m=1;if(($i=="lookup"||$i=="table")&&$(i+1)=="310")t=1}if(m&&t){f=1;exit 0}}END{exit(f?0:1)}'; then
			ip rule add fwmark 0x07 table 310 >/dev/null 2>&1 || return 1
		fi
		if ! ip route show table 310 2>/dev/null | awk '{if($1=="local"&&($2=="0.0.0.0/0"||$2=="default")&&$3=="dev"&&$4=="lo"){ok=1;for(i=1;i<NF;i++)if($i=="table"&&$(i+1)!="310")ok=0;if(ok){f=1;exit 0}}}END{exit(f?0:1)}'; then
			ip route add local 0.0.0.0/0 dev lo table 310 >/dev/null 2>&1 || return 1
		fi
	fi

	# 创建游戏模式udp rule
	ensure_chain mangle SHADOWSOCKS

	# IP/cidr/白域名 白名单控制（不go proxy）
	append_if_not_exists mangle -A SHADOWSOCKS -p udp -m set --match-set ignlist dst -j RETURN

	# 创建gfw模式udp rule
	ensure_chain mangle SHADOWSOCKS_GFW || return 1
	if [ "${mangle}" = "1" ]; then
		# {white_static / white_list} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set white_list dst -j RETURN || return 1
		# {black_static / black_list} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set black_static dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set black_list dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		# {gfwlist} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set gfwlist dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		# {rotlist} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GFW -p udp -m set --match-set router dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
	fi

	# 创建白名单模式udp rule
	ensure_chain mangle SHADOWSOCKS_CHN || return 1
	if [ "${mangle}" = "1" ]; then
		# {black_static / black_list} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set black_static dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set black_list dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		# {chnlist} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set chnlist dst -j RETURN || return 1
		# {chnroute} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set chnroute dst -j RETURN || return 1
		# {white_static / white_list} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -m set --match-set white_list dst -j RETURN || return 1
		# {剩余流量} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_CHN -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
	fi

	# 创建游戏模式udp rule
	ensure_chain mangle SHADOWSOCKS_GAM || return 1
	if [ "${mangle}" = "1" ]; then
		# {black_static / black_list} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set black_static dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set black_list dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		# {chnlist} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set chnlist dst -j RETURN || return 1
		# {chnroute} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set chnroute dst -j RETURN || return 1
		# {white_static / white_list} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -m set --match-set white_list dst -j RETURN || return 1
		# {剩余流量} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GAM -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
	fi

	# 创建glo模式udp rule
	ensure_chain mangle SHADOWSOCKS_GLO || return 1
	if [ "${mangle}" = "1" ]; then
		# {white_static / white_list} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_GLO -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_GLO -p udp -m set --match-set white_list dst -j RETURN || return 1
		# {剩余流量} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_GLO -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
	fi

	echo_date "创建xray分流模式专用链，入口策略：$( [ "$(get_shunt_ingress_mode)" = "5" ] && echo 全量引流 || echo 大陆白名单引流 )"
	init_shunt_chain_v4 || return 1

	# 创建回国模式udp rule
	ensure_chain mangle SHADOWSOCKS_HOM || return 1
	if [ "${mangle}" = "1" ]; then
		# {black_static / black_list} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -m set --match-set black_static dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -m set --match-set black_list dst -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
		# {gfwlist} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -m set --match-set gfwlist dst -j RETURN || return 1
		# {white_static / white_list} 直连
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -m set --match-set white_static dst -j RETURN || return 1
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -m set --match-set white_list dst -j RETURN || return 1
		# {剩余流量} 代理
		append_if_not_exists mangle -A SHADOWSOCKS_HOM -p udp -j TPROXY --on-port 3333 --tproxy-mark 0x07 || return 1
	fi
	
	#-----------------------FOR FILTER UDP443---------------------
	# 创建过滤 udp rule
	ensure_chain filter SHADOWSOCKS || return 1

	# {ignlist}不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS -p udp -m set --match-set ignlist dst -j RETURN || return 1

	# 创建gfw模式udp filter rule
	ensure_chain filter SHADOWSOCKS_GFW || return 1
	# {white_static / white_list} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set white_list dst -j RETURN || return 1
	# {black_static / black_list} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set black_static dst -j REJECT --reject-with icmp-port-unreachable || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set black_list dst -j REJECT --reject-with icmp-port-unreachable || return 1
	# {gfwlist} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set gfwlist dst -j REJECT --reject-with icmp-port-unreachable || return 1
	# {rotlist} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GFW -p udp -m set --match-set router dst -j REJECT --reject-with icmp-port-unreachable || return 1

	# 创建白名单模式udp filter rule
	ensure_chain filter SHADOWSOCKS_CHN || return 1
	# {black_static / black_list} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set black_static dst -j REJECT --reject-with icmp-port-unreachable || return 1
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set black_list dst -j REJECT --reject-with icmp-port-unreachable || return 1
	# {chnlist} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set chnlist dst -j RETURN || return 1
	# {chnroute} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set chnroute dst -j RETURN || return 1
	# {white_static / white_list} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_CHN -p udp -j REJECT --reject-with icmp-port-unreachable || return 1

	# 创建游戏模式udp filter rule（与 nat/mangle SHADOWSOCKS_GAM 目的地址判定保持一致）
	ensure_chain filter SHADOWSOCKS_GAM || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set black_static dst -j REJECT --reject-with icmp-port-unreachable || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set black_list dst -j REJECT --reject-with icmp-port-unreachable || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set chnlist dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set chnroute dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -m set --match-set white_list dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GAM -p udp -j REJECT --reject-with icmp-port-unreachable || return 1

	# 创建glo模式udp rule
	ensure_chain filter SHADOWSOCKS_GLO || return 1
	# {white_static / white_list} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GLO -p udp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_GLO -p udp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_GLO -p udp -j REJECT --reject-with icmp-port-unreachable || return 1

	# 创建回国模式udp filter rule
	ensure_chain filter SHADOWSOCKS_HOM || return 1
	# {black_static / black_list} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -m set --match-set black_static dst -j REJECT --reject-with icmp-port-unreachable || return 1
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -m set --match-set black_list dst -j REJECT --reject-with icmp-port-unreachable || return 1
	# {gfwlist} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -m set --match-set gfwlist dst -j RETURN || return 1
	# {white_static / white_list} 不过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -m set --match-set white_static dst -j RETURN || return 1
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -m set --match-set white_list dst -j RETURN || return 1
	# {剩余流量} 过滤udp 443
	append_if_not_exists filter -A SHADOWSOCKS_HOM -p udp -j REJECT --reject-with icmp-port-unreachable || return 1
	
	#-------------------------------------------------------
	# 局域网黑名单（不go proxy）/局域网黑名单（go proxy）
	lan_access_control $1 || return 1

	# Block QUIC(UDP/443) to non-China destinations (HTTP/3) so clients fallback to TCP.
	apply_quic_block || return 1
	
	#-----------------------FOR ROUTER---------------------
	# router itself
	if [ "${ss_basic_mode}" != "6" ];then
		append_if_not_exists nat -A OUTPUT -p tcp -m set --match-set router dst -j REDIRECT --to-ports 3333 || return 1

		# make sure these match go proxy inside router
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists mangle -A OUTPUT -p udp -m set --match-set router dst -m udp --dport 53 -j MARK --set-mark 0x7/0xffffffff || return 1
		fi
	fi
	append_if_not_exists nat -A OUTPUT -p tcp -m mark --mark "$ip_prefix_hex" -j SHADOWSOCKS_EXT || return 1

	# 把最后剩余流量重定向到相应模式的nat表中对应的主模式的链
	local acl_default_mode_runtime="$(resolve_acl_default_mode "$(if [ -n "${acl_nu}" ];then echo 1; else echo 0; fi)")"
	local acl_default_ports_runtime="$(resolve_acl_ports "$(resolve_acl_default_ports_raw)" "${acl_default_mode_runtime}")"
	local acl_default_ports_match="${acl_default_ports_runtime}"
	[ "${acl_default_ports_match}" = "all" ] && acl_default_ports_match=""
	append_if_not_exists nat -A SHADOWSOCKS -p tcp $(factor ${acl_default_ports_match} "-m multiport --dport") -j $(get_action_chain ${acl_default_mode_runtime}) || return 1
	
	append_if_not_exists nat -A SHADOWSOCKS_EXT -p tcp $(factor ${acl_default_ports_match} "-m multiport --dport") -j $(get_action_chain ${acl_default_mode_runtime}) || return 1

	local default_udp_flag=$(get_acl_udp_flag "" "${acl_default_mode_runtime}")
	local default_quic_flag=$(get_acl_quic_flag "" "${acl_default_mode_runtime}" "${default_udp_flag}")
	apply_acl_udp_rule "${acl_default_label}" "" "${acl_default_ports_match}" "${acl_default_mode_runtime}" "${default_udp_flag}" "${default_quic_flag}" || return 1
	
	# 重定所有流量到 SHADOWSOCKS（必须传播关键入口挂载失败）
	KP_NU=$(iptables -nvL PREROUTING -t nat | sed 1,2d | sed -n '/KOOLPROXY/=' | head -n1)
	[ -z "${KP_NU}" ] && KP_NU=0
	INSET_NU=$(expr "${KP_NU}" + 1)
	iptables -t nat -I PREROUTING "${INSET_NU}" -p tcp -j SHADOWSOCKS || return 1
	
	if [ "${mangle}" != "0" ]; then
		append_if_not_exists mangle -A PREROUTING -p udp -j SHADOWSOCKS || return 1
	fi

	# FOR FILTER
	insert_if_not_exists filter -I FORWARD 1 -p udp --dport 443 -j SHADOWSOCKS || return 1
	apply_webrtc_block4 || return 1

	if [ "$ss_basic_dns_hijack" == "1" ]; then
		echo_date "开启DNS劫持功能功能，防止DNS污染..."
		local INSET_NU_DNS=$((${INSET_NU} + 1))
		dns_hijack_control 4 "${INSET_NU_DNS}" || return 1
	else
		echo_date "DNS劫持功能未开启，建议开启！"
	fi

	# QOS开启的情况下
	QOSO=$(iptables -t mangle -S | grep -o QOSO | wc -l)
	RRULE=$(iptables -t mangle -S | grep "A QOSO" | head -n1 | grep RETURN)
	if [ "$QOSO" -gt "1" -a -z "$RRULE" ]; then
		iptables -t mangle -I QOSO0 -m mark --mark "$ip_prefix_hex" -j RETURN
	fi

	start_ipv6_proxy_rules || return 1
	apply_webrtc_block6
}

_start_ipv6_reject_iptables() {
	echo_date "写入ip6tables防泄漏拦截规则（reject，快速回退IPv4）到ipv6 filter表中..."

	resolve_ipv6_default_acl

	echo_date "加载 IPv6 防泄漏规则：【${IPV6_ACL_DEFAULT_LABEL}】【全部端口】模式为：$(get_mode_name "${IPV6_ACL_DEFAULT_MODE}")"

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_ACT || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_ACT >/dev/null 2>&1 || return 1
	if ! append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_ACT -p tcp -j REJECT --reject-with tcp-reset; then
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_ACT -p tcp -j REJECT || return 1
	fi
	if ! append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_ACT -p udp -j REJECT --reject-with icmp6-port-unreachable; then
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_ACT -p udp -j REJECT || return 1
	fi

	ensure_chain6 filter SHADOWSOCKS6_BLOCK || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -m set --match-set ignlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -d fc00::/7 -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -d fe80::/10 -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -d ff00::/8 -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -p icmpv6 -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -p udp -m multiport --dport 123,546:547 -j RETURN || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_GFW || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_GFW >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set black_static6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set black_list6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set gfwlist6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set router6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1

	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GFW -j SHADOWSOCKS6_BLOCK_ACT || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_CHN || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_CHN >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set black_static6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set black_list6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_CHN -j SHADOWSOCKS6_BLOCK_ACT || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_GAM || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_GAM >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set black_static6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set black_list6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GAM -j SHADOWSOCKS6_BLOCK_ACT || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_GLO || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_GLO >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GLO -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GLO -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_GLO -j SHADOWSOCKS6_BLOCK_ACT || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_HOM || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_HOM >/dev/null 2>&1 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -m set --match-set black_static6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -m set --match-set black_list6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -m set --match-set gfwlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_HOM -j SHADOWSOCKS6_BLOCK_ACT || return 1

	ensure_chain6 filter SHADOWSOCKS6_BLOCK_SHU || return 1
	ip6tables -t filter -F SHADOWSOCKS6_BLOCK_SHU >/dev/null 2>&1 || return 1
	if [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ] && [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ]; then
		local ingress_set=""
		for ingress_set in fss_shunt_rule6 fss_shunt_dns_net6; do
			append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set "${ingress_set}" dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
		done
	fi
	if [ "${ss_basic_shunt_ingress_mode:-2}" = "5" ]; then
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -j SHADOWSOCKS6_BLOCK_ACT || return 1
	else
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set black_static6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set black_list6 dst -j SHADOWSOCKS6_BLOCK_ACT || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set chnlist6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set chnroute6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK_SHU -j SHADOWSOCKS6_BLOCK_ACT || return 1
	fi

	local acl_nu="${IPV6_ACL_RULES}"
	if [ -n "${acl_nu}" ]; then
		local acl="" source_rule6="" proxy_mode="" target_chain=""
		for acl in ${acl_nu}
		do
			source_rule6=$(get_acl_source_rule6 ${acl})
			[ -n "${source_rule6}" ] || continue
			proxy_mode=$(eval echo \$ss_acl_mode_${acl})
			target_chain="$(get_action_chain6_block ${proxy_mode})"
			append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK ${source_rule6} -p tcp -$(get_jump_mode ${proxy_mode}) "${target_chain}" || return 1
			append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK ${source_rule6} -p udp -$(get_jump_mode ${proxy_mode}) "${target_chain}" || return 1
		done
	fi

	local default_chain="$(get_action_chain6_block ${IPV6_ACL_DEFAULT_MODE})"
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -p tcp -j "${default_chain}" || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_BLOCK -p udp -j "${default_chain}" || return 1

	if ! ip6tables -t filter -C FORWARD -i br+ -j SHADOWSOCKS6_BLOCK >/dev/null 2>&1; then
		ip6tables -t filter -I FORWARD 1 -i br+ -j SHADOWSOCKS6_BLOCK >/dev/null 2>&1 || return 1
	fi
	return 0
}

_start_ipv6_iptables() {
	echo_date "写入ip6tables规则到ipv6 nat/mangle/filter表中..."

	resolve_ipv6_default_acl

	local ipv6_ports="${IPV6_ACL_DEFAULT_PORTS}"
	if [ "${ipv6_ports}" = "all" ];then
		ipv6_ports=""
		echo_date "加载IPv6默认ACL规则：【${IPV6_ACL_DEFAULT_LABEL}】【全部端口】模式为：$(get_mode_name ${IPV6_ACL_DEFAULT_MODE})"
	else
		echo_date "加载IPv6默认ACL规则：【${IPV6_ACL_DEFAULT_LABEL}】【${ipv6_ports}】模式为：$(get_mode_name ${IPV6_ACL_DEFAULT_MODE})"
	fi
	if [ -n "${IPV6_ACL_SKIP_CIDR}" ];then
		echo_date "IPv6 ACL提示：以下CIDR规则继续仅用于IPv4：${IPV6_ACL_SKIP_CIDR}"
	fi
	if [ -n "${IPV6_ACL_SKIP_IP_MODE}" ];then
		echo_date "IPv6 ACL提示：以下仅IP(CIDR)匹配规则无法确定IPv6来源，继续仅用于IPv4并走IPv6默认规则：${IPV6_ACL_SKIP_IP_MODE}"
	fi
	if [ -n "${IPV6_ACL_SKIP_IP_MAC}" ];then
		echo_date "IPv6 ACL提示：以下IP+MAC规则禁止退化为共享MAC匹配，继续仅用于IPv4并走IPv6默认规则：${IPV6_ACL_SKIP_IP_MAC}"
	fi
	if [ -n "${IPV6_ACL_SKIP_NOMAC}" ];then
		echo_date "IPv6 ACL提示：以下主机未获取到MAC，继续仅用于IPv4：${IPV6_ACL_SKIP_NOMAC}"
	fi
	if [ "${IPV6_ACL_HAS_CUSTOM}" = "1" ] && [ "${IPV6_ACL_ACTIVE_COUNT}" = "0" ];then
		echo_date "IPv6 ACL提示：当前没有可直接用于IPv6的自定义主机规则，全部IPv6流量将按默认规则处理。"
	fi

	#-----------------------FOR NAT TCP---------------------
	ensure_chain6 nat SHADOWSOCKS6 || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6 -p tcp -m set --match-set ignlist6 dst -j RETURN || return 1

	ensure_chain6 nat SHADOWSOCKS6_GLO || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GLO -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GLO -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GLO -p tcp -j REDIRECT --to-ports $(get_tproxy_port6) || return 1

	ensure_chain6 nat SHADOWSOCKS6_GFW || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set black_static6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set black_list6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set gfwlist6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GFW -p tcp -m set --match-set router6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1

	ensure_chain6 nat SHADOWSOCKS6_CHN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set black_static6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set black_list6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_CHN -p tcp -j REDIRECT --to-ports $(get_tproxy_port6) || return 1

	ensure_chain6 nat SHADOWSOCKS6_GAM || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set black_static6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set black_list6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_GAM -p tcp -j REDIRECT --to-ports $(get_tproxy_port6) || return 1

	ensure_chain6 nat SHADOWSOCKS6_HOM || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_HOM -p tcp -m set --match-set black_static6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_HOM -p tcp -m set --match-set black_list6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_HOM -p tcp -m set --match-set gfwlist6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_HOM -p tcp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 nat -A SHADOWSOCKS6_HOM -p tcp -m set --match-set white_list6 dst -j RETURN || return 1

	#-----------------------FOR TPROXY UDP---------------------
	if [ "${mangle}" = "1" ]; then
		load_tproxy
		if ! ip -6 rule show table 310 2>/dev/null | awk '{m=0;t=0;for(i=1;i<NF;i++){if($i=="fwmark"&&$(i+1)~/^0[xX]0*7(\/0[xX][fF][fF][fF][fF][fF][fF][fF][fF])?$/)m=1;if(($i=="lookup"||$i=="table")&&$(i+1)=="310")t=1}if(m&&t){f=1;exit 0}}END{exit(f?0:1)}'; then
			ip -6 rule add fwmark 0x07 table 310 >/dev/null 2>&1 || return 1
		fi
		if ! ip -6 route show table 310 2>/dev/null | awk '{if($1=="local"&&($2=="::/0"||$2=="default")&&$3=="dev"&&$4=="lo"){ok=1;for(i=1;i<NF;i++)if($i=="table"&&$(i+1)!="310")ok=0;if(ok){f=1;exit 0}}}END{exit(f?0:1)}'; then
			ip -6 route add local ::/0 dev lo table 310 >/dev/null 2>&1 || return 1
		fi
	fi

	ensure_chain6 mangle SHADOWSOCKS6 || return 1
	append_if_not_exists6 mangle -A SHADOWSOCKS6 -p udp -m set --match-set ignlist6 dst -j RETURN || return 1

	ensure_chain6 mangle SHADOWSOCKS6_GFW || return 1
	if [ "${mangle}" = "1" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set black_static6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set black_list6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set gfwlist6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GFW -p udp -m set --match-set router6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
	fi

	ensure_chain6 mangle SHADOWSOCKS6_CHN || return 1
	if [ "${mangle}" = "1" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set black_static6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set black_list6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_CHN -p udp -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
	fi

	ensure_chain6 mangle SHADOWSOCKS6_GAM || return 1
	if [ "${mangle}" = "1" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set black_static6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set black_list6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GAM -p udp -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
	fi

	ensure_chain6 mangle SHADOWSOCKS6_GLO || return 1
	if [ "${mangle}" = "1" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GLO -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GLO -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_GLO -p udp -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
	fi

	ensure_chain6 mangle SHADOWSOCKS6_HOM || return 1
	if [ "${mangle}" = "1" ]; then
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -m set --match-set black_static6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -m set --match-set black_list6 dst -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -m set --match-set gfwlist6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -m set --match-set white_static6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -m set --match-set white_list6 dst -j RETURN || return 1
		append_if_not_exists6 mangle -A SHADOWSOCKS6_HOM -p udp -j TPROXY --on-port $(get_tproxy_port6) --tproxy-mark 0x07 || return 1
	fi

	#-----------------------FOR FILTER UDP443---------------------
	ensure_chain6 filter SHADOWSOCKS6 || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6 -p udp -m set --match-set ignlist6 dst -j RETURN || return 1

	ensure_chain6 filter SHADOWSOCKS6_GFW || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set black_static6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set black_list6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set gfwlist6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GFW -p udp -m set --match-set router6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1

	ensure_chain6 filter SHADOWSOCKS6_CHN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set black_static6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set black_list6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_CHN -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1

	ensure_chain6 filter SHADOWSOCKS6_GAM || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set black_static6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set black_list6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set chnlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set chnroute6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GAM -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1

	ensure_chain6 filter SHADOWSOCKS6_GLO || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GLO -p udp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GLO -p udp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_GLO -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1

	echo_date "创建IPv6 xray分流模式专用链，入口策略：$( [ "$(get_shunt_ingress_mode)" = "5" ] && echo 全量引流 || echo 大陆白名单引流 )"
	init_shunt_chain_v6 || return 1

	ensure_chain6 filter SHADOWSOCKS6_HOM || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -m set --match-set black_static6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -m set --match-set black_list6 dst -j REJECT --reject-with icmp6-port-unreachable || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -m set --match-set gfwlist6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -m set --match-set white_static6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -m set --match-set white_list6 dst -j RETURN || return 1
	append_if_not_exists6 filter -A SHADOWSOCKS6_HOM -p udp -j REJECT --reject-with icmp6-port-unreachable || return 1

	local acl_nu="${IPV6_ACL_RULES}"
	if [ -n "${acl_nu}" ];then
		for acl in ${acl_nu}
		do
			eval "ipaddr=\${ss_acl_ip_${acl}:-}"
			source_rule6=""
			acl_desc="${ipaddr}"
			if type resolve_acl_rule_spec >/dev/null 2>&1; then
				resolve_acl_rule_spec "${acl}" || continue
				source_rule6="${ACL_SPEC_RULE6}"
				acl_desc="${ACL_SPEC_DESC:-${ipaddr}}"
			else
				source_rule6=$(get_acl_source_rule6 ${acl})
			fi
			if [ -z "${source_rule6}" ];then
				continue
			fi

			proxy_mode=$(eval echo \$ss_acl_mode_${acl})
			ports=$(resolve_acl_ports "$(eval echo \$ss_acl_port_${acl})" "${proxy_mode}")
			udp_flag=$(get_acl_udp_flag ${acl} ${proxy_mode})
			quic_flag=$(get_acl_quic_flag ${acl} ${proxy_mode} "${udp_flag}")
			if [ "${ports}" = "all" ]; then
				ports=""
				echo_date "加载IPv6 ACL规则：【${acl_desc}】【全部端口】模式为：$(get_mode_name ${proxy_mode})"
			else
				echo_date "加载IPv6 ACL规则：【${acl_desc}】【${ports}】模式为：$(get_mode_name ${proxy_mode})"
			fi

			append_if_not_exists6 nat -A SHADOWSOCKS6 ${source_rule6} -p tcp $(factor ${ports} "-m multiport --dport") -$(get_jump_mode ${proxy_mode}) $(get_action_chain6 ${proxy_mode}) || return 1
			apply_acl_udp_rule6 "${acl_desc}" "${source_rule6}" "${ports}" "${proxy_mode}" "${udp_flag}" "${quic_flag}" || return 1
			apply_acl_quic_filter_rule6 "${acl_desc}" "${source_rule6}" "${proxy_mode}" "${quic_flag}" || return 1
		done
	fi

	local default_udp_flag=$(get_acl_udp_flag "" "${IPV6_ACL_DEFAULT_MODE}")
	local default_quic_flag=$(get_acl_quic_flag "" "${IPV6_ACL_DEFAULT_MODE}" "${default_udp_flag}")
	append_if_not_exists6 nat -A SHADOWSOCKS6 -p tcp $(factor ${ipv6_ports} "-m multiport --dport") -j $(get_action_chain6 ${IPV6_ACL_DEFAULT_MODE}) || return 1
	apply_acl_udp_rule6 "${IPV6_ACL_DEFAULT_LABEL}" "" "${ipv6_ports}" "${IPV6_ACL_DEFAULT_MODE}" "${default_udp_flag}" "${default_quic_flag}" || return 1
	apply_acl_quic_filter_rule6 "${IPV6_ACL_DEFAULT_LABEL}" "" "${IPV6_ACL_DEFAULT_MODE}" "${default_quic_flag}" || return 1

	if ! ip6tables -t nat -C PREROUTING -p tcp -j SHADOWSOCKS6 >/dev/null 2>&1; then
		ip6tables -t nat -I PREROUTING 1 -p tcp -j SHADOWSOCKS6 >/dev/null 2>&1 || return 1
	fi

	if [ "${ss_basic_dns_hijack}" = "1" ]; then
		echo_date "开启IPv6 DNS劫持功能，防止IPv6 DNS污染..."
		dns_hijack_control 6 1 || return 1
	else
		echo_date "IPv6 DNS劫持功能未开启，建议开启！"
	fi

	if [ "${ss_basic_mode}" != "6" ];then
		append_if_not_exists6 nat -A OUTPUT -p tcp -m set --match-set router6 dst -j REDIRECT --to-ports $(get_tproxy_port6) || return 1
		if [ "${mangle}" = "1" ]; then
			append_if_not_exists6 mangle -A OUTPUT -p udp -m set --match-set router6 dst -m udp --dport 53 -j MARK --set-mark 0x7/0xffffffff || return 1
		fi
	fi

	if [ "${mangle}" != "0" ];then
		if ! ip6tables -t mangle -C PREROUTING -p udp -j SHADOWSOCKS6 >/dev/null 2>&1; then
			ip6tables -t mangle -A PREROUTING -p udp -j SHADOWSOCKS6 >/dev/null 2>&1 || return 1
		fi
	fi

	if ! ip6tables -t filter -C FORWARD -p udp --dport 443 -j SHADOWSOCKS6 >/dev/null 2>&1; then
		ip6tables -t filter -I FORWARD 1 -p udp --dport 443 -j SHADOWSOCKS6 >/dev/null 2>&1 || return 1
	fi

	return 0
}

restart_dnsmasq() {
	# 如果是梅林固件，需要将 【Tool - Other Settings  - Advanced Tweaks and Hacks - Wan: Use local caching DNS server as system resolver (default: No)】此处设置为【是】
	# 这将确保固件自身的DNS解析使用127.0.0.1，而不是上游的DNS。否则插件的状态检测将无法解析谷歌，导致状态检测失败。
	local DLC=$(nvram get dns_local_cache)
	if [ "$DLC" == "0" ]; then
		nvram set dns_local_cache=1
		nvram commit
	fi
	# 从梅林刷到官改固件，如果不重置固件，则dns_local_cache将会保留，会导致误判，所以需要改写一次以确保OK
	local _resolv_conf="${FSS_ETC_RESOLV_CONF:-/etc/resolv.conf}"
	local LOCAL_DNS=$(cat "${_resolv_conf}" 2>/dev/null | grep "127.0.0.1")
	if [ -z "$LOCAL_DNS" ]; then
		cat >"${_resolv_conf}" <<-EOF
			nameserver 127.0.0.1
		EOF
	fi
	if [ "${ss_basic_fp_reuse_dnsmasq:-0}" = "1" ] && type fss_fp_dnsmasq_main_sig >/dev/null 2>&1; then
		local _dm_main="" _dm_hosts="" _dm_prev_main="" _dm_prev_hosts=""
		_dm_main="$(fss_fp_dnsmasq_main_sig 2>/dev/null || true)"
		_dm_hosts="$(fss_fp_dnsmasq_hosts_sig 2>/dev/null || true)"
		_dm_prev_main="$(fss_fp_read dnsmasq_main 2>/dev/null || true)"
		_dm_prev_hosts="$(fss_fp_read dnsmasq_hosts 2>/dev/null || true)"
		if fss_fp_matches "${_dm_main}" "${_dm_prev_main}" && fss_fp_dnsmasq_runtime_ok; then
			if fss_fp_matches "${_dm_hosts}" "${_dm_prev_hosts}"; then
				echo_date "[fp-reuse] dnsmasq 主配置与 hosts 未变化且运行正常，跳过重启。"
				return 0
			fi
			if [ -n "${_dm_hosts}" ]; then
				echo_date "[fp-reuse] dnsmasq 主配置未变化，仅 hosts 变更，发送 SIGHUP 重载数据..."
				if killall -HUP dnsmasq >/dev/null 2>&1 && fss_fp_dnsmasq_runtime_ok; then
					fss_fp_publish dnsmasq_hosts "${_dm_hosts}" >/dev/null 2>&1 || true
					return 0
				fi
				echo_date "[fp-reuse] dnsmasq SIGHUP 后核验失败，回退完整重启。"
			fi
		else
			echo_date "[fp-reuse] dnsmasq 未命中复用（原因：$([ -z "${_dm_main}" ] && echo 无签名 || { fss_fp_matches "${_dm_main}" "${_dm_prev_main}" && echo 进程或监听异常 || echo 主配置变化; })），执行重启。"
		fi
	fi
	# Restart dnsmasq
	echo_date "重启dnsmasq服务..."
	local _dm_svc_rc=0
	service restart_dnsmasq >/dev/null 2>&1 || _dm_svc_rc=$?
	if [ "${_dm_svc_rc}" != "0" ]; then
		echo_date "错误：service restart_dnsmasq 执行失败（rc=${_dm_svc_rc}）！"
		type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear dnsmasq_main; fss_fp_clear dnsmasq_hosts; }
		return "${_dm_svc_rc}"
	fi
	local _dm_rc=0
	detect_running_status dnsmasq || _dm_rc=$?
	if [ "${_dm_rc}" != "0" ]; then
		type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear dnsmasq_main; fss_fp_clear dnsmasq_hosts; }
		return "${_dm_rc}"
	fi
	if [ "${ss_basic_fp_reuse_dnsmasq:-0}" = "1" ] && type fss_fp_dnsmasq_main_sig >/dev/null 2>&1; then
		if fss_fp_dnsmasq_runtime_ok "${FSS_DNSMASQ_WAIT_TRIES:-20}"; then
			local _dm_pub_m="" _dm_pub_h=""
			_dm_pub_m="$(fss_fp_dnsmasq_main_sig 2>/dev/null || true)"
			_dm_pub_h="$(fss_fp_dnsmasq_hosts_sig 2>/dev/null || true)"
			[ -n "${_dm_pub_m}" ] && fss_fp_publish dnsmasq_main "${_dm_pub_m}" >/dev/null 2>&1 || true
			[ -n "${_dm_pub_h}" ] && fss_fp_publish dnsmasq_hosts "${_dm_pub_h}" >/dev/null 2>&1 || true
		else
			echo_date "错误：dnsmasq 重启后运行态或 UDP 53 监听核验失败！"
			fss_fp_clear dnsmasq_main
			fss_fp_clear dnsmasq_hosts
			return 1
		fi
	elif type fss_fp_clear >/dev/null 2>&1; then
		fss_fp_clear dnsmasq_main
		fss_fp_clear dnsmasq_hosts
	fi
	return 0
}

load_module() {
	xt=$(lsmod | grep xt_set)
	OS=$(uname -r)
	if [ -f /lib/modules/${OS}/kernel/net/netfilter/xt_set.ko -a -z "$xt" ]; then
		echo_date "加载xt_set.ko内核模块！"
		insmod /lib/modules/${OS}/kernel/net/netfilter/xt_set.ko
	fi
}

# write number into nvram with no commit
read_rules_runtime_numbers_tsv() {
	[ -f "/koolshare/ss/rules/rules.json.js" ] || return 1
	run /koolshare/bin/jq -r '
		def text($v):
			if $v == null then
				""
			elif ($v | type) == "string" then
				$v
			else
				($v | tostring)
			end;
		[
			text(.gfwlist.date),
			text(.chnlist.date),
			text(.chnroute.date),
			text(.gfwlist.count),
			text(.chnroute.count),
			text(.chnroute.count_ip),
			text(.chnlist.count)
		] | join("\u001f")
	' /koolshare/ss/rules/rules.json.js 2>/dev/null
}

write_numbers() {
	IFS="$(printf '\037')" read -r rule_gfw_date rule_chnlist_date rule_chnroute_date rule_gfw_count rule_chnroute_count rule_chnroute_ip_count rule_chnlist_count <<-EOF
	$(read_rules_runtime_numbers_tsv)
	EOF
	nvram set update_gfwlist="${rule_gfw_date}"
	nvram set update_chnlist="${rule_chnlist_date}"
	nvram set update_chnroute="${rule_chnroute_date}"
	nvram set gfwlist_numbers="${rule_gfw_count}"
	nvram set chnroute_numbers="${rule_chnroute_count}"
	nvram set chnroute_ips="${rule_chnroute_ip_count}"
	nvram set chnlist_numbers="${rule_chnlist_count}"
}

remove_ss_reboot_job() {
	if [ -n "$(cru l | grep ss_reboot)" ]; then
		echo_date "【科学上网】：删除插件自动重启定时任务..."
		sed -i '/ss_reboot/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	fi
}

set_ss_reboot_job() {
	if [[ "${ss_reboot_check}" == "0" ]]; then
		remove_ss_reboot_job
	elif [[ "${ss_reboot_check}" == "1" ]]; then
		is_cron_int_range "${ss_basic_time_min}" 0 59 && is_cron_int_range "${ss_basic_time_hour}" 0 23 || { echo_date "【科学上网】：定时重启时间参数非法，跳过设置。"; return 1; }
		echo_date "【科学上网】：设置每天${ss_basic_time_hour}时${ss_basic_time_min}分重启插件..."
		cru a ss_reboot "${ss_basic_time_min} ${ss_basic_time_hour} * * * /bin/sh /koolshare/ss/ssconfig.sh restart"
	elif [[ "${ss_reboot_check}" == "2" ]]; then
		is_cron_int_range "${ss_basic_time_min}" 0 59 && is_cron_int_range "${ss_basic_time_hour}" 0 23 && is_cron_int_range "${ss_basic_week}" 0 7 || { echo_date "【科学上网】：定时重启周计划参数非法，跳过设置。"; return 1; }
		echo_date "【科学上网】：设置每周${ss_basic_week}的${ss_basic_time_hour}时${ss_basic_time_min}分重启插件..."
		cru a ss_reboot "${ss_basic_time_min} ${ss_basic_time_hour} * * ${ss_basic_week} /bin/sh /koolshare/ss/ssconfig.sh restart"
	elif [[ "${ss_reboot_check}" == "3" ]]; then
		is_cron_int_range "${ss_basic_time_min}" 0 59 && is_cron_int_range "${ss_basic_time_hour}" 0 23 && is_cron_int_range "${ss_basic_day}" 1 31 || { echo_date "【科学上网】：定时重启月计划参数非法，跳过设置。"; return 1; }
		echo_date "【科学上网】：设置每月${ss_basic_day}日${ss_basic_time_hour}时${ss_basic_time_min}分重启插件..."
		cru a ss_reboot "${ss_basic_time_min} ${ss_basic_time_hour} ${ss_basic_day} * * /bin/sh /koolshare/ss/ssconfig.sh restart"
	elif [[ "${ss_reboot_check}" == "4" ]]; then
		if [[ "${ss_basic_inter_pre}" == "1" ]]; then
			is_cron_int_range "${ss_basic_inter_min}" 1 59 || { echo_date "【科学上网】：定时重启间隔分钟非法，跳过设置。"; return 1; }
			echo_date "【科学上网】：设置每隔${ss_basic_inter_min}分钟重启插件..."
			cru a ss_reboot "*/${ss_basic_inter_min} * * * * /bin/sh /koolshare/ss/ssconfig.sh restart"
		elif [[ "${ss_basic_inter_pre}" == "2" ]]; then
			is_cron_int_range "${ss_basic_inter_hour}" 1 23 || { echo_date "【科学上网】：定时重启间隔小时非法，跳过设置。"; return 1; }
			echo_date "【科学上网】：设置每隔${ss_basic_inter_hour}小时重启插件..."
			cru a ss_reboot "0 */${ss_basic_inter_hour} * * * /bin/sh /koolshare/ss/ssconfig.sh restart"
		elif [[ "${ss_basic_inter_pre}" == "3" ]]; then
			is_cron_int_range "${ss_basic_time_min}" 0 59 && is_cron_int_range "${ss_basic_time_hour}" 0 23 && is_cron_int_range "${ss_basic_inter_day}" 1 31 || { echo_date "【科学上网】：定时重启间隔天参数非法，跳过设置。"; return 1; }
			echo_date "【科学上网】：设置每隔${ss_basic_inter_day}天${ss_basic_inter_hour}小时${ss_basic_time_min}分钟重启插件..."
			cru a ss_reboot "${ss_basic_time_min} ${ss_basic_time_hour} */${ss_basic_inter_day} * * /bin/sh /koolshare/ss/ssconfig.sh restart"
		fi
	elif [[ "${ss_reboot_check}" == "5" ]]; then
		check_custom_time=$(printf '%s' "${ss_basic_custom}" | base64_decode)
		is_cron_int_range "${ss_basic_time_min}" 0 59 && is_cron_hour_csv "${check_custom_time}" || { echo_date "【科学上网】：自定义定时重启时间参数非法，跳过设置。"; return 1; }
		echo_date "【科学上网】：设置每天${check_custom_time}时的${ss_basic_time_min}分重启插件..."
		cru a ss_reboot "${ss_basic_time_min} ${check_custom_time} * * * /bin/sh /koolshare/ss/ssconfig.sh restart"
	fi
}

remove_ss_trigger_job() {
	if [ -n "$(cru l | grep ss_tri_check)" ]; then
		sed -i '/ss_tri_check/d' /var/spool/cron/crontabs/* >/dev/null 2>&1
	fi
}

ss_post_start() {
	# 在SS插件启动成功后触发脚本
	local i
	mkdir -p /koolshare/ss/postscripts && cd /koolshare/ss/postscripts
	for i in $(find ./ -name 'P*' | sort); do
		trap "" INT QUIT TSTP EXIT
		echo_date ------------- 【科学上网】 启动后触发脚本: $i -------------
		if [ -r "$i" ]; then
			$i start
		fi
		echo_date ----------------- 触发脚本: $i 运行完毕 -----------------
	done
}

ss_pre_stop() {
	# 在SS插件关闭前触发脚本
	local i
	mkdir -p /koolshare/ss/postscripts && cd /koolshare/ss/postscripts
	for i in $(find ./ -name 'P*' | sort -r); do
		trap "" INT QUIT TSTP EXIT
		echo_date ------------- 【科学上网】 关闭前触发脚本: $i ------------
		if [ -r "$i" ]; then
			$i stop
		fi
		echo_date ----------------- 触发脚本: $i 运行完毕 -----------------
	done
}

stop_status_kill_pid_list() {
	local label="$1"
	local pids_raw="$2"
	local signal="${3:--9}"
	local pids=""
	pids="$(printf '%s\n' "${pids_raw}" | tr ' ' '\n' | sed '/^$/d' | awk '!seen[$0]++')" || pids=""
	[ -n "${pids}" ] || return 1
	echo_date "关闭${label}..."
	printf '%s\n' "${pids}" | while IFS= read -r pid
	do
		[ -n "${pid}" ] || continue
		kill "${signal}" "${pid}" >/dev/null 2>&1
	done
	return 0
}

stop_status_kill_pidfile() {
	local label="$1"
	local pidfile="$2"
	[ -f "${pidfile}" ] || return 1
	local pid=""
	pid="$(cat "${pidfile}" 2>/dev/null)"
	[ -n "${pid}" ] || return 1
	kill -0 "${pid}" >/dev/null 2>&1 || return 1
	echo_date "关闭${label}..."
	start-stop-daemon -K -q -p "${pidfile}" >/dev/null 2>&1
	return 0
}

stop_status() {
	local status_tool_bin="/koolshare/bin/status-tool"
	local status_daemon_pidfile="/var/run/status-tool.pid"
	local status_serve_pidfile="/var/run/status-tool-serve.pid"
	local status_daemon_state="/tmp/upload/ss_status_daemon.json"
	local status_daemon_legacy="/tmp/upload/ss_status_front.txt"
	local status_serve_socket="/tmp/status-tool.sock"
	local status_serve_args_file="/tmp/status-tool-serve.args"
	local status_ws_lock_dir="/tmp/fancyss_status_ws.lock"
	local status_http_lock_dir="/tmp/fancyss_status_http.lock"
	local pids=""

	pids="$(pidof ss_status_main.sh 2>/dev/null)"
	stop_status_kill_pid_list "状态检测主脚本" "${pids}" "-9" || {
		pids="$(ps w | grep -F "sh /koolshare/scripts/ss_status_main.sh" | grep -v grep | awk '{print $1}')"
		stop_status_kill_pid_list "状态检测主脚本" "${pids}" "-9" || true
	}

	pids="$(pidof ss_status.sh 2>/dev/null)"
	stop_status_kill_pid_list "状态检测前端脚本" "${pids}" "-9" || {
		pids="$(ps w | grep -F "sh /koolshare/scripts/ss_status.sh" | grep -v grep | awk '{print $1}')"
		stop_status_kill_pid_list "状态检测前端脚本" "${pids}" "-9" || true
	}

	if pidof curl-status >/dev/null 2>&1; then
		echo_date "关闭curl-status进程..."
		killall curl-status >/dev/null 2>&1
	fi

	if pidof statusctl >/dev/null 2>&1; then
		echo_date "关闭statusctl进程..."
		killall statusctl >/dev/null 2>&1
	fi

	pids="$(ps w | grep -F "/tmp/upload/ssf_status.stream" | grep -v grep | awk '{print $1}')"
	stop_status_kill_pid_list "国外状态详情流tail进程" "${pids}" "-15" || true

	pids="$(ps w | grep -F "/tmp/upload/ssc_status.stream" | grep -v grep | awk '{print $1}')"
	stop_status_kill_pid_list "状态详情流tail进程" "${pids}" "-15" || true

	pids="$(ps w | grep -F "sh /koolshare/scripts/ss_status_ws.sh" | grep -v grep | awk '{print $1}')"
	stop_status_kill_pid_list "状态详情流脚本" "${pids}" "-15" || true

	stop_status_kill_pidfile "status-tool daemon进程" "${status_daemon_pidfile}" || true
	stop_status_kill_pidfile "status-tool serve进程" "${status_serve_pidfile}" || true

	pids="$(ps w | grep -E '(^| )(/koolshare/bin/status-tool|/tmp/status-tool-serve) (daemon|serve|fancyss)( |$)' | grep -v grep | awk '{print $1}')"
	stop_status_kill_pid_list "status-tool残留进程" "${pids}" "-15" || true

	rm -f "${status_daemon_pidfile}" "${status_serve_pidfile}" "${status_daemon_state}" "${status_daemon_legacy}" "${status_serve_socket}" "${status_serve_args_file}" >/dev/null 2>&1
	rm -rf "${status_ws_lock_dir}" >/dev/null 2>&1
	rm -rf "${status_http_lock_dir}" >/dev/null 2>&1
	rm -rf /tmp/upload/ss_status.txt
}

detect_ip(){
	local SUBJECT=$1
	local TIMEOUT=$2
	local METHOD=$3
	local CURL_IP_FLAG="-4"
	[ -z "${TIMEOUT}" ] && TIMEOUT="3"

	if [ "${METHOD}" == "1" ] && [ "$(ipv6_proxy_runtime_mode)" = "tproxy" ]; then
		CURL_IP_FLAG=""
	fi

	if [ "${METHOD}" == "0" ];then
		# 检测国内ip
		local IP=$(run curl-fancyss ${CURL_IP_FLAG} -s -m ${TIMEOUT} ${SUBJECT} 2>&1 | grep -Eo "([0-9]{1,3}[\.]){3}[0-9]{1,3}" | grep -v "Terminated")
	elif [ "${METHOD}" == "1" ];then
		# 检测代理ip
		local SOCKS5_OPEN=$(fss_socks5_open_bin 2>/dev/null)
		if [ -n "${SOCKS5_OPEN}" ];then
			local IP=$(run curl-fancyss ${CURL_IP_FLAG} -s -x socks5h://127.0.0.1:23456 -m ${TIMEOUT} ${SUBJECT} 2>&1 | grep -v "Terminated")
		else
			local IP=$(run curl-fancyss ${CURL_IP_FLAG} -s -m  ${TIMEOUT} ${SUBJECT} 2>&1 | grep -v "Terminated")
		fi
	fi

	local IP=$(__valid_ip $IP)
	echo ${IP}
}

check_frn_public_ip(){
	echo_date "开始代理出口ip检测..."

	local SOCKS5_OPEN=$(fss_socks5_open_bin 2>/dev/null)
	if [ -n "${SOCKS5_OPEN}" ];then
		echo_date "检测方式1：socks5"
	else
		echo_date "检测方式2：透明代理"
	fi
	
	if [ -z "${REMOTE_IP_FRN}" ];then
		REMOTE_IP_FRN_SRC="http://ip.sb"
		REMOTE_IP_FRN=$(detect_ip "${REMOTE_IP_FRN_SRC}" 5 1)
	fi
	
	if [ -z "${REMOTE_IP_FRN}" ];then
		REMOTE_IP_FRN_SRC="https://icanhazip.com/"
		REMOTE_IP_FRN=$(detect_ip "${REMOTE_IP_FRN_SRC}" 3 1)
	fi
	
	if [ -z "${REMOTE_IP_FRN}" ];then
		REMOTE_IP_FRN_SRC="https://ipecho.net/plain"
		REMOTE_IP_FRN=$(detect_ip "${REMOTE_IP_FRN_SRC}" 4 1)
	fi

	if [ -n "${REMOTE_IP_FRN}" ];then
		__valid_ip46 ${REMOTE_IP_FRN}
		if [ "$?" == "0" ]; then
			# ipv4
			ipset test chnroute ${REMOTE_IP_FRN} >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 国外ip
				echo_date "代理服务器出口地址：${REMOTE_IP_FRN}，属地：海外，来源：${REMOTE_IP_FRN_SRC}"
			else
				# 国内ip
				echo_date "代理服务器出口地址：${REMOTE_IP_FRN}，属地：大陆，来源：${REMOTE_IP_FRN_SRC}"
			fi
		elif [ "$?" == "1" ]; then
			# ipv6
			echo_date "代理服务器出口地址：${REMOTE_IP_FRN}，来源：${REMOTE_IP_FRN_SRC}"
		fi
	else
		echo_date "代理服务器出口地址检测失败！可能是以下原因："
		echo_date "---------------------------------------------------------"
		echo_date "1. 节点失效，请尝试更新订阅、更换节点"
		echo_date "2. 节点延迟较高，请尝试更换低延迟节点"
		if [ "${FDNS_OK_FLAG}" != "1" ];then
			echo_date "3. DNS解析失效，请尝试更换DNS方案"
		fi
		echo_date "插件将会继续运行，但是不保证代理工作正常！"
		echo_date "---------------------------------------------------------"
		# close_in_five flag
	fi


	# 检测节点解析结果
	if [ -z "${CURRENT_NODE_SERVER_RESOLVED_IP}" ] && [ -n "${ss_basic_server_orig}" ] && [ -n "$(is_domain "${ss_basic_server_orig}")" ]; then
		refresh_current_node_server_ip_runtime >/dev/null 2>&1 || true
	fi
	if [ -n "${CURRENT_NODE_SERVER_RESOLVED_IP}" ]; then
		__valid_ip46 "${CURRENT_NODE_SERVER_RESOLVED_IP}"
		if [ "$?" == "0" ]; then
			# ipv4
			ipset test chnroute ${CURRENT_NODE_SERVER_RESOLVED_IP} >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 国外ip
				ss_real_server_ip="${CURRENT_NODE_SERVER_RESOLVED_IP}"
				echo_date "节点服务器解析地址：${CURRENT_NODE_SERVER_RESOLVED_IP}，属地：海外，来源：${ss_basic_server_orig}"
			else
				# 国内ip
				ss_real_server_ip=""
				echo_date "节点服务器解析地址：${CURRENT_NODE_SERVER_RESOLVED_IP}，属地：大陆，来源：${ss_basic_server_orig}"
			fi
		elif [ "$?" == "1" ]; then
			# ipv6
			ipset test chnroute6 ${CURRENT_NODE_SERVER_RESOLVED_IP} >/dev/null 2>&1
			if [ "$?" != "0" ]; then
				# 国外ip
				ss_real_server_ip="${CURRENT_NODE_SERVER_RESOLVED_IP}"
				echo_date "节点服务器解析地址：${CURRENT_NODE_SERVER_RESOLVED_IP}，属地：海外，来源：${ss_basic_server_orig}"
			else
				# 国内ip
				ss_real_server_ip=""
				echo_date "节点服务器解析地址：${CURRENT_NODE_SERVER_RESOLVED_IP}，属地：大陆，来源：${ss_basic_server_orig}"
			fi
		fi
	fi
}

finish_start(){
	# get foreign ip
	if [ "${ss_basic_nofrnipcheck}" != "1" ];then
		echo_date "---------------------------------------------------------"
		echo_date "所有服务和规则加载完毕，运行一些检测..."
		check_frn_public_ip
	fi
}

check_status() {
	dbus remove ss_basic_wait
	if [ "$ss_failover_enable" == "1" ]; then
		sh /koolshare/scripts/ss_status_daemon.sh restart >/dev/null 2>&1
		echo "=========================================== start/restart ==========================================" >>/tmp/upload/ssf_status.txt
		echo "=========================================== start/restart ==========================================" >>/tmp/upload/ssc_status.txt
		sh /koolshare/scripts/ss_status_main.sh >/dev/null 2>&1 &
	else
		sh /koolshare/scripts/ss_status_daemon.sh restart >/dev/null 2>&1
	fi

	(
		# 对一些域名进行预解析，如果本地有解析缓存，解析没有走路由器，则ipset没有写入导致无法走代理，所以一些域名可以预解析一次
		run_bg dnsclient -46 -t 5 -i 2 @127.0.0.1 openai.com
		run_bg dnsclient -46 -t 5 -i 2 @127.0.0.1 chat.openai.com
		run_bg dnsclient -46 -t 5 -i 2 @127.0.0.1 stun.syncthing.net
	)&

}

disable_ss() {
	type stop_ipv6_delayed_recovery >/dev/null 2>&1 && stop_ipv6_delayed_recovery
	type clear_ipv6_runtime_state >/dev/null 2>&1 && clear_ipv6_runtime_state
	type fss_fp_clear_all >/dev/null 2>&1 && fss_fp_clear_all
	rm -f "${FIREWALL_PROFILE}" "${RUNTIME_NODE_PROFILE}" "${FSS_SHUNT_DNS_READY_FILE}" "${FSS_LAST_WAN_IP_FILE}" "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending"
	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	echo_date
	echo_date ------------------------- 关闭【科学上网】 -----------------------------
	ss_pre_stop
	set_skin
	dbus remove ss_basic_server_ip
	stop_status
	stop_ws
	kill_process
	remove_ss_trigger_job
	remove_ss_reboot_job
	restore_conf
	ss_basic_fp_reuse_dnsmasq="0" restart_dnsmasq
	local guard_try=0
	local guard_removed=0
	while [ "${guard_try}" -lt 3 ]; do
		if remove_fail_closed_guard; then
			guard_removed=1
			break
		fi
		guard_try=$((guard_try + 1))
		sleep 1
	done
	if [ "${guard_removed}" != "1" ]; then
		echo_date "错误：关闭插件时卸载 Fail-Closed 保护链失败！为避免清空 ipset 后残留保护链锁死全部流量，已中止清理 ipset，请检查 iptables 状态。"
		return 1
	fi
	flush_iptables
	flush_ipset
	kill_cron_job
	rm -rf /tmp/upload/fancyss_node_name.txt
	dbus remove ss_basic_tri_reboot_time
	dbus remove ss_basic_server_resolv
	dbus remove ss_basic_server_resolv_user
	dbus remove ss_basic_lastru
	dbus set ss_basic_status="0"
	echo_date ------------------------ 【科学上网】已关闭 ----------------------------
}

# Verify the write before callbacks or a delayed watcher can observe a cold service.
record_running_status() {
	local attempt="" actual=""
	for attempt in 1 2; do
		if dbus set ss_basic_status=1 && actual="$(dbus get ss_basic_status)" && [ "${actual}" = 1 ]; then
			ss_basic_status=1
			rm -f "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending"
			return 0
		fi
	done
	return 1
}

apply_ss() {
	local rollback_node="${1:-}"
	local force_xray_process_restart="${2:-0}"
	local shunt_hot_restart="0"
	local shunt_prev_xray_json=""
	local FSS_FAIL_CLOSED_RESTART="0"
	local state_rc=0

	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	echo_date
	# Check before stopping a working proxy or touching its firewall.
	fss_base_load_current_node_env || {
		echo_date "当前节点配置加载失败，中止启动。"
		return 1
	}
	refresh_runtime_context
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && {
		{ [ "${ss_basic_proxy_ipv6_outbound:-follow}" != "follow" ] &&
			{ [ "${ss_basic_proxy_ipv6_outbound}" != "direct" ] || [ "${ss_basic_mode}" = "7" ]; }; } ||
		{ type ipv6_proxy_has_rule_policy >/dev/null 2>&1 && ipv6_proxy_has_rule_policy; }
	} && ! ip6tables -t filter -L FORWARD >/dev/null 2>&1; then
		echo_date "IPv6 filter 表不可用，保留当前服务和出口配置，中止启动。"
		return 1
	fi
	if type validate_chain_proxy_preflight >/dev/null 2>&1 && ! validate_chain_proxy_preflight; then
		echo_date "链式代理预检未通过，保留当前服务和防火墙状态，中止启动。"
		return 1
	fi
	# Rollback is already under the switch lock and guard. A broken state
	# directory cannot be allowed to strand an uncommitted candidate.
	if [ -n "${rollback_node}" ]; then
		[ "${ssconf_basic_node}" = "${rollback_node}" ] || return 1
		ss_basic_status=1
	elif [ -z "${FSS_FAILOVER_TARGET_NODE:-}" ] && ! preflight_ipv6_runtime_state; then
		echo_date "错误：IPv6 状态目录不可写或无法替换文件，保留现有服务和防火墙。"
		return 1
	fi
	# DNS-only refreshes keep the installed firewall and its readiness marker.
	if ! rm -f "${FSS_SHUNT_DNS_READY_FILE}"; then
		echo_date "错误：无法重置分流 IPv6 DNS 引流状态。"
		return 1
	fi
	type stop_ipv6_delayed_recovery >/dev/null 2>&1 && stop_ipv6_delayed_recovery
	local _fp_defer_kill="0"
	local _fp_proxy_killed="0"
	local FSS_FP_DEFER_DNS_KILL="0"
	if [ "${ss_basic_status}" = 1 ] || [ -f "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending" ]; then
		ss_basic_status=1
		FSS_FAIL_CLOSED_RESTART="1"
		if [ -z "${rollback_node}" ] && [ "${force_xray_process_restart}" != "1" ] && shunt_hot_restart_eligible; then
			shunt_prev_xray_json="/tmp/fss_shunt_prev_xray.json.$$"
			cp -f /koolshare/ss/xray.json "${shunt_prev_xray_json}" >/dev/null 2>&1 || shunt_prev_xray_json=""
			if [ -s "${shunt_prev_xray_json}" ]; then
				shunt_hot_restart="1"
				echo_date "[hot-reload] 检测到 xray 分流热重载已启用，将在新配置生成后判断是否可保留当前 xray 进程。"
			fi
		fi
		local _fp_has_cfg_helper="0"
		if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_type}" = "0" ] && [ "${ss_basic_ss_obfs}" = "tls" ]; then
			_fp_has_cfg_helper="1"
		fi
		if [ -z "${rollback_node}" ] && [ "${force_xray_process_restart}" != "1" ] && [ "${_fp_has_cfg_helper}" != "1" ] && { [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] || [ "${ss_basic_fp_reuse_airport_dns:-0}" = "1" ]; }; then
			_fp_defer_kill="1"
			FSS_FP_DEFER_DNS_KILL="1"
		fi
		echo_date ------------------------- 重启【科学上网】 -----------------------------
		echo_date "🛡️ 启用 Fail-Closed 无泄漏重启：重启期间保留现有防火墙劫持与 DNS 分流，避免出口 IP 直连泄漏。"
		ss_pre_stop
		stop_status
		if [ "${shunt_hot_restart}" != "1" ] && [ "${_fp_defer_kill}" != "1" ]; then
			kill_process
		fi
		remove_ss_trigger_job
		remove_ss_reboot_job
		kill_cron_job
	fi
	# pre-start
	echo_date ------------------------- 启动【科学上网】 -----------------------------
	# start
	FSS_SKIP_XRAY_PORT_CLEANUP=""
	FSS_SKIP_DNS_PORT_CLEANUP="0"
	[ "${shunt_hot_restart}" = "1" ] && FSS_SKIP_XRAY_PORT_CLEANUP="1"
	[ "${_fp_defer_kill}" = "1" ] && [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && FSS_SKIP_XRAY_PORT_CLEANUP="1"
	[ "${_fp_defer_kill}" = "1" ] && [ "${ss_basic_fp_reuse_airport_dns:-0}" = "1" ] && FSS_SKIP_DNS_PORT_CLEANUP="1"
	prepare_system || return 1
	resolv_server_ip
	if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
		add_current_server_ip_to_ignlist "${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}"
	fi
	load_module
	creat_ipset || return 1
	create_dnsmasq_conf
	add_white_black || return 1
	# 生成代理主程序配置
	if [ "${ss_basic_mode}" = "7" ]; then
		creat_shunt_json
		if ! prepare_shunt_ipv6_ingress; then
			echo_date "错误：无法准备分流 IPv6 引流规则。"
			close_in_five flag
		fi
	else
		[ "${ss_basic_type}" = "0" ] && creat_xray_ss_json
		[ "${ss_basic_type}" = "1" ] && creat_ssr_json
		[ "${ss_basic_type}" = "3" ] && creat_vmess_json
		[ "${ss_basic_type}" = "4" ] && creat_vless_json
		[ "${ss_basic_type}" = "5" ] && creat_trojan_json
		[ "${ss_basic_type}" = "8" ] && creat_hy2_json
	fi
	if [ -n "${FSS_IPV6_EXIT_SERVER_ADDR:-}" ] || [ -s "${FSS_SHUNT_RUNTIME_IPV6_FILE:-}" ]; then
		add_wan_bypass_ips_to_ignlist
	elif [ -n "${FSS_CHAIN_EXTRA_BYPASS_IPS:-}" ]; then
		add_wan_bypass_ips_to_ignlist
	fi

	# kill_process also stops DNS. Decide whether to keep Xray before
	# bootstrapping the resolver for a domain-based node.
	if [ "${shunt_hot_restart}" = "1" ]; then
		local _shunt_ports_ok="1"
		if type fss_fp_xray_ports_ok >/dev/null 2>&1; then
			fss_fp_xray_ports_ok || _shunt_ports_ok="0"
		fi
		if [ "${_shunt_ports_ok}" = "1" ] && shunt_configs_equivalent "${shunt_prev_xray_json}" "/koolshare/ss/xray.json"; then
			echo_date "[hot-reload] 检测到 xray 配置未变化，保留当前 xray 进程并复用已有运行时统计。"
		else
			if [ "${_shunt_ports_ok}" != "1" ]; then
				echo_date "[hot-reload] 检测到 xray 运行态或透明代理端口监听异常，回退为重启 xray 主进程。"
			else
				echo_date "[hot-reload] 检测到 xray 配置已变化，回退为重启 xray 主进程。"
			fi
			shunt_hot_restart="0"
			FSS_SKIP_XRAY_PORT_CLEANUP=""
			if [ "${_fp_defer_kill}" = "1" ] && [ "${ss_basic_fp_reuse_airport_dns:-0}" = "1" ]; then
				kill_proxy_only
				_fp_proxy_killed="1"
			else
				kill_process
				_fp_defer_kill="0"
				FSS_FP_DEFER_DNS_KILL="0"
			fi
		fi
	fi

	local bootstrap_dns_first="0"
	if should_bootstrap_dns_before_proxy; then
		bootstrap_dns_first="1"
		restart_dnsmasq || close_in_five flag
		start_dns_x || close_in_five flag
		if ! refresh_current_node_server_ip_runtime; then
			if node_domain_ipv4_only_enabled; then
				echo_date "⚠️节点服务器域名【${ss_basic_server_orig}】启用了「节点域名仅解析 IPv4」，当前未解析到 IPv4(A) 记录，拒绝回退 IPv6 或直连，请检查节点域名 A 记录与直连 DNS 上游。"
			else
				echo_date "节点服务器域名运行时解析失败，将继续启动代理主程序，并等待客户端后续自行解析。"
			fi
		elif [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
			add_current_server_ip_to_ignlist "${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}"
		fi
	fi

	# 开启代理主程序
	local _fp_reuse_xray_live="0"
	local _fp_x_conf="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
	if [ "${shunt_hot_restart}" != "1" ] && [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && [ "${force_xray_process_restart:-0}" != "1" ] && type fss_fp_xray_input_sig >/dev/null 2>&1; then
		if [ "${ss_basic_mode}" = "7" ] || [ "${ss_basic_type}" = "0" ] || [ "${ss_basic_type}" = "3" ] || [ "${ss_basic_type}" = "4" ] || [ "${ss_basic_type}" = "5" ] || [ "${ss_basic_type}" = "8" ]; then
			local _fp_x_cand="" _fp_x_prev=""
			_fp_x_cand="$(fss_fp_xray_input_sig "${_fp_x_conf}" 2>/dev/null || true)"
			_fp_x_prev="$(fss_fp_read xray 2>/dev/null || true)"
			if fss_fp_matches "${_fp_x_cand}" "${_fp_x_prev}" && fss_fp_xray_runtime_ok "${_fp_x_conf}"; then
				_fp_reuse_xray_live="1"
				echo_date "[fp-reuse] Xray 输入签名命中且运行态与监听一致，跳过重启。"
			else
				echo_date "[fp-reuse] Xray 未命中复用（原因：$([ -z "${_fp_x_cand}" ] && echo 无签名 || { fss_fp_matches "${_fp_x_cand}" "${_fp_x_prev}" && echo 进程或配置不一致 || echo 输入变化; })），执行重启。"
			fi
		fi
	fi
	if [ "${ss_basic_mode}" = "7" ]; then
		if [ "${shunt_hot_restart}" = "1" ]; then
			type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
		elif [ "${_fp_reuse_xray_live}" != "1" ]; then
			[ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }
			start_xray || return 1
		fi
	else
		case "${ss_basic_type}" in
		0|3|4)
			if [ "${_fp_reuse_xray_live}" != "1" ]; then
				[ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }
				start_xray || return 1
			fi
			;;
		1) type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray; [ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }; start_ssr_redir ;;
		5)
			if [ "${_fp_reuse_xray_live}" != "1" ]; then
				[ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }
				start_trojan || return 1
			fi
			;;
		6) type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray; [ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }; start_naive ;;
		7) type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray; [ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }; start_tuic ;;
		8)
			if [ "${_fp_reuse_xray_live}" != "1" ]; then
				[ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }
				start_hy2 || return 1
			fi
			;;
		9) type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray; [ "${_fp_defer_kill}" = "1" ] && [ "${_fp_proxy_killed}" != "1" ] && { kill_proxy_only; _fp_proxy_killed="1"; }; start_anytls ;;
		esac
	fi

	if [ "${bootstrap_dns_first}" != "1" ]; then
		restart_dnsmasq || close_in_five flag
		start_dns_x || close_in_five flag
	fi

	get_proxy_server_ip
	if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
		# 先在 filter/FORWARD 顶部挂载 FSS_FC_GUARD（及 IPv6 FSS_FC_GUARD6），挂载或原子重建 ignlist 失败则严禁继续 flush_iptables
		if ! install_fail_closed_guard; then
			echo_date "错误：安装 Fail-Closed 保护链失败，中止规则替换以保留既有防火墙拦截状态。"
			close_in_five flag
		fi
		if ! reconcile_fail_closed_ipsets; then
			echo_date "错误：原子重建 ignlist 失败，保留 Fail-Closed 保护链并中止规则替换。"
			close_in_five flag
		fi
		if [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ] && ! commit_shunt_ipv6_ingress; then
			echo_date "错误：无法启用分流 IPv6 引流规则。"
			close_in_five flag
		fi
		local _apply_batch_done="0"
		if type fss_fw_batch_restore_enabled >/dev/null 2>&1 && fss_fw_batch_restore_enabled; then
			local _apply_batch_rc=2
			fss_fw_batch_apply
			_apply_batch_rc=$?
			if [ "${_apply_batch_rc}" = "0" ]; then
				firewall_profile > "${FIREWALL_PROFILE}" 2>/dev/null || true
				_apply_batch_done="1"
			elif [ "${_apply_batch_rc}" = "1" ]; then
				echo_date "错误：批量提交防火墙失败，保留 Fail-Closed 保护链（FSS_FC_GUARD/FSS_FC_GUARD6）；请执行 /koolshare/ss/ssconfig.sh restart 或关闭插件恢复。"
				close_in_five flag
				return 1
			fi
		fi
		if [ "${_apply_batch_done}" != "1" ]; then
			flush_iptables
			load_iptables || return 1
		fi
	else
		if [ "${FSS_SHUNT_IPV6_INGRESS_ACTIVE:-}" = "1" ] && ! commit_shunt_ipv6_ingress; then
			echo_date "错误：无法启用分流 IPv6 引流规则。"
			close_in_five flag
		fi
		load_iptables || return 1
	fi
	if [ "${FSS_FAIL_CLOSED_RESTART}" = "1" ]; then
		if [ -n "${rollback_node}" ] && { [ "${ssconf_basic_node}" != "${rollback_node}" ] ||
			[ -z "$(fss_socks5_open_bin 2>/dev/null)" ]; }; then
			echo_date "[failover] 原节点或代理监听未恢复，保留保护链。"
			return 1
		fi
		if ! verify_proxy_ingress_rules; then
			echo_date "错误：未检测到透明代理 PREROUTING 入口跳转，保留 Fail-Closed 保护链不予卸载！"
			close_in_five flag
		fi
		if type verify_tproxy_policy_routes >/dev/null 2>&1 && ! verify_tproxy_policy_routes; then
			echo_date "错误：未检测到有效 TPROXY 策略路由（table 310），保留 Fail-Closed 保护链不予卸载！"
			close_in_five flag
		fi
		if type verify_disabled_ipv6_cleaned >/dev/null 2>&1 && ! verify_disabled_ipv6_cleaned; then
			echo_date "错误：已关闭的 IPv6 代理仍有残留规则或无法确认清理，保留 Fail-Closed 保护链不予卸载！"
			close_in_five flag
		fi
		if type fss_fw_cleanup_unused_policy_routes >/dev/null 2>&1 && ! fss_fw_cleanup_unused_policy_routes; then
			echo_date "错误：清理冗余 TPROXY 策略路由（table 310）失败，保留 Fail-Closed 保护链不予卸载！"
			close_in_five flag
		fi
		if ! remove_fail_closed_guard; then
			echo_date "警告：卸载临时 Fail-Closed 保护链失败，检测到残留规则！"
			close_in_five flag
		fi
	fi
	# The firewall and processes are live. Restore supervision and scheduled
	# jobs even if publication fails, without announcing a successful start.
	if ! record_running_status; then
		echo_date "错误：无法确认服务运行状态，保留监控与防火墙。"
		printf '%s\n' 1 > "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending" ||
			echo_date "错误：无法记录待恢复状态。"
		state_rc=1
	else
		type write_runtime_node_profile >/dev/null 2>&1 && write_runtime_node_profile
	fi
	# Keep a waiting generation recoverable during DBus outages. Never
	# publish a new ready state if the service status could not be committed.
	if [ "${state_rc}" = 0 ] || [ "${FSS_IPV6_WAIT_STATE:-}" = waiting ]; then
		publish_ipv6_runtime_state || state_rc=1
	else
		clear_ipv6_runtime_state
	fi
	if [ "${state_rc}" = 0 ] && [ "${FSS_SHUNT_DNS_FILTER_ACTIVE:-}" = 1 ] &&
		! touch "${FSS_SHUNT_DNS_READY_FILE}"; then
		echo_date "错误：无法启用分流 IPv6 DNS 引流，保留监控与防火墙。"
		rm -f "${FSS_SHUNT_DNS_READY_FILE}"
		# Keep an existing WAN waiter. Otherwise let the bounded recovery
		# task retry the full DNS/firewall handoff, without reporting ready.
		if [ "${FSS_IPV6_WAIT_STATE:-}" != waiting ]; then
			FSS_IPV6_WAIT_STATE=waiting
			FSS_IPV6_WAIT_REASON=dns_not_ready
			publish_ipv6_runtime_state || clear_ipv6_runtime_state
		fi
		state_rc=1
	fi
	#restart_dnsmasq
	auto_start
	write_cron_job
	set_ss_reboot_job
	write_numbers
	if [ "${state_rc}" = 0 ]; then
		finish_start
		ss_post_start
	fi
	if [ -z "${FSS_FAILOVER_TARGET_NODE:-}" ]; then
		check_status
		if [ "${state_rc}" = 0 ] && [ "${ss_basic_mode}" = "7" ] && [ "${ss_basic_shunt_hot_reload}" = "1" ] && [ -x "/koolshare/scripts/ss_shunt_hot_reload.sh" ]; then
			sh /koolshare/scripts/ss_shunt_hot_reload.sh seed >/dev/null 2>&1 || true
		fi
	fi
	if [ "${state_rc}" = 0 ]; then
		[ -n "${WAN_IPADDR:-}" ] && printf '%s\n' "${WAN_IPADDR}" > "${FSS_LAST_WAN_IP_FILE:-/var/run/fss_last_wan_ip}" 2>/dev/null || true
		echo_date ------------------------ 【科学上网】 启动完毕 ------------------------
	fi
	FSS_SKIP_XRAY_PORT_CLEANUP=""
	rm -f "${shunt_prev_xray_json}" >/dev/null 2>&1
	# Only a fully restored data path may report a metadata-only failure.
	if [ -n "${rollback_node}" ] && [ "${state_rc}" != 0 ]; then
		return 3
	fi
	return "${state_rc}"
}

# for debug
get_status() {
	echo_date
	echo_date =========================================================
	echo_date "PID of this script: $$"
	echo_date "PPID of this script: $PPID"
	echo_date ========== 本脚本的PID ==========
	ps | grep $$ | grep -v grep
	echo_date ========== 本脚本的PPID ==========
	ps | grep $PPID | grep -v grep
	echo_date ========== 所有运行中的shell ==========
	ps | grep "\.sh" | grep -v grep
	echo_date ------------------------------------

	WAN_ACTION=$(ps | grep /jffs/scripts/wan-start | grep -v grep)
	NAT_ACTION=$(ps | grep /jffs/scripts/nat-start | grep -v grep)
	WEB_ACTION=$(ps | grep "ss_config.sh" | grep -v grep)
	[ -n "${WAN_ACTION}" ] && echo_date "路由器开机触发fancyss重启！"
	[ -n "${NAT_ACTION}" ] && echo_date "路由器防火墙触发fancyss重启！"
	[ -n "${WEB_ACTION}" ] && echo_date "WEB提交操作触发fancyss重启！"

	iptables -nvL PREROUTING -t nat
	iptables -nvL OUTPUT -t nat
	iptables -nvL SHADOWSOCKS -t nat
	iptables -nvL SHADOWSOCKS_EXT -t nat
	iptables -nvL SHADOWSOCKS_GFW -t nat
	iptables -nvL SHADOWSOCKS_CHN -t nat
	iptables -nvL SHADOWSOCKS_GAM -t nat
	iptables -nvL SHADOWSOCKS_GLO -t nat
	iptables -nvL SHADOWSOCKS_SHU -t nat 2>/dev/null
}

restore_firewall_ipv6_mode() {
	local state_loaded="0"
	if type read_ipv6_runtime_state >/dev/null 2>&1 && read_ipv6_runtime_state; then
		state_loaded="1"
		local cur_ver=""
		if type ipv6_runtime_config_version >/dev/null 2>&1; then
			cur_ver="$(ipv6_runtime_config_version)" || return 1
			if [ -n "${FSS_IPV6_STATE_CONFIG_VER}" ] && [ "${cur_ver}" != "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
				return 1
			fi
		fi
		if [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
			case "${FSS_IPV6_STATE_RUNTIME_MODE}" in
			reject_fw)
				FSS_IPV6_RUNTIME_MODE="reject_fw"
				FSS_IPV6_WAIT_STATE="waiting"
				FSS_IPV6_WAIT_REASON="${FSS_IPV6_STATE_WAIT_REASON}"
				FSS_IPV6_WANT_MODE="${FSS_IPV6_STATE_WANT_MODE}"
				FSS_IPV6_RUNTIME_GENERATION="${FSS_IPV6_STATE_GENERATION}"
				FSS_IPV6_RUNTIME_CONFIG_VER="${FSS_IPV6_STATE_CONFIG_VER}"
				FSS_SHUNT_IPV6_INGRESS_ACTIVE=""
				if [ "${ss_basic_mode}" = "7" ]; then
					if [ "${FSS_IPV6_STATE_SHUNT_INGRESS}" = "1" ]; then
						ipset list fss_shunt_rule6 >/dev/null 2>&1 &&
							ipset list fss_shunt_dns_net6 >/dev/null 2>&1 || return 1
						FSS_SHUNT_IPV6_INGRESS_ACTIVE=1
					elif ipv6_proxy_has_rule_policy; then
						return 1
					fi
				fi
				return 0
				;;
			*)
				return 1
				;;
			esac
		fi
	fi
	ipv6_rule_policy_requires_restart && return 1
	if [ "${state_loaded}" = "1" ]; then
		if [ "${ss_basic_proxy_ipv6:-0}" != "1" ]; then
			FSS_IPV6_RUNTIME_MODE="off"
			FSS_IPV6_WAIT_STATE="ready"
			FSS_IPV6_WAIT_REASON=""
			return 0
		fi
		case "${FSS_IPV6_STATE_RUNTIME_MODE}" in
		tproxy|tproxy_v6|reject_fw|direct_bypass)
			FSS_IPV6_RUNTIME_MODE="${FSS_IPV6_STATE_RUNTIME_MODE}"
			FSS_IPV6_WAIT_STATE="ready"
			FSS_IPV6_WAIT_REASON=""
			FSS_IPV6_WANT_MODE="${FSS_IPV6_STATE_WANT_MODE:-${FSS_IPV6_STATE_RUNTIME_MODE}}"
			return 0
			;;
		*)
			return 1
			;;
		esac
	fi
	# Missing state after a failed publication must not silently undo a live reject fallback.
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-follow}" = "follow" ] &&
		grep -q ':reject_fw$' "${FIREWALL_PROFILE:-/var/run/fancyss_firewall_profile}" 2>/dev/null; then
		return 1
	fi
	[ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-follow}" != "follow" ] || return 0
	local profile=""
	read -r profile < "${FIREWALL_PROFILE}" || return 1
	case "${profile##*:}" in
	tproxy|tproxy_v6|reject_fw|direct_bypass)
		FSS_IPV6_RUNTIME_MODE="${profile##*:}"
		;;
	*) return 1 ;;
	esac
}

recover_ipv6() {
	local FSS_IPV6_RETRY_GENERATION="" FSS_IPV6_RETRY_CONFIG_VER=""
	local expected_gen="${1:-}"
	local expected_ver="${2:-}"
	local cur_ver=""

	# 在锁内重读持久化开关、活动节点与运行配置，避免使用入锁前的过时状态
	ss_basic_enable="$(dbus get ss_basic_enable 2>/dev/null)" || return 1
	ss_basic_status="$(dbus get ss_basic_status 2>/dev/null)" || return 1
	if [ "${ss_basic_enable}" != 1 ] || { [ "${ss_basic_status}" != 1 ] &&
		[ ! -f "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending" ]; }; then
		echo_date "[ipv6-recover] 插件已停用或未运行，取消延迟恢复任务。"
		clear_ipv6_runtime_state
		return 2
	fi
	ss_basic_mode="$(dbus get ss_basic_mode 2>/dev/null)" || return 1
	ss_basic_proxy_ipv6="$(dbus get ss_basic_proxy_ipv6 2>/dev/null)" || return 1
	ss_basic_proxy_ipv6_outbound="$(dbus get ss_basic_proxy_ipv6_outbound 2>/dev/null)" || return 1
	if [ "${ss_basic_proxy_ipv6_outbound}" = node ]; then
		ss_basic_proxy_ipv6_node="$(dbus get ss_basic_proxy_ipv6_node 2>/dev/null)" || return 1
		ss_basic_proxy_ipv6_node_identity="$(dbus get ss_basic_proxy_ipv6_node_identity 2>/dev/null)" || return 1
	fi
	ss_basic_proxy_ipv6_priority="$(dbus get ss_basic_proxy_ipv6_priority 2>/dev/null)" || return 1
	ss_basic_shunt_rule_ts="$(dbus get ss_basic_shunt_rule_ts 2>/dev/null)" || return 1
	if [ "${ss_basic_proxy_ipv6}" != "1" ]; then
		echo_date "[ipv6-recover] IPv6 代理开关已关闭，取消延迟恢复任务。"
		return 2
	fi
	if [ "$(nvram get ipv6_service 2>/dev/null)" = "disabled" ]; then
		echo_date "[ipv6-recover] 路由器系统 IPv6 已关闭，取消延迟恢复任务。"
		return 2
	fi

	if ! read_ipv6_runtime_state || [ "${FSS_IPV6_STATE_WAIT_STATE}" != "waiting" ]; then
		echo_date "[ipv6-recover] 当前未处于等待恢复状态（可能已完成恢复），跳过重复重建。"
		return 0
	fi
	if [ -n "${expected_gen}" ] && [ -n "${FSS_IPV6_STATE_GENERATION}" ] && [ "${FSS_IPV6_STATE_GENERATION}" != "${expected_gen}" ]; then
		echo_date "[ipv6-recover] 检测到更新的运行世代，取消过时重试任务。"
		return 2
	fi

	# Match apply_ss, including mode 7's resolved default node.
	FSS_GLOBAL_BASIC_MODE="${ss_basic_mode}"
	fss_base_load_current_node_env || return 1
	FSS_IPV6_WAIT_STATE="waiting"
	cur_ver="$(ipv6_runtime_config_version)" || return 1
	if [ -n "${expected_ver}" ] && [ "${cur_ver}" != "${expected_ver}" ]; then
		echo_date "[ipv6-recover] 检测到节点或 IPv6 配置已变更，取消过时重试任务。"
		return 2
	fi
	if [ -n "${FSS_IPV6_STATE_CONFIG_VER}" ] && [ "${cur_ver}" != "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
		echo_date "[ipv6-recover] 运行态配置版本已变化，取消过时重试任务。"
		return 2
	fi

	if [ "${ss_basic_status}" != 1 ]; then
		[ -n "$(fss_socks5_open_bin 2>/dev/null)" ] || return 1
		record_running_status || return 1
	fi
	if ! check_wan_ipv6_ready; then
		echo_date "[ipv6-recover] WAN IPv6 仍未就绪，保持防泄漏保护。"
		return 3
	fi
	if ! check_internet6; then
		echo_date "[ipv6-recover] IPv6 公网连通性探测暂未通过，保持防泄漏保护。"
		return 3
	fi

	echo_date "[ipv6-recover] 检测到 WAN IPv6 已就绪，执行完整重建恢复 IPv6 透明代理..."
	FSS_IPV6_RETRY_GENERATION="${FSS_IPV6_STATE_GENERATION}"
	FSS_IPV6_RETRY_CONFIG_VER="${cur_ver}"
	if ! apply_ss; then
		echo_date "[ipv6-recover] 完整重建失败，保持现有防泄漏保护状态（未标记就绪）。"
		return 1
	fi
	if read_ipv6_runtime_state && [ "${FSS_IPV6_STATE_WAIT_STATE}" = "ready" ]; then
		echo_date "[ipv6-recover] IPv6 透明代理恢复完成（生效模式：${FSS_IPV6_STATE_RUNTIME_MODE}）。"
		return 0
	fi
	echo_date "[ipv6-recover] 重建后仍处于等待状态（原因：${FSS_IPV6_STATE_WAIT_REASON:-unknown}），继续保留保护。"
	return 3
}

reload_waiting_ipv6_firewall() {
	if type fss_apply_guarded_firewall_reload >/dev/null 2>&1; then
		fss_apply_guarded_firewall_reload "reload_waiting_ipv6_firewall"
		return $?
	fi
	local FSS_FAIL_CLOSED_RESTART=1
	install_fail_closed_guard || return 1
	flush_iptables
	load_iptables || return 1
	verify_proxy_ingress_rules || return 1
	remove_fail_closed_guard
}

apply_ss_by_nat() {
	# 1. 开机的时候会触发，此时其它组件都没有准备，需要开启
	# 2. 防火墙重启，重新拨号等会触发，此时其它组件都是ok的，只需要重启iptables
	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	echo_date
	echo_date "restart by nat!"
	# Both IPv6 recovery and state restoration can return through apply_ss.
	# A changed WAN must force a cold process restart on those paths too.
	refresh_runtime_context
	local _nat_last_wan_file="${FSS_LAST_WAN_IP_FILE:-/var/run/fss_last_wan_ip}"
	local _nat_prev_wan_ip=""
	[ -r "${_nat_last_wan_file}" ] && read -r _nat_prev_wan_ip < "${_nat_last_wan_file}" 2>/dev/null || _nat_prev_wan_ip=""
	if [ -n "${_nat_prev_wan_ip}" ] && [ -n "${WAN_IPADDR:-}" ] && [ "${_nat_prev_wan_ip}" != "${WAN_IPADDR}" ]; then
		echo_date "检测到 WAN IPv4 地址变更（${_nat_prev_wan_ip} -> ${WAN_IPADDR}），触发 Fail-Closed 完整重启以清理旧长连接与过期 DNS 缓存..."
		# The generated Xray JSON can be byte-for-byte equivalent while the old
		# sockets still use the previous WAN address. Do not let the hot-reload
		# comparison retain those sockets after a WAN change.
		apply_ss "" 1
		return $?
	fi
	if type read_ipv6_runtime_state >/dev/null 2>&1 && read_ipv6_runtime_state && [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
		local nat_v6_enable=""
		nat_v6_enable="$(dbus get ss_basic_proxy_ipv6 2>/dev/null)"
		[ -n "${nat_v6_enable}" ] && ss_basic_proxy_ipv6="${nat_v6_enable}"
		if [ "${ss_basic_proxy_ipv6:-0}" = "1" ]; then
			if type check_wan_ipv6_ready >/dev/null 2>&1 && check_wan_ipv6_ready && check_internet6; then
				echo_date "检测到 nat-start 期间 WAN IPv6 已就绪，触发完整重建恢复 IPv6 代理..."
				apply_ss
				return $?
			fi
			echo_date "nat-start 检测到 WAN IPv6 仍未就绪，维持 IPv6 防泄漏保护（reject_fw）。"
		fi
	fi
	fss_base_load_current_node_env || return 1
	restore_firewall_ipv6_mode || { apply_ss; return $?; }
	[ -n "${WAN_IPADDR:-}" ] && printf '%s\n' "${WAN_IPADDR}" > "${_nat_last_wan_file}" 2>/dev/null || true
	init_protocol_config_paths
	add_wan_bypass_ips_to_ignlist
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_type}" = "0" ] && [ "${ss_basic_ss_obfs}" = "tls" ] && [ -z "$(pidof obfs-local)" ] && [ -x "/koolshare/ss/start-obfs.sh" ]; then
		start_ss_obfs_helper
	fi
	if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
		reload_waiting_ipv6_firewall || return 1
		local nat_pid_file="${FSS_IPV6_RECOVER_PID_FILE:-/var/run/fss_ipv6_recover.pid}"
		local nat_pid=""
		[ -r "${nat_pid_file}" ] && read -r nat_pid < "${nat_pid_file}" 2>/dev/null || nat_pid=""
		if [ -z "${nat_pid}" ] || ! kill -0 "${nat_pid}" >/dev/null 2>&1; then
			schedule_ipv6_delayed_recovery || return 1
		fi
	else
		if type fss_apply_guarded_firewall_reload >/dev/null 2>&1; then
			FSS_GUARDED_FW_ALLOW_V6_FALLBACK="1" fss_apply_guarded_firewall_reload "apply_ss_by_nat" || return 1
		else
			flush_iptables
			load_iptables || return 1
		fi
		if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
			publish_ipv6_runtime_state || return 1
		fi
	fi
	echo_date
	echo_date ------------------------ 【科学上网】 启动完毕 ------------------------
}

reload_cron_only() {
	echo_date "[partial-reload] 正在局部重载定时任务（cron）..."
	write_cron_job
	remove_ss_reboot_job
	set_ss_reboot_job
	echo_date "[partial-reload] 定时任务重载完成。"
	return 0
}

reload_status_only() {
	echo_date "[partial-reload] 正在局部重载状态检测与故障转移服务..."
	stop_status
	check_status
	echo_date "[partial-reload] 状态检测与故障转移服务重载完成。"
	return 0
}

reload_iptables_only() {
	local socks5_open=""
	local ssr_has_udp="0"
	local want_ssr_udp="0"

	echo_date "[partial-reload] 正在校验防火墙局部重载前置条件..."
	if [ "${ss_basic_status}" != "1" ]; then
		echo_date "[partial-reload] 服务未处于运行状态，回退完整重启。"
		return 1
	fi
	socks5_open=$(fss_socks5_open_bin 2>/dev/null)
	if [ -z "${socks5_open}" ]; then
		echo_date "[partial-reload] 未检测到运行中的代理主程序，回退完整重启。"
		return 1
	fi
	if ! ipset list ignlist >/dev/null 2>&1; then
		echo_date "[partial-reload] 基础 ipset(ignlist) 不存在，回退完整重启。"
		return 1
	fi

	set_default "ss_basic_block_quic" "1"
	set_default "ss_basic_proxy_ipv6_outbound" "follow"
	set_default "ss_basic_proxy_ipv6_node" ""
	set_default "ss_basic_proxy_ipv6_priority" "override"
	set_default "ss_basic_block_webrtc" "0"
	set_default "ss_basic_block_webrtc_action" "reject"
	set_default "ss_basic_block_webrtc_node" ""
	set_default "ss_basic_block_webrtc_ports" "common"
	set_default "ss_basic_block_webrtc_ipv6" "1"
	set_default "ss_basic_node_ipv4_only" "0"
	set_default "ss_basic_fw_batch_restore" "0"
	set_default "ss_basic_fp_reuse_dnsmasq" "0"
	set_default "ss_basic_fp_reuse_chnroute" "0"
	set_default "ss_basic_fp_reuse_xray" "0"
	set_default "ss_basic_fp_reuse_airport_dns" "0"
	set_default "ss_basic_xray_node_hot_switch" "0"
	if [ "${ss_basic_udpoff}" != "1" -a "${ss_basic_udpall}" != "1" ]; then
		ss_basic_udpoff=1
		ss_basic_udpall=0
		dbus set ss_basic_udpoff=1
		dbus set ss_basic_udpall=0
	fi
	if [ "${ss_basic_block_webrtc}" = "1" ] && [ "${ss_basic_block_webrtc_action}" = "proxy" ]; then
		echo_date "[partial-reload] WebRTC 转发模式涉及代理路由配置，回退完整重启。"
		return 1
	fi

	fss_base_load_current_node_env || return 1
	restore_firewall_ipv6_mode || return 1
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_type}" = "1" ]; then
		[ "${mangle}" = "1" ] && want_ssr_udp="1"
		if ps w 2>/dev/null | grep -E 'rss-redir.*-u([[:space:]]|$)' | grep -v grep >/dev/null 2>&1; then
			ssr_has_udp="1"
		fi
		if [ "${want_ssr_udp}" != "${ssr_has_udp}" ]; then
			echo_date "[partial-reload] SSR 节点 UDP 参数发生变化，需重启代理进程。"
			return 1
		fi
	fi

	echo_date "[partial-reload] 正在局部重载防火墙 / ACL 规则（不中断代理与 DNS）..."
	refresh_runtime_context
	add_wan_bypass_ips_to_ignlist
	if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
		reload_waiting_ipv6_firewall
		return $?
	fi
	if type fss_apply_guarded_firewall_reload >/dev/null 2>&1; then
		FSS_GUARDED_FW_ALLOW_V6_FALLBACK="1" fss_apply_guarded_firewall_reload "reload_iptables_only" || {
			echo_date "[partial-reload] 防火墙规则加载失败，保留保护状态并回退完整重启。"
			return 1
		}
	else
		flush_iptables
		load_iptables || {
			echo_date "[partial-reload] 防火墙规则加载失败，回退完整重启。"
			return 1
		}
	fi
	if [ "${FSS_IPV6_WAIT_STATE:-ready}" = "waiting" ]; then
		publish_ipv6_runtime_state || return 1
	fi
	echo_date "[partial-reload] 防火墙 / ACL 规则重载完成。"
	return 0
}

refresh_domain_white_black_files() {
	local output_dir="$1"
	[ -n "${output_dir}" ] && [ -d "${output_dir}" ] || return 1
	local shunt_proxy_file=""
	local shunt_proxy_count="0"
	local all_node_domains=""
	local wan_white_domains=""
	local all_white_domains=""
	local wan_white_domain=""
	local wan_white_domain2=""

	echo_date "[partial-reload] 正在刷新域名黑白名单文件..."
	if [ "${ss_basic_mode}" = "7" ] && type fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1; then
		fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1 || true
		shunt_proxy_file="${FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT}"
	elif [ "${ss_basic_mode}" = "7" ] && type fss_shunt_get_proxy_domain_file >/dev/null 2>&1; then
		shunt_proxy_file="$(fss_shunt_get_proxy_domain_file 2>/dev/null)"
	fi

	{
		printf '%s\n' ip.sb api.skk.moe ip.skk.moe ipinfo.io ip-api.com us.ip111.cn
		[ "${ss_basic_proxy_newb}" = "1" ] && printf '%s\n' "bing.com"
	} > "${output_dir}/black_list.txt"

	if [ -n "${shunt_proxy_file}" ] && [ -s "${shunt_proxy_file}" ]; then
		shunt_proxy_count="$(wc -l < "${shunt_proxy_file}" | tr -d ' ')"
		[ -n "${shunt_proxy_count}" ] || shunt_proxy_count="0"
		echo_date "ℹ️分流运行时代理域名 ${shunt_proxy_count} 条，并入域名黑名单。"
		cat "${shunt_proxy_file}" >> "${output_dir}/black_list.txt"
	fi
	if [ -n "${ss_wan_black_domain}" ]; then
		fss_b64_decode "${ss_wan_black_domain}" | awk '
			{
				gsub(/\r/, "")
				sub(/#.*/, "")
				for (i = 1; i <= NF; i++) {
					domain = tolower($i)
					gsub(/^[*.]+/, "", domain)
					if (domain ~ /^[a-z0-9._-]+(\.[a-z0-9._-]+)+$/ && !seen[domain]++) {
						print domain
					}
				}
			}
		' >> "${output_dir}/black_list.txt"
	fi

	: > "${output_dir}/white_list.txt"
	all_node_domains=$(dbus list ssconf | grep _server_ | awk -F"=" '{print $NF}' | sort -u | grep -Ev "([0-9]{1,3}[\.]){3}[0-9]{1,3}")
	wan_white_domains=$(printf '%s' "${ss_wan_white_domain}" | base64_decode | tr -d '\r' | sed '/^#/d' | grep "." | sort -u)
	all_white_domains=$(echo ${wan_white_domains} ${all_node_domains})
	if [ -n "${all_white_domains}" ]; then
		for wan_white_domain in ${all_white_domains}; do
			if [ -n "$(is_domain "${wan_white_domain}")" ]; then
				echo "${wan_white_domain}" >> "${output_dir}/white_list.txt"
			fi
		done
	fi
	for wan_white_domain2 in "apple.com" "microsoft.com" "dns.msftncsi.com" "worldtimeapi.org"; do
		echo "${wan_white_domain2}" >> "${output_dir}/white_list.txt"
	done

	return 0
}

dns_domain_lists_match_runtime() {
	local stage_dir=""
	local list=""
	local ret=0
	stage_dir=$(fss_mktemp_dir fss_dns_lists) || return 1
	refresh_domain_white_black_files "${stage_dir}" || ret=1
	for list in white_list black_list; do
		# 比较集合内容而非文件顺序；基线缺失时也必须回退。
		if ! sort -u "/tmp/${list}.txt" > "${stage_dir}/${list}.active" ||
			! sort -u "${stage_dir}/${list}.txt" > "${stage_dir}/${list}.next" ||
			! cmp -s "${stage_dir}/${list}.active" "${stage_dir}/${list}.next"; then
			ret=1
		fi
	done
	rm -rf "${stage_dir}"
	return "${ret}"
}

reload_ipset_wb_only() {
	# white_list/black_list 同时包含静态配置与 DNS 动态地址，无法安全区分来源。
	# 保留入口兼容旧页面，但在修改任何集合之前回退，避免丢失动态成员。
	echo_date "[partial-reload] IP 黑白名单与 DNS 共用 ipset，需完整重启以一致地重建名单。"
	return 1
}

reload_dnsmasq_only() {
	if [ "${ss_basic_status}" != "1" ]; then
		echo_date "[partial-reload] 服务未处于运行状态，回退完整重启。"
		return 1
	fi
	echo_date "[partial-reload] 正在局部重载自定义 dnsmasq 配置..."
	create_dnsmasq_conf || return 1
	restart_dnsmasq || return 1
	echo_date "[partial-reload] dnsmasq 重载完成。"
	return 0
}

dns_udp_relay_targets_match_runtime() {
	local xray_conf="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
	local sep="$(printf '\037')"
	local desired_relays=""
	local active_relays=""
	local uses_xray="0"

	if [ "${ss_basic_mode}" = "7" ]; then
		uses_xray="1"
	else
		case "${ss_basic_type}" in
		0|3|4|5|8)
			uses_xray="1"
			;;
		esac
	fi

	desired_relays="$(
		iter_dns_udp_relay_targets 2>/dev/null | awk -F "${sep}" 'NF >= 3 && $1 != "" { print $1 ":" $2 ":" $3 }' | sort -u
	)"

	if [ "${uses_xray}" != "1" ]; then
		[ -z "${desired_relays}" ]
		return $?
	fi

	[ -f "${xray_conf}" ] || return 1
	active_relays="$(
		run jq -r '.inbounds[]? | select(.protocol == "dokodemo-door" and ((.tag // "") | startswith("dns_udp_"))) | "\(.port):\(.settings.address):\(.settings.port)"' "${xray_conf}" 2>/dev/null | sort -u
	)" || return 1

	[ "${desired_relays}" = "${active_relays}" ]
}

fss_dns_reload_snapshot() {
	local snap_dir=""
	local proc_root="${FSS_PROC_ROOT:-/proc}"
	local prev_resolver=""
	local filter_pid="" ingress_port=""

	if type fss_mktemp_dir >/dev/null 2>&1; then
		snap_dir="$(fss_mktemp_dir fss_dns_reload)" || return 1
	else
		snap_dir="/tmp/fss_dns_reload.$$"
		mkdir -p "${snap_dir}" || return 1
	fi
	[ -n "${snap_dir}" ] && [ -d "${snap_dir}" ] || return 1

	if pidof smartdns >/dev/null 2>&1; then
		prev_resolver="smartdns"
	elif pidof chinadns-ng >/dev/null 2>&1; then
		prev_resolver="chinadns-ng"
	fi
	if ! printf '%s\n' "${prev_resolver}" > "${snap_dir}/resolver"; then
		rm -rf "${snap_dir}" >/dev/null 2>&1 || true
		return 1
	fi

	filter_pid="$(pidof fss-dns-filter 2>/dev/null | awk '{print $1}')"
	if [ -n "${filter_pid}" ]; then
		if ! printf '1\n' > "${snap_dir}/filter_active"; then
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		fi
		if [ -r "${proc_root}/${filter_pid}/cmdline" ]; then
			if ! tr '\0' '\n' < "${proc_root}/${filter_pid}/cmdline" > "${snap_dir}/filter_cmdline" 2>/dev/null; then
				rm -rf "${snap_dir}" >/dev/null 2>&1 || true
				return 1
			fi
		fi
	fi

	if [ -f /tmp/smartdns_fancyss.conf ]; then
		cp -f /tmp/smartdns_fancyss.conf "${snap_dir}/smartdns_fancyss.conf" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/chinadns_ng.conf ]; then
		cp -f /tmp/chinadns_ng.conf "${snap_dir}/chinadns_ng.conf" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/etc/fss_hosts ]; then
		cp -f /tmp/etc/fss_hosts "${snap_dir}/fss_hosts" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/etc/chng_hosts ]; then
		cp -f /tmp/etc/chng_hosts "${snap_dir}/chng_hosts" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/custom.conf ]; then
		cp -f /tmp/custom.conf "${snap_dir}/custom.conf" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/whitelist_ip.txt ]; then
		cp -f /tmp/whitelist_ip.txt "${snap_dir}/whitelist_ip.txt" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi
	if [ -f /tmp/smartdns_chnlist_noipset.txt ]; then
		cp -f /tmp/smartdns_chnlist_noipset.txt "${snap_dir}/smartdns_chnlist_noipset.txt" 2>/dev/null || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
	fi

	case "${prev_resolver}" in
	smartdns)
		[ -s "${snap_dir}/smartdns_fancyss.conf" ] || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
		;;
	chinadns-ng)
		[ -s "${snap_dir}/chinadns_ng.conf" ] || {
			rm -rf "${snap_dir}" >/dev/null 2>&1 || true
			return 1
		}
		;;
	esac

	# dnsmasq.postconf reads the requested mode from DBus on every restart.
	# Older clients can request a partial reload after changing who owns port 53.
	# Check the live configuration before stopping DNS, including the filter frontend.
	if [ -n "$filter_pid" ]; then
		ingress_port="$(awk 'prev == "-listen" { sub(/^.*:/, ""); print; exit } { prev = $0 }' "$snap_dir/filter_cmdline" 2>/dev/null)"
	elif [ "$prev_resolver" = "smartdns" ]; then
		ingress_port="$(awk '$1 == "bind" { sub(/^.*:/, "", $2); print $2; exit }' "$snap_dir/smartdns_fancyss.conf")"
	elif [ "$prev_resolver" = "chinadns-ng" ]; then
		ingress_port="$(awk '$1 == "bind-port" { sub(/@.*/, "", $2); print $2; exit }' "$snap_dir/chinadns_ng.conf")"
	fi
	if [ -n "$filter_pid$prev_resolver" ]; then
		case "$ingress_port:${ss_basic_dns_serverx:-0}" in
		53:1|7913:0) ;;
		*)
			echo_date "[dns-reload] DNS 入口已变更或无法确认，跳过局部重载，需完整重启。" >&2
			rm -rf "$snap_dir" >/dev/null 2>&1 || true
			return 1
			;;
		esac
	fi

	printf '%s\n' "${snap_dir}"
}

fss_dns_reload_cleanup() {
	local snap_dir="$1"
	[ -n "${snap_dir}" ] && [ -d "${snap_dir}" ] && rm -rf "${snap_dir}" >/dev/null 2>&1 || true
}

fss_dns_reload_restore() {
	local FSS_DETECT_RETURN_ONLY=1
	local snap_dir="$1"
	local restore_dnsmasq="${2:-0}"
	local prev_resolver=""
	local bind_spec="" bind_addr="" bind_port=""
	local filter_rules="" filter_listen="" filter_upstream="" filter_ready="" filter_port=""
	local prev_arg="" cur_arg=""

	[ -n "${snap_dir}" ] && [ -d "${snap_dir}" ] || return 1
	[ -r "${snap_dir}/resolver" ] && read -r prev_resolver < "${snap_dir}/resolver"

	echo_date "[dns-reload] 新 DNS 启动失败，正在回滚至原解析服务（${prev_resolver:-none}）..."
	stop_dns_process
	type fss_fp_clear >/dev/null 2>&1 && { fss_fp_clear airport_dns; fss_fp_clear airport_dns_conf; fss_fp_clear airport_dns_upstream_port; }

	if [ -f "${snap_dir}/smartdns_fancyss.conf" ]; then
		cp -f "${snap_dir}/smartdns_fancyss.conf" /tmp/smartdns_fancyss.conf 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/smartdns_fancyss.conf，保留快照 ${snap_dir}。"
			return 1
		}
	fi
	if [ -f "${snap_dir}/chinadns_ng.conf" ]; then
		cp -f "${snap_dir}/chinadns_ng.conf" /tmp/chinadns_ng.conf 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/chinadns_ng.conf，保留快照 ${snap_dir}。"
			return 1
		}
	fi
	if [ -f "${snap_dir}/fss_hosts" ]; then
		mkdir -p /tmp/etc 2>/dev/null && cp -f "${snap_dir}/fss_hosts" /tmp/etc/fss_hosts 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/etc/fss_hosts，保留快照 ${snap_dir}。"
			return 1
		}
	fi
	if [ -f "${snap_dir}/chng_hosts" ]; then
		mkdir -p /tmp/etc 2>/dev/null && cp -f "${snap_dir}/chng_hosts" /tmp/etc/chng_hosts 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/etc/chng_hosts，保留快照 ${snap_dir}。"
			return 1
		}
	fi
	if [ -f "${snap_dir}/whitelist_ip.txt" ]; then
		cp -f "${snap_dir}/whitelist_ip.txt" /tmp/whitelist_ip.txt 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/whitelist_ip.txt，保留快照 ${snap_dir}。"
			return 1
		}
	else
		rm -f /tmp/whitelist_ip.txt 2>/dev/null || true
	fi
	if [ -f "${snap_dir}/smartdns_chnlist_noipset.txt" ]; then
		cp -f "${snap_dir}/smartdns_chnlist_noipset.txt" /tmp/smartdns_chnlist_noipset.txt 2>/dev/null || {
			echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/smartdns_chnlist_noipset.txt，保留快照 ${snap_dir}。"
			return 1
		}
	else
		rm -f /tmp/smartdns_chnlist_noipset.txt 2>/dev/null || true
	fi
	if [ "${restore_dnsmasq}" = "1" ]; then
		if [ -f "${snap_dir}/custom.conf" ]; then
			cp -f "${snap_dir}/custom.conf" /tmp/custom.conf 2>/dev/null || {
				echo_date "[dns-reload] 回滚失败：无法恢复 /tmp/custom.conf，保留快照 ${snap_dir}。"
				return 1
			}
			local custom_link="/jffs/configs/dnsmasq.d/custom.conf"
			if ! mkdir -p /jffs/configs/dnsmasq.d 2>/dev/null ||
				! ln -sf /tmp/custom.conf "$custom_link" 2>/dev/null ||
				[ "$(readlink "$custom_link" 2>/dev/null)" != "/tmp/custom.conf" ] || [ ! -f "$custom_link" ]; then
				echo_date "[dns-reload] 回滚失败：无法恢复 $custom_link 软链接，保留快照 $snap_dir。"
				return 1
			fi
		else
			rm -f /tmp/custom.conf /jffs/configs/dnsmasq.d/custom.conf 2>/dev/null || {
				echo_date "[dns-reload] 回滚失败：无法移除新 dnsmasq 自定义配置，保留快照 $snap_dir。"
				return 1
			}
		fi
		restart_dnsmasq >/dev/null 2>&1 || {
			echo_date "[dns-reload] 回滚失败：重启 dnsmasq 失败，保留快照 ${snap_dir}。"
			return 1
		}
	fi

	case "${prev_resolver}" in
	smartdns)
		[ -s /tmp/smartdns_fancyss.conf ] || {
			echo_date "[dns-reload] 回滚失败：缺少有效的 /tmp/smartdns_fancyss.conf，保留快照 ${snap_dir}。"
			return 1
		}
		bind_spec="$(awk '$1 == "bind" { print $2; exit }' /tmp/smartdns_fancyss.conf 2>/dev/null)"
		bind_port="${bind_spec##*:}"
		bind_addr="${bind_spec%:*}"
		bind_addr="${bind_addr#\[}"
		bind_addr="${bind_addr%\]}"
		[ -n "${bind_port}" ] || bind_port="7913"
		[ -n "${bind_addr}" ] || bind_addr="::"
		run_bg smartdns -c /tmp/smartdns_fancyss.conf
		detect_running_status3 "smartdns" "${bind_port}" "0" "1" "both" "${bind_addr}" "return" || {
			killall smartdns >/dev/null 2>&1 || true
			echo_date "[dns-reload] 回滚失败：原 smartdns 未能恢复监听，保留快照 ${snap_dir}。"
			return 1
		}
		;;
	chinadns-ng)
		[ -s /tmp/chinadns_ng.conf ] || {
			echo_date "[dns-reload] 回滚失败：缺少有效的 /tmp/chinadns_ng.conf，保留快照 ${snap_dir}。"
			return 1
		}
		bind_addr="$(awk '$1 == "bind-addr" { print $2; exit }' /tmp/chinadns_ng.conf 2>/dev/null)"
		bind_port="$(awk '$1 == "bind-port" { sub(/@.*$/, "", $2); print $2; exit }' /tmp/chinadns_ng.conf 2>/dev/null)"
		[ -n "${bind_port}" ] || bind_port="7913"
		[ -n "${bind_addr}" ] || bind_addr="::"
		env -i PATH="${PATH}" chinadns-ng -C /tmp/chinadns_ng.conf >/dev/null 2>&1 &
		detect_running_status3 "chinadns-ng" "${bind_port}" "0" "1" "both" "${bind_addr}" "return" || {
			killall chinadns-ng >/dev/null 2>&1 || true
			echo_date "[dns-reload] 回滚失败：原 chinadns-ng 未能恢复监听，保留快照 ${snap_dir}。"
			return 1
		}
		;;
	*)
		return 0
		;;
	esac

	if [ -f "${snap_dir}/filter_active" ]; then
		if [ -s "${snap_dir}/filter_cmdline" ]; then
			while IFS= read -r cur_arg; do
				case "${prev_arg}" in
				-rules) filter_rules="${cur_arg}" ;;
				-listen) filter_listen="${cur_arg}" ;;
				-upstream) filter_upstream="${cur_arg}" ;;
				-ingress-ready) filter_ready="${cur_arg}" ;;
				esac
				prev_arg="${cur_arg}"
			done < "${snap_dir}/filter_cmdline"
		fi
		[ -n "${filter_rules}" ] || filter_rules="${FSS_SHUNT_DNS_IPV6_FILE}"
		[ -n "${filter_ready}" ] || filter_ready="${FSS_SHUNT_DNS_READY_FILE}"
		[ -n "${filter_upstream}" ] || filter_upstream="127.0.0.1:${bind_port}"
		if [ -z "${filter_listen}" ]; then
			filter_port="7913"
			[ "${ss_basic_dns_serverx}" = "1" ] && filter_port="53"
			filter_listen="[::]:${filter_port}"
		else
			filter_port="${filter_listen##*:}"
		fi
		run_bg fss-dns-filter -rules "${filter_rules}" -listen "${filter_listen}" \
			-upstream "${filter_upstream}" -ingress-ready "${filter_ready}"
		detect_running_status3 "fss-dns-filter" "${filter_port}" "0" "1" "both" "::" "return" || {
			killall fss-dns-filter >/dev/null 2>&1 || true
			echo_date "[dns-reload] 回滚失败：原 fss-dns-filter 未能恢复监听，保留快照 ${snap_dir}。"
			return 1
		}
	fi
	echo_date "[dns-reload] 已恢复原解析服务（${prev_resolver}）。"
	return 0
}

reload_dns_only() {
	local FSS_DETECT_RETURN_ONLY=1
	local socks5_open=""
	local snap_dir=""
	ipv6_rule_policy_requires_restart && return 1

	echo_date "[partial-reload] 正在校验 DNS 局部重载前置条件..."
	if [ "${ss_basic_status}" != "1" ]; then
		echo_date "[partial-reload] 服务未处于运行状态，回退完整重启。"
		return 1
	fi
	socks5_open=$(fss_socks5_open_bin 2>/dev/null)
	if [ -z "${socks5_open}" ]; then
		echo_date "[partial-reload] 未检测到运行中的代理主程序，回退完整重启。"
		return 1
	fi
	if [ ! -f /tmp/chnlist.txt ] || [ ! -f /tmp/gfwlist.txt ]; then
		echo_date "[partial-reload] 运行时基础域名规则缺失，回退完整重启。"
		return 1
	fi

	fss_base_load_current_node_env || return 1
	refresh_runtime_context
	init_protocol_config_paths
	fss_require_base_dns >/dev/null 2>&1 || true
	init_current_node_server_state
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && type read_ipv6_runtime_state >/dev/null 2>&1 && read_ipv6_runtime_state; then
		local dns_cfg_ok="1"
		if type ipv6_runtime_config_version >/dev/null 2>&1 && [ -n "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
			local _dns_prev_wait="${FSS_IPV6_WAIT_STATE:-}"
			[ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ] && FSS_IPV6_WAIT_STATE="waiting"
			if [ "$(ipv6_runtime_config_version)" != "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
				dns_cfg_ok="0"
			fi
			FSS_IPV6_WAIT_STATE="${_dns_prev_wait}"
		fi
		if [ "${dns_cfg_ok}" = "1" ]; then
			if [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
				FSS_IPV6_RUNTIME_MODE="${FSS_IPV6_STATE_RUNTIME_MODE}"
				FSS_IPV6_WAIT_STATE="waiting"
				FSS_IPV6_WAIT_REASON="${FSS_IPV6_STATE_WAIT_REASON}"
				FSS_IPV6_WANT_MODE="${FSS_IPV6_STATE_WANT_MODE}"
			else
				FSS_IPV6_RUNTIME_MODE="${FSS_IPV6_STATE_RUNTIME_MODE}"
				FSS_IPV6_WAIT_STATE="ready"
			fi
		elif [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
			return 1
		fi
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && grep -q ':reject_fw$' "${FIREWALL_PROFILE:-/var/run/fancyss_firewall_profile}" 2>/dev/null; then
		return 1
	fi
	check_internet6_pre || true
	sync_dns_ipv6_policy

	if ! dns_udp_relay_targets_match_runtime; then
		echo_date "[partial-reload] 检测到可信 UDP DNS 中继端口发生变化，需同步代理主程序 inbound，回退完整重启。"
		return 1
	fi

	if ! dns_domain_lists_match_runtime; then
		# 包含分流热更触发的域名变化；重启 DNS 本身不会移除内核中的旧 IP。
		echo_date "[partial-reload] 域名名单发生变化或基线缺失，需完整重启以清理旧 IP 分流规则。"
		return 1
	fi

	echo_date "[partial-reload] 正在局部重载 DNS 服务（不中断代理主程序与防火墙）..."
	ulimit -n 16384 >/dev/null 2>&1 || true
	if type fss_dns_reload_snapshot >/dev/null 2>&1; then
		if ! snap_dir="$(fss_dns_reload_snapshot)" || [ -z "${snap_dir}" ] || [ ! -d "${snap_dir}" ]; then
			echo_date "[dns-reload] 创建回滚快照失败，保留当前运行中的解析服务。"
			return 1
		fi
	fi
	stop_dns_process
	if ! create_dnsmasq_conf || ! restart_dnsmasq || ! start_dns_x; then
		if [ -n "${snap_dir}" ] && type fss_dns_reload_restore >/dev/null 2>&1; then
			if fss_dns_reload_restore "${snap_dir}" "1"; then
				type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
			else
				echo_date "[dns-reload] 回滚未完成，已保留快照目录：${snap_dir}"
			fi
		else
			[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
		fi
		return 1
	fi
	[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
	type write_runtime_node_profile >/dev/null 2>&1 && write_runtime_node_profile
	echo_date "[partial-reload] DNS 服务局部重载完成。"
	return 0
}

reload_dns_process() {
	local FSS_PARTIAL_RELOAD=1
	local FSS_FAIL_CLOSED_RESTART=1
	local FSS_DETECT_RETURN_ONLY=1
	local snap_dir=""

	ulimit -n 16384 >/dev/null 2>&1 || true
	ipv6_rule_policy_requires_restart && return 1
	fss_base_load_current_node_env || return 1
	refresh_runtime_context
	init_protocol_config_paths
	fss_require_base_dns >/dev/null 2>&1 || true
	init_current_node_server_state
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && type read_ipv6_runtime_state >/dev/null 2>&1 && read_ipv6_runtime_state; then
		local dns_cfg_ok="1"
		if type ipv6_runtime_config_version >/dev/null 2>&1 && [ -n "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
			local _dns_prev_wait="${FSS_IPV6_WAIT_STATE:-}"
			[ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ] && FSS_IPV6_WAIT_STATE="waiting"
			if [ "$(ipv6_runtime_config_version)" != "${FSS_IPV6_STATE_CONFIG_VER}" ]; then
				dns_cfg_ok="0"
			fi
			FSS_IPV6_WAIT_STATE="${_dns_prev_wait}"
		fi
		if [ "${dns_cfg_ok}" = "1" ]; then
			if [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
				FSS_IPV6_RUNTIME_MODE="${FSS_IPV6_STATE_RUNTIME_MODE}"
				FSS_IPV6_WAIT_STATE="waiting"
				FSS_IPV6_WAIT_REASON="${FSS_IPV6_STATE_WAIT_REASON}"
				FSS_IPV6_WANT_MODE="${FSS_IPV6_STATE_WANT_MODE}"
			else
				FSS_IPV6_RUNTIME_MODE="${FSS_IPV6_STATE_RUNTIME_MODE}"
				FSS_IPV6_WAIT_STATE="ready"
			fi
		elif [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
			return 1
		fi
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && grep -q ':reject_fw$' "${FIREWALL_PROFILE:-/var/run/fancyss_firewall_profile}" 2>/dev/null; then
		return 1
	fi
	check_internet6_pre || true
	sync_dns_ipv6_policy
	if type fss_dns_reload_snapshot >/dev/null 2>&1; then
		if ! snap_dir="$(fss_dns_reload_snapshot)" || [ -z "${snap_dir}" ] || [ ! -d "${snap_dir}" ]; then
			echo_date "[dns-reload] 创建回滚快照失败，保留当前运行中的解析服务。"
			return 1
		fi
	fi
	stop_dns_process
	if ! start_dns_x; then
		if [ -n "${snap_dir}" ] && type fss_dns_reload_restore >/dev/null 2>&1; then
			if fss_dns_reload_restore "${snap_dir}" "0"; then
				type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
			else
				echo_date "[dns-reload] 回滚未完成，已保留快照目录：${snap_dir}"
			fi
		else
			[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
		fi
		return 1
	fi
	[ -n "${snap_dir}" ] && type fss_dns_reload_cleanup >/dev/null 2>&1 && fss_dns_reload_cleanup "${snap_dir}"
	type write_runtime_node_profile >/dev/null 2>&1 && write_runtime_node_profile
	return 0
}

reload_scopes() {
	# shell local 动态作用域：所有底层 close_in_five 均以非零退出交回 ss_config。
	local FSS_PARTIAL_RELOAD=1
	local scopes_raw="$1"
	local scope=""
	local has_node="0"
	local has_ipset="0"
	local has_dnsmasq="0"
	local has_dns="0"
	local has_iptables="0"
	local has_cron="0"
	local has_status="0"
	local old_ifs="${IFS}"

	[ -n "${scopes_raw}" ] || return 1
	IFS='-'
	for scope in ${scopes_raw}; do
		[ -n "${scope}" ] || continue
		case "${scope}" in
		node)
			has_node="1"
			;;
		ipset)
			has_ipset="1"
			;;
		dnsmasq)
			has_dnsmasq="1"
			;;
		dns)
			has_dns="1"
			;;
		iptables)
			has_iptables="1"
			;;
		cron)
			has_cron="1"
			;;
		status)
			has_status="1"
			;;
		*)
			IFS="${old_ifs}"
			echo_date "[partial-reload] 不支持的局部重载域：${scope}，回退完整重启。"
			return 1
			;;
		esac
	done
	IFS="${old_ifs}"

	if [ "${has_node}" = "0" ] && [ "${has_ipset}" = "0" ] && [ "${has_dnsmasq}" = "0" ] && [ "${has_dns}" = "0" ] && [ "${has_iptables}" = "0" ] && [ "${has_cron}" = "0" ] && [ "${has_status}" = "0" ]; then
		return 1
	fi
	if [ "${has_node}${has_ipset}${has_dnsmasq}${has_dns}${has_iptables}" != "00000" ] && ipv6_rule_policy_requires_restart; then
		return 1
	fi

	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	echo_date
	echo_date "-------------------- 局部重载配置（${scopes_raw}） --------------------"
	if [ "${has_node}" = "1" ]; then
		reload_node_only || return 1
	fi
	if [ "${has_ipset}" = "1" ]; then
		reload_ipset_wb_only || return 1
	fi
	if [ "${has_dns}" = "1" ]; then
		# reload_dns_only 已包含 create_dnsmasq_conf + restart_dnsmasq，避免重复重启 dnsmasq
		reload_dns_only || return 1
	elif [ "${has_dnsmasq}" = "1" ]; then
		reload_dnsmasq_only || return 1
	fi
	if [ "${has_iptables}" = "1" ]; then
		reload_iptables_only || return 1
	fi
	if [ "${has_cron}" = "1" ]; then
		reload_cron_only || return 1
	fi
	if [ "${has_status}" = "1" ]; then
		reload_status_only || return 1
	fi
	echo_date
	echo_date "------------------------ 【科学上网】 局部重载完毕 ------------------------"
	return 0
}

firewall_profile() {
	local core="${ss_basic_type}"
	if [ "${ss_basic_mode}" = "7" ]; then
		core=xray
	else
		case "${ss_basic_type}" in
		0)
			if [ "${ss_basic_ss_obfs:-}" = "tls" ]; then
				core="xray_obfs"
			else
				core="xray"
			fi
			;;
		3|4|5|8)
			core="xray"
			;;
		esac
	fi
	local ipv6=""
	if [ "${FSS_IPV6_WAIT_STATE:-}" = "waiting" ]; then
		ipv6=":$(ipv6_proxy_runtime_mode)"
	elif [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && { [ "${ss_basic_proxy_ipv6_outbound:-follow}" != "follow" ] || ipv6_proxy_has_rule_policy; }; then
		ipv6=":$(ipv6_proxy_runtime_mode)"
	fi
	printf '%s:%s:%s%s\n' "${ss_basic_mode}" "${core}" "${mangle}" "${ipv6}"
}

firewall_profile_matches() {
	local allow_ipv6_node_hot="${1:-0}"
	local active=""
	local active_mode="" active_rest="" active_core="" active_tail=""
	if type read_ipv6_runtime_state >/dev/null 2>&1 && read_ipv6_runtime_state && [ "${FSS_IPV6_STATE_WAIT_STATE}" = "waiting" ]; then
		return 1
	fi
	ipv6_rule_policy_requires_restart && return 1
	# Preparing a node exit can change the listening port or fall back to firewall rejection.
	# Allow only when caller explicitly requests non-Mode-7 P1 zero-restart hot switch and both
	# active and target firewall profiles remain on dedicated tproxy_v6 (port 3334 unchanged).
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "node" ]; then
		if [ "${allow_ipv6_node_hot}" != "1" ] || [ "${ss_basic_mode:-2}" = "7" ] || [ "${ss_basic_xray_node_hot_switch:-0}" != "1" ]; then
			return 1
		fi
	fi
	[ -r "${FIREWALL_PROFILE}" ] && read -r active < "${FIREWALL_PROFILE}" || return 1
	active_mode="${active%%:*}"
	active_rest="${active#*:}"
	if [ "${active_rest}" != "${active}" ]; then
		active_core="${active_rest%%:*}"
		active_tail="${active_rest#*:}"
		case "${active_core}" in
		0|3|4|5|8)
			active="${active_mode}:xray:${active_tail}"
			;;
		esac
	fi
	[ "${active}" = "$(firewall_profile)" ] || return 1
	if [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "node" ]; then
		case "${active}" in
		*:tproxy_v6) ;;
		*) return 1 ;;
		esac
	fi
	iptables -t nat -C PREROUTING -p tcp -j SHADOWSOCKS >/dev/null 2>&1 || return 1
	! iptables -t filter -L FSS_FC_GUARD >/dev/null 2>&1 || return 1
	! { type ip6tables >/dev/null 2>&1 && ip6tables -t filter -L FSS_FC_GUARD6 >/dev/null 2>&1; }
}

runtime_node_profile() {
	local dns_plan_runtime="${ss_basic_dns_plan:-1}"
	local special_smartdns_label=""
	local udp_cap="0"
	local udp_dns_cap="0"

	if [ "${AIRPORT_DNS_CURRENT_MATCHED:-0}" = "1" ] && [ "${AIRPORT_DNS_PREFERRED_PLAN:-}" = "smartdns" ]; then
		dns_plan_runtime="2"
	elif type fss_airport_special_active_labels_by_plan >/dev/null 2>&1; then
		special_smartdns_label="$(fss_airport_special_active_labels_by_plan "smartdns" 2>/dev/null || true)"
		[ -n "${special_smartdns_label}" ] && dns_plan_runtime="2"
	fi
	if type proxy_core_supports_udp >/dev/null 2>&1; then
		proxy_core_supports_udp && udp_cap="1"
	else
		udp_cap="1"
	fi
	if type proxy_core_supports_udp_dns_relay >/dev/null 2>&1; then
		proxy_core_supports_udp_dns_relay && udp_dns_cap="1"
	else
		udp_dns_cap="${udp_cap}"
	fi
	printf '%s|%s:%s:%s|%s|%s\n' \
		"${dns_plan_runtime}" \
		"${AIRPORT_DNS_CURRENT_MATCHED:-0}" \
		"${AIRPORT_DNS_AIRPORT_IDENTITY:-}" \
		"${AIRPORT_DNS_PREFERRED_PLAN:-}" \
		"${udp_cap}" \
		"${udp_dns_cap}"
}

write_runtime_node_profile() {
	local profile_file="${RUNTIME_NODE_PROFILE:-/var/run/fancyss_node_runtime_profile}"
	if type fss_require_base_dns >/dev/null 2>&1; then
		fss_require_base_dns >/dev/null 2>&1 || true
	fi
	if type fss_airport_dns_override_load >/dev/null 2>&1; then
		fss_airport_dns_override_load >/dev/null 2>&1 || true
	fi
	runtime_node_profile > "${profile_file}" 2>/dev/null || true
}

runtime_node_profile_matches() {
	local profile_file="${RUNTIME_NODE_PROFILE:-/var/run/fancyss_node_runtime_profile}"
	local saved=""
	local current=""

	[ -r "${profile_file}" ] && read -r saved < "${profile_file}" || return 1
	[ -n "${saved}" ] || return 1
	if type fss_require_base_dns >/dev/null 2>&1; then
		fss_require_base_dns >/dev/null 2>&1 || true
	fi
	if type fss_airport_dns_override_load >/dev/null 2>&1; then
		fss_airport_dns_override_load >/dev/null 2>&1 || true
	fi
	current="$(runtime_node_profile)" || return 1
	[ "${saved}" = "${current}" ]
}

fss_domain_in_node_direct_runtime() {
	local domain="$1"
	local f=""
	[ -n "${domain}" ] || return 0
	for f in "${FSS_NODE_DIRECT_RUNTIME_FILE:-/tmp/ss_node_domains.txt}" /tmp/ss_node_domains_airport_*.txt; do
		[ -f "${f}" ] || continue
		if grep -Fxq "${domain}" "${f}" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

fss_record_node_name_snapshot() {
	local node_name_file="${FSS_NODE_NAME_FILE:-/tmp/upload/fancyss_node_name.txt}"
	local node_name_dir="${node_name_file%/*}"
	local curr_node_name="" curr_node_hash=""
	[ -d "${node_name_dir}" ] || return 0
	[ -n "${ss_basic_name:-}" ] || return 0
	curr_node_name="$(printf '%s' "${ss_basic_name}" | tr -d '\r')"
	curr_node_hash="$(printf '%s' "${curr_node_name}" | md5sum 2>/dev/null | awk '{print $1}')"
	if type base64_encode >/dev/null 2>&1; then
		printf '%s\n' "${curr_node_name}" | base64_encode | sed 's/$/\n/' > "${node_name_file}" 2>/dev/null || return 0
	else
		printf '%s\n' "${curr_node_name}" > "${node_name_file}" 2>/dev/null || return 0
	fi
	printf '%s\n%s\n%s\n' "${curr_node_hash}" "${ss_basic_smrt:-}" "${ssconf_basic_node:-}" >> "${node_name_file}" 2>/dev/null || true
}

reload_proxy_only() {
	local FSS_PARTIAL_RELOAD=1
	local FSS_FAIL_CLOSED_RESTART=1
	local backup_xray_json="/tmp/fss_reload_proxy_prev_xray.json.$$"
	local need_dns_reload="0"
	local node_domains_file="${FSS_NODE_DIRECT_RUNTIME_FILE:-/tmp/ss_node_domains.txt}"

	echo_date "-------------------- [fail-closed] 轻量重载代理主程序 --------------------"
	if [ "${ss_basic_status}" != "1" ]; then
		echo_date "[reload-proxy] 服务未处于运行状态，回退 Fail-Closed 重启。"
		return 1
	fi
	if ! iptables -t nat -L SHADOWSOCKS >/dev/null 2>&1; then
		echo_date "[reload-proxy] 未检测到在位的 SHADOWSOCKS 防火墙链，回退 Fail-Closed 重启。"
		return 1
	fi

	fss_base_load_current_node_env || return 1
	if ! firewall_profile_matches; then
		echo_date "[reload-proxy] 当前节点与活动防火墙配置不一致，需完整重启。"
		return 1
	fi
	if type runtime_node_profile_matches >/dev/null 2>&1 && ! runtime_node_profile_matches; then
		echo_date "[reload-proxy] 当前节点 DNS 方案、机场特调或 UDP 中继能力与运行态不一致，需完整重启。"
		return 1
	fi
	if type validate_chain_proxy_preflight >/dev/null 2>&1 && ! validate_chain_proxy_preflight; then
		echo_date "[reload-proxy] 链式代理预检未通过，保留当前服务并回退完整重启。"
		return 1
	fi
	refresh_runtime_context
	init_protocol_config_paths
	type normalize_ss2022_password >/dev/null 2>&1 && normalize_ss2022_password
	ulimit -n 16384 >/dev/null 2>&1 || true

	# 依赖外部 helper 进程（如 SS TLS obfs-local）的节点回退 Fail-Closed 完整重启，避免 helper 丢失
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_type}" = "0" ] && [ "${ss_basic_ss_obfs}" = "tls" ]; then
		echo_date "[reload-proxy] 检测到 SS TLS obfs 节点依赖外部 helper，回退 Fail-Closed 完整重启。"
		return 1
	fi

	resolv_server_ip || true
	if [ -z "${CURRENT_NODE_SERVER_RESOLVED_IP}" ] && [ -n "${ss_basic_server}" ] && is_domain "${ss_basic_server}" >/dev/null 2>&1; then
		if type refresh_current_node_server_ip_runtime >/dev/null 2>&1; then
			refresh_current_node_server_ip_runtime >/dev/null 2>&1 || true
		fi
	fi
	add_current_server_ip_to_ignlist "${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}"
	if [ -n "${ss_basic_server}" ] && is_domain "${ss_basic_server}" >/dev/null 2>&1; then
		if type fss_domain_in_node_direct_runtime >/dev/null 2>&1; then
			if ! fss_domain_in_node_direct_runtime "${ss_basic_server}"; then
				printf '%s\n' "${ss_basic_server}" >> "${node_domains_file}" 2>/dev/null || true
				if type reload_dns_process >/dev/null 2>&1; then
					need_dns_reload="1"
				fi
			fi
		elif [ -f "${node_domains_file}" ] && ! grep -Fxq "${ss_basic_server}" "${node_domains_file}" 2>/dev/null; then
			printf '%s\n' "${ss_basic_server}" >> "${node_domains_file}"
			if type reload_dns_process >/dev/null 2>&1; then
				need_dns_reload="1"
			fi
		fi
	fi

	[ -f /koolshare/ss/xray.json ] && cp -f /koolshare/ss/xray.json "${backup_xray_json}" >/dev/null 2>&1 || true

	# 在子 shell 中执行配置生成，避免内部 close_in_five 触发 exit 1 绕过备份恢复
	local gen_rc=0
	if [ "${ss_basic_mode}" = "7" ]; then
		( creat_shunt_json ) || gen_rc=$?
	else
		case "${ss_basic_type}" in
		0) ( creat_xray_ss_json ) || gen_rc=$? ;;
		1) ( creat_ssr_json ) || gen_rc=$? ;;
		3) ( creat_vmess_json ) || gen_rc=$? ;;
		4) ( creat_vless_json ) || gen_rc=$? ;;
		5) ( creat_trojan_json ) || gen_rc=$? ;;
		8) ( creat_hy2_json ) || gen_rc=$? ;;
		esac
	fi
	if [ "${gen_rc}" != "0" ]; then
		[ -f "${backup_xray_json}" ] && mv -f "${backup_xray_json}" /koolshare/ss/xray.json >/dev/null 2>&1
		echo_date "[reload-proxy] 生成或校验代理配置失败（rc=${gen_rc}），已恢复旧配置并保留当前运行进程。"
		return 1
	fi

	if [ "${need_dns_reload}" = "1" ]; then
		echo_date "[reload-proxy] 新节点域名未在运行态直连列表中，先联动刷新 DNS 解析服务..."
		if ! ( unset_lock() { :; }; reload_dns_process ); then
			[ -f "${backup_xray_json}" ] && mv -f "${backup_xray_json}" /koolshare/ss/xray.json >/dev/null 2>&1
			echo_date "[reload-proxy] 联动刷新 DNS 失败，保留当前运行进程并回退完整重启。"
			return 1
		fi
		if [ -n "${ss_basic_server}" ] && is_domain "${ss_basic_server}" >/dev/null 2>&1; then
			if type refresh_current_node_server_ip_runtime >/dev/null 2>&1; then
				refresh_current_node_server_ip_runtime >/dev/null 2>&1 || true
			fi
			add_current_server_ip_to_ignlist "${CURRENT_NODE_SERVER_RESOLVED_IP:-${ss_basic_server_ip}}"
		fi
	fi
	rm -f "${backup_xray_json}" >/dev/null 2>&1

	if type record_chain_bypass_addrs_from_config >/dev/null 2>&1 && [ -s /koolshare/ss/xray.json ]; then
		record_chain_bypass_addrs_from_config /koolshare/ss/xray.json >/dev/null 2>&1 || true
	fi
	if [ -n "${FSS_CHAIN_EXTRA_BYPASS_IPS:-}" ] || [ -n "${FSS_IPV6_EXIT_SERVER_ADDR:-}" ]; then
		type add_wan_bypass_ips_to_ignlist >/dev/null 2>&1 && add_wan_bypass_ips_to_ignlist
	fi

	kill_proxy_only

	if [ "${ss_basic_mode}" = "7" ]; then
		start_xray || return 1
	else
		case "${ss_basic_type}" in
		0|3|4) start_xray || return 1 ;;
		1) start_ssr_redir || return 1 ;;
		5) start_trojan || return 1 ;;
		6) start_naive || return 1 ;;
		7) start_tuic || return 1 ;;
		8) start_hy2 || return 1 ;;
		9) start_anytls || return 1 ;;
		*) return 1 ;;
		esac
	fi

	get_proxy_server_ip >/dev/null 2>&1 || true
	write_numbers >/dev/null 2>&1 || true
	type fss_record_node_name_snapshot >/dev/null 2>&1 && fss_record_node_name_snapshot
	if [ -z "${FSS_FAILOVER_TARGET_NODE:-}" ] && [ "${ss_basic_mode}" = "7" ] && [ "${ss_basic_shunt_hot_reload}" = "1" ] && [ -x "/koolshare/scripts/ss_shunt_hot_reload.sh" ]; then
		sh /koolshare/scripts/ss_shunt_hot_reload.sh seed >/dev/null 2>&1 || true
	fi
	echo_date "-------------------- [fail-closed] 代理主程序轻量重载完毕 --------------------"
	return 0
}

reload_node_only() {
	local FSS_PARTIAL_RELOAD=1
	local FSS_FAIL_CLOSED_RESTART=1
	local hot="${FSS_SHUNT_HOT_SCRIPT:-/koolshare/scripts/ss_shunt_hot_reload.sh}"
	local hot_single="${FSS_XRAY_HOT_SWITCH_SCRIPT:-/koolshare/scripts/ss_xray_hot_switch.sh}"
	local dns_flag="${HOT_NEED_DNS_RELOAD_FILE:-/tmp/fancyss_shunt_hot_reload/need_dns_reload}"
	local hot_single_dns_flag="${HOT_SINGLE_NEED_DNS_RELOAD_FILE:-/tmp/fancyss_xray_hot_switch/need_dns_reload}"
	local applied_ts_file="${HOT_APPLIED_RULE_TS_FILE:-${HOT_STATE_DIR:-/tmp/fancyss_shunt_hot_reload}/applied_rule_ts}"
	local target_id=""
	local shunt_default_raw=""
	local cur_rule_ts=""
	local _hot_tfo="0"
	local _fp_x_conf="" _fp_x_sig="" _fp_x_jsig="" _fp_x_pid="" _fp_x_proc=""
	local _ipv6_node_hot_only="0"

	echo_date "-------------------- [fast-switch] 轻量切换节点 --------------------"
	if [ "${ss_basic_status}" != "1" ] || [ -f "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending" ]; then
		echo_date "[reload-node] 服务未处于稳态运行，回退完整重启。"
		return 1
	fi
	if ! iptables -t nat -C PREROUTING -p tcp -j SHADOWSOCKS >/dev/null 2>&1; then
		echo_date "[reload-node] 未检测到在位的 SHADOWSOCKS 防火墙入口，回退完整重启。"
		return 1
	fi
	if iptables -t filter -L FSS_FC_GUARD >/dev/null 2>&1 || { type ip6tables >/dev/null 2>&1 && ip6tables -t filter -L FSS_FC_GUARD6 >/dev/null 2>&1; }; then
		echo_date "[reload-node] 检测到未卸载的 Fail-Closed 保护链，回退完整重启。"
		return 1
	fi

	FSS_CURRENT_NODE_ENV_LOADED=0
	fss_base_load_current_node_env || return 1
	refresh_runtime_context
	init_protocol_config_paths
	if type validate_chain_proxy_preflight >/dev/null 2>&1 && ! validate_chain_proxy_preflight; then
		echo_date "[reload-node] 链式代理预检未通过，回退完整重启。"
		return 1
	fi
	if type preflight_ipv6_runtime_state >/dev/null 2>&1 && ! preflight_ipv6_runtime_state; then
		echo_date "[reload-node] IPv6 运行状态目录预检未通过，回退完整重启。"
		return 1
	fi
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_xray_node_hot_switch:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6:-0}" = "1" ] && [ "${ss_basic_proxy_ipv6_outbound:-}" = "node" ]; then
		_ipv6_node_hot_only="1"
	fi
	if ! firewall_profile_matches "${_ipv6_node_hot_only}"; then
		echo_date "[reload-node] 目标节点与活动防火墙配置不一致，回退完整重启。"
		return 1
	fi
	if type runtime_node_profile_matches >/dev/null 2>&1 && ! runtime_node_profile_matches; then
		echo_date "[reload-node] 目标节点 DNS 方案、机场特调或 UDP 中继能力与运行态不一致，回退完整重启。"
		return 1
	fi

	# Tier 1 (hot): Mode 7 Xray API zero-restart default node switch
	# Only use stage_default_node when fallback is synced to target_id (never overwrite DIRECT/custom fallback).
	if [ "${ss_basic_mode}" = "7" ] && [ "${ss_basic_shunt_hot_reload:-0}" = "1" ] && [ -x "${hot}" ]; then
		target_id="${ssconf_basic_node:-}"
		[ -n "${target_id}" ] || target_id="$(fss_get_current_node_id 2>/dev/null || true)"
		shunt_default_raw="${ss_basic_shunt_default_node:-}"
		[ -n "${shunt_default_raw}" ] || shunt_default_raw="$(dbus get ss_basic_shunt_default_node 2>/dev/null || true)"
		case "${target_id}" in
		''|*[!0-9]*)
			;;
		*)
			if [ -z "${shunt_default_raw}" ] || [ "${shunt_default_raw}" = "${target_id}" ]; then
				if sh "${hot}" stage_default_node "${target_id}"; then
					if [ ! -f "${dns_flag}" ] || ( unset_lock() { :; }; reload_dns_process ); then
						rm -f "${dns_flag}" >/dev/null 2>&1 || true
						if [ -f "${applied_ts_file}" ]; then
							cur_rule_ts="${ss_basic_shunt_rule_ts:-$(dbus get ss_basic_shunt_rule_ts 2>/dev/null || true)}"
							[ -n "${cur_rule_ts}" ] && printf '%s\n' "${cur_rule_ts}" > "${applied_ts_file}" 2>/dev/null || true
						fi
						write_numbers >/dev/null 2>&1 || true
						type fss_record_node_name_snapshot >/dev/null 2>&1 && fss_record_node_name_snapshot
						dbus set ss_heart_beat=1 >/dev/null 2>&1 || true
						echo_date "[reload-node] 已通过 Xray API 热切换至节点 #${target_id}（hot，未重启代理与防火墙）。"
						return 0
					fi
					echo_date "[reload-node] 模式 7 热切换后联动刷新 DNS 失败，降级尝试轻量重载代理..."
				else
					echo_date "[reload-node] 模式 7 热切换未命中条件，降级尝试轻量重载代理..."
				fi
			else
				echo_date "[reload-node] 模式 7 兜底出站（${shunt_default_raw}）与主节点 #${target_id} 独立，降级轻量重载代理以保留兜底策略。"
			fi
			;;
		esac
	fi

	# Tier 1b (hot): Non-Mode-7 Xray API zero-restart single-node outbound switch (opt-in via ss_basic_xray_node_hot_switch=1)
	if [ "${ss_basic_mode}" != "7" ] && [ "${ss_basic_xray_node_hot_switch:-0}" = "1" ] && [ -x "${hot_single}" ]; then
		target_id="${ssconf_basic_node:-}"
		[ -n "${target_id}" ] || target_id="$(fss_get_current_node_id 2>/dev/null || true)"
		case "${target_id}" in
		''|*[!0-9]*)
			;;
		*)
			case "${ss_basic_type}" in
			0|3|4|5|8)
				if [ "${ss_basic_type}" != "0" ] || [ "${ss_basic_ss_obfs}" != "tls" ]; then
					local _hot_rc=0
					local _node_domains_file="${FSS_NODE_DIRECT_RUNTIME_FILE:-/tmp/ss_node_domains.txt}"
					local _domains_bak="" _domains_existed="0" _unlisted_d=""
					rm -f "${hot_single_dns_flag}" >/dev/null 2>&1 || true
					HOT_NEED_DNS_RELOAD_FILE="${hot_single_dns_flag}" HOT_NODE_DOMAINS_FILE="${_node_domains_file}" sh "${hot_single}" stage "${target_id}" || _hot_rc=$?
					if [ "${_hot_rc}" = "2" ] && [ -s "${hot_single_dns_flag}" ]; then
						echo_date "[reload-node] 检测到未收录节点域名，先联动刷新 DNS 解析服务再执行无重启热切..."
						_domains_bak="${_node_domains_file}.hotbak.$$"
						if [ -f "${_node_domains_file}" ]; then
							_domains_existed="1"
							cp -p "${_node_domains_file}" "${_domains_bak}" >/dev/null 2>&1 || true
						fi
						while IFS= read -r _unlisted_d; do
							[ -n "${_unlisted_d}" ] || continue
							if [ ! -f "${_node_domains_file}" ] || ! grep -Fxq "${_unlisted_d}" "${_node_domains_file}" 2>/dev/null; then
								printf '%s\n' "${_unlisted_d}" >> "${_node_domains_file}" 2>/dev/null || true
							fi
						done < "${hot_single_dns_flag}"
						rm -f "${hot_single_dns_flag}" >/dev/null 2>&1 || true
						if ( unset_lock() { :; }; reload_dns_process ); then
							rm -f "${_domains_bak}" >/dev/null 2>&1 || true
							_hot_rc=0
							HOT_NEED_DNS_RELOAD_FILE="${hot_single_dns_flag}" HOT_NODE_DOMAINS_FILE="${_node_domains_file}" sh "${hot_single}" stage "${target_id}" || _hot_rc=$?
						else
							if [ "${_domains_existed}" = "1" ] && [ -f "${_domains_bak}" ]; then
								mv -f "${_domains_bak}" "${_node_domains_file}" >/dev/null 2>&1 || true
							else
								rm -f "${_node_domains_file}" "${_domains_bak}" >/dev/null 2>&1 || true
							fi
							echo_date "[reload-node] 切换前联动刷新 DNS 失败，已恢复节点域名列表并降级尝试轻量重载代理..."
							_hot_rc=1
						fi
					fi
					rm -f "${hot_single_dns_flag}" >/dev/null 2>&1 || true
					if [ "${_hot_rc}" = "0" ]; then
						if [ "${LINUX_VER:-}" != "26" ] && [ -w "${FSS_TCP_FASTOPEN_FILE:-/proc/sys/net/ipv4/tcp_fastopen}" ]; then
							case "${ss_basic_type}" in
							5) _hot_tfo="${ss_basic_trojan_tfo:-0}" ;;
							8) _hot_tfo="${ss_basic_hy2_tfo:-0}" ;;
							*) _hot_tfo="${ss_basic_tfo:-0}" ;;
							esac
							if [ "${_hot_tfo}" = "1" ]; then
								echo 3 > "${FSS_TCP_FASTOPEN_FILE:-/proc/sys/net/ipv4/tcp_fastopen}" 2>/dev/null || true
							else
								echo 1 > "${FSS_TCP_FASTOPEN_FILE:-/proc/sys/net/ipv4/tcp_fastopen}" 2>/dev/null || true
							fi
						fi
						if [ "${ss_basic_fp_reuse_xray:-0}" = "1" ] && type fss_fp_xray_input_sig >/dev/null 2>&1; then
							_fp_x_conf="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
							_fp_x_sig="$(fss_fp_xray_input_sig "${_fp_x_conf}" 2>/dev/null || true)"
							_fp_x_jsig="$(fss_fp_file_sig "${_fp_x_conf}" 2>/dev/null || true)"
							_fp_x_pid="$(pidof xray 2>/dev/null | awk 'NF == 1 {print $1}')"
							[ -n "${_fp_x_pid}" ] && _fp_x_proc="$(fss_fp_proc_identity "${_fp_x_pid}" 2>/dev/null || true)"
							if [ -n "${_fp_x_sig}" ] && [ -n "${_fp_x_jsig}" ] && [ -n "${_fp_x_proc}" ]; then
								fss_fp_publish xray "${_fp_x_sig}" >/dev/null 2>&1 || true
								fss_fp_publish xray_json "${_fp_x_jsig}" >/dev/null 2>&1 || true
								fss_fp_publish xray_proc_id "${_fp_x_proc}" >/dev/null 2>&1 || true
							else
								type fss_fp_clear_xray >/dev/null 2>&1 && fss_fp_clear_xray
							fi
						fi
						type get_proxy_server_ip >/dev/null 2>&1 && get_proxy_server_ip >/dev/null 2>&1 || true
						write_numbers >/dev/null 2>&1 || true
						type fss_record_node_name_snapshot >/dev/null 2>&1 && fss_record_node_name_snapshot
						dbus set ss_heart_beat=1 >/dev/null 2>&1 || true
						echo_date "[reload-node] 已通过 Xray API 无重启热切换至节点 #${target_id}（hot，未重启代理与防火墙）。"
						return 0
					fi
					echo_date "[reload-node] 单节点热切换未命中条件，降级尝试轻量重载代理..."
				fi
				;;
			esac
			;;
		esac
	fi

	# Dedicated IPv6 node exit only allows zero-restart Tier 1b hot switch; degrade directly to full restart on miss
	if [ "${_ipv6_node_hot_only}" = "1" ]; then
		echo_date "[reload-node] 独立 IPv6 出口模式下无重启热切未命中，回退 Fail-Closed 完整重启。"
		return 1
	fi

	# Tier 2 (light): proxy-only restart preserving firewall/ipset/dnsmasq/DNS/status/cron
	if ( unset_lock() { :; }; reload_proxy_only ); then
		dbus set ss_heart_beat=1 >/dev/null 2>&1 || true
		echo_date "[reload-node] 节点轻量切换完成（light，已复用防火墙、ipset 与 DNS 服务）。"
		return 0
	fi

	echo_date "[reload-node] 轻量切换未通过，回退 Fail-Closed 完整重启。"
	return 1
}

# Run under koolss.lock. Configuration generation reads the candidate locally until recovery succeeds.
failover_switch() {
	local reason="$1" previous="$2" target="$3"
	local next_rule_ts="" actual_node=""
	local FSS_FAILOVER_TARGET_NODE="" default_spec=""
	local ss_basic_shunt_default_node="${ss_basic_shunt_default_node}"
	local rollback_ok=1 old_default="" old_identity="" recovery="" hot="/koolshare/scripts/ss_shunt_hot_reload.sh"
	local dns_flag="/tmp/fancyss_shunt_hot_reload/need_dns_reload"
	case "${reason}" in switch_backup|switch_next|switch_fastest) ;; *) return 1 ;; esac
	case "${target}" in ''|*[!0-9]*) return 1 ;; esac
	[ "$(dbus get ss_basic_enable)" = "1" ] && [ "$(dbus get ss_basic_status)" = "1" ] || return 1
	[ "$(dbus get ss_basic_mode)" = "${ss_basic_mode}" ] || return 1
	[ "${previous}" != "${target}" ] && [ "$(fss_get_current_node_id)" = "${previous}" ] || return 1
	[ "${reason}" != "switch_backup" ] || [ "$(fss_get_failover_node_id)" = "${target}" ] || return 1
	fss_node_id_exists "${target}" || return 1
	if [ "${ss_basic_mode}" = "7" ]; then
		fss_require_shunt_lib && fss_shunt_target_is_proxy_node "${target}" || {
			echo_date "[failover] 节点 ${target} 不支持当前分流模式，保留主备选择。"
			return 1
		}
		default_spec="$(fss_shunt_get_effective_default_spec "${target}")" || return 1
		case "${default_spec}" in
		"${target}":*) fss_chain_resolve_target_hops "${target}" "${default_spec#*:}" >/dev/null || {
			echo_date "[failover] 备用节点兜底前置校验失败：${FSS_CHAIN_ERROR_REASON}"
			return 1
		} ;;
		"${target}") ;;
		*) return 1 ;;
		esac
		old_default="$(dbus get "${FSS_SHUNT_DEFAULT_NODE_DBUS_KEY}")" || return 1
		old_identity="$(dbus get "${FSS_SHUNT_DEFAULT_NODE_IDENTITY_DBUS_KEY}")" || return 1
		next_rule_ts="$(fss_next_ts_ms "${ss_basic_shunt_rule_ts:-}")" || return 1
		[ -n "${next_rule_ts}" ] || return 1
		ss_basic_shunt_default_node="${target}"
	fi
	FSS_FAILOVER_TARGET_NODE="${target}"
	fss_base_load_current_node_env || return 1

	# Check before any API write or proxy stop. A pre-existing outage must
	# not trigger a destructive rollback of a service we have not touched.
	preflight_ipv6_runtime_state || {
		echo_date "[failover] 运行状态预检失败，保留原节点和防火墙。"
		return 1
	}

	# close_in_five exits its shell. Only the outer dispatcher may release the transaction lock.
	if firewall_profile_matches && { [ "${ss_basic_mode}" != "7" ] || [ ! -f "${dns_flag}" ]; }; then
		if [ "${ss_basic_mode}" = "7" ] && [ -x "${hot}" ] &&
			sh "${hot}" stage_default_node "${target}"; then
			if [ ! -f "${dns_flag}" ] || ( unset_lock() { :; }; reload_dns_process ); then
				recovery=hot
			fi
		fi
		if [ -z "${recovery}" ] && { [ "${ss_basic_mode}" != "7" ] || [ ! -f "${dns_flag}" ]; } &&
			( unset_lock() { :; }; reload_proxy_only ); then
			recovery=light
		fi
	fi
	if [ -z "${recovery}" ]; then
		# Bind the new watcher to the exact timestamp that will be committed under the lock.
		(
			unset_lock() { :; }
			[ "${ss_basic_mode}" != "7" ] || ss_basic_shunt_rule_ts="${next_rule_ts}"
			apply_ss
		) || return 2
		recovery=full
	fi

	FSS_FAILOVER_TARGET_NODE=""
	if fss_set_current_node_id "${target}" &&
		actual_node="$(fss_get_current_node_id)" && [ "${actual_node}" = "${target}" ] &&
		{ [ "${ss_basic_mode}" != "7" ] || fss_shunt_store_default_node "${target}"; } &&
		{ [ "${reason}" != "switch_backup" ] || fss_set_failover_node_id "${previous}"; } &&
		{ [ "${ss_basic_mode}" != "7" ] || dbus set ss_basic_shunt_rule_ts="${next_rule_ts}"; }; then
		if [ "${ss_basic_mode}" = "7" ]; then
			rm -f "${dns_flag}"
			if [ "${ss_basic_shunt_hot_reload}" = "1" ] && [ "${recovery}" != "hot" ]; then
				sh "${hot}" seed || echo_date "[failover] 分流热更新基线需重建。"
			fi
		fi
		[ "${recovery}" != "full" ] || check_status
		dbus set ss_heart_beat=1
		echo_date "[failover] 已切换至节点 ${target}（${recovery}）。"
		return 0
	fi

	echo_date "[failover] 节点选择写入失败，恢复原配置并重新启动。"
	fss_set_current_node_id "${previous}" || rollback_ok=0
	[ "${reason}" != "switch_backup" ] || fss_set_failover_node_id "${target}" || rollback_ok=0
	if [ "${ss_basic_mode}" = "7" ]; then
		dbus set "${FSS_SHUNT_DEFAULT_NODE_DBUS_KEY}=${old_default}" || rollback_ok=0
		dbus set "${FSS_SHUNT_DEFAULT_NODE_IDENTITY_DBUS_KEY}=${old_identity}" || rollback_ok=0
	fi
	if [ "${rollback_ok}" != "1" ]; then
		echo_date "[failover] DBus 回滚未完成，无法安全重启原节点。"
		return 3
	fi
	return 2
}

pick_start_stop_daemon(){
	for candidate in /sbin/start-stop-daemon /usr/sbin/start-stop-daemon /bin/start-stop-daemon /usr/bin/start-stop-daemon
	do
		[ -x "${candidate}" ] && {
			echo "${candidate}"
			return 0
		}
	done
	return 1
}

force_kill_pid(){
	local pid="$1"
	[ -n "${pid}" ] || return 0
	kill "${pid}" >/dev/null 2>&1
	sleep 1
	kill -9 "${pid}" >/dev/null 2>&1
}

get_ws_master_pid(){
	local pid=""
	if [ -f "${WS_PIDFILE}" ];then
		pid=$(cat "${WS_PIDFILE}" 2>/dev/null)
		if [ -n "${pid}" ] && kill -0 "${pid}" >/dev/null 2>&1; then
			echo "${pid}"
			return 0
		fi
	fi
	pid=$(ps w | grep -F "/koolshare/bin/websocketd --port=803 /koolshare/ss/websocket" | grep -v grep | awk 'NR==1{print $1}')
	[ -n "${pid}" ] && echo "${pid}"
}

cleanup_ws_shells_once(){
	local active_ws_pid="$1"
	local pid=""
	local ppid=""
	[ -n "${active_ws_pid}" ] || active_ws_pid="$(get_ws_master_pid)"
	ps w | grep -E '(/bin/sh|[[:space:]]sh)[[:space:]]+/koolshare/ss/websocket([[:space:]]|$)' | grep -v grep | awk '{print $1}' | while read -r pid
	do
		[ -n "${pid}" ] || continue
		ppid="$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/${pid}/status" 2>/dev/null | sed -n '1p')"
		if [ -n "${active_ws_pid}" ] && [ "${ppid}" = "${active_ws_pid}" ]; then
			continue
		fi
		force_kill_pid "${pid}"
	done
}

sync_ws_pidfile(){
	local active_ws_pid="$1"
	[ -n "${active_ws_pid}" ] || active_ws_pid="$(get_ws_master_pid)"
	if [ -n "${active_ws_pid}" ]; then
		echo "${active_ws_pid}" > "${WS_PIDFILE}" 2>/dev/null || true
	else
		rm -f "${WS_PIDFILE}" >/dev/null 2>&1 || true
	fi
}

start_ws(){
	local ssd=""
	local active_ws_pid=""
	active_ws_pid="$(get_ws_master_pid)"
	if [ -z "${active_ws_pid}" ] && [ -x "/koolshare/bin/websocketd" -a -f "/koolshare/ss/websocket" ];then
		ssd="$(pick_start_stop_daemon 2>/dev/null)"
		rm -f "${WS_PIDFILE}" >/dev/null 2>&1 || true
		if [ -n "${ssd}" ]; then
			"${ssd}" -S -q -b -m -p "${WS_PIDFILE}" -x /koolshare/bin/websocketd -- --port=803 /koolshare/ss/websocket
		else
			/koolshare/bin/websocketd --port=803 /koolshare/ss/websocket >/tmp/upload/websocketd.log 2>&1 &
			echo $! > "${WS_PIDFILE}"
		fi
	fi
	active_ws_pid="$(get_ws_master_pid)"
	sync_ws_pidfile "${active_ws_pid}"
	cleanup_ws_shells_once "${active_ws_pid}"
}

stop_ws(){
	local active_ws_pid=""
	active_ws_pid="$(get_ws_master_pid)"
	sync_ws_pidfile "${active_ws_pid}"
	cleanup_ws_shells_once "${active_ws_pid}"
}

# =========================================================================

case $ACTION in
start)
	# start on wan-start or post-mount (USB2JFFS)
	set_lock
	start_rc=0
	if [ "$ss_basic_enable" = "1" ]; then
		case "$0" in
		*M99shadowsocks.sh)
			post_mount_socks5=$(fss_socks5_open_bin 2>/dev/null)
			if [ -n "${post_mount_socks5}" ]; then
				logger "[软件中心]: post-mount检测到科学上网已运行(${post_mount_socks5})，跳过重复启动！"
				unset_lock
				exit 0
			fi
			logger "[软件中心]: post-mount补启动科学上网插件！"
			;;
		*)
			logger "[软件中心]: wan-start启动科学上网插件！"
			;;
		esac
		start_ws
		fss_run_logged "$LOG_FILE" /tmp/upload/ss_wan_log.txt apply_ss || start_rc=$?
		echo XU6J03M6 | tee -a "$LOG_FILE"
	else
		logger "[软件中心]: 科学上网插件未开启，不启动！"
	fi
	unset_lock
	exit "${start_rc}"
	;;
stop)
	set_lock
	disable_ss
	echo_date
	echo_date "你已经成功关闭科学上网服务~"
	echo_date "See you again!"
	echo_date
	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	unset_lock
	;;
restart)
	# start/restart by web or user
	set_lock
	start_ws
	apply_ss || { unset_lock; exit 1; }
	echo_date
	echo_date "Across the Great Wall we can reach every corner in the world!"
	echo_date
	echo_date ======================= 梅林固件 - 【科学上网】 ========================
	unset_lock
	;;
flush_nat)
		set_lock
		rm -f "${FSS_SHUNT_DNS_READY_FILE}" && flush_iptables
		unset_lock
		;;
start_nat)
	# start on nat-start
	start_rc=0
	SOCKS5_OPEN=$(fss_socks5_open_bin 2>/dev/null)
	if [ -z "${SOCKS5_OPEN}" ];then
		# 代理程序没有运行，可能是刚开机，不继续
		return 0
	fi
	set_lock
	if [ "$ss_basic_enable" = "1" ]; then
		logger "[软件中心]: nat-start触发fancyss重启！"
		true >"$LOG_FILE"
		fss_run_logged "$LOG_FILE" /tmp/upload/ss_nat_log.txt apply_ss_by_nat || start_rc=$?
		echo XU6J03M6 | tee -a "$LOG_FILE"
	fi
	unset_lock
	exit "${start_rc}"
	;;
restart_chinadns_ng)
	if ipv6_rule_policy_requires_restart; then
		set_lock
		apply_ss
		restart_rc=$?
		unset_lock
		exit "${restart_rc}"
	fi
	stop_dns_process
	prepare_shunt_ipv6_dns_filter && start_chinadns_ng && start_shunt_ipv6_dns_filter
	;;
reload_dns_process)
	set_lock
	reload_rc=0
	(
		FSS_PARTIAL_RELOAD=1
		FSS_FAIL_CLOSED_RESTART=1
		export FSS_PARTIAL_RELOAD FSS_FAIL_CLOSED_RESTART
		reload_dns_process
	) || reload_rc=$?
	unset_lock
	exit ${reload_rc}
	;;
refresh_node_direct_dns)
	set_lock
	reload_rc=0
	refresh_node_direct_dns || reload_rc=$?
	unset_lock
	exit "$reload_rc"
	;;
reload_scopes)
	set_lock
	reload_rc=0
	reload_scopes "$2" || reload_rc=$?
	unset_lock
	exit ${reload_rc}
	;;
failover_switch)
	# Open once, before changing the service. A missing log directory
	# during rollback must never skip recovery or the fail-closed cleanup.
	exec >> "${LOG_FILE}" 2>&1
	set_lock
	reload_rc=0
	# Isolate the candidate environment. Never release the lock between
	# failure and rollback, including when close_in_five exits a subshell.
	( failover_switch "$2" "$3" "$4" ) || reload_rc=$?
	if [ "${reload_rc}" = 2 ] || [ "${reload_rc}" = 3 ]; then
		rollback_rc=1
		if [ "${reload_rc}" = 2 ]; then
			rollback_rc=0
			(
				unset_lock() { :; }
				install_fail_closed_guard || exit 1
				[ "$(dbus get ss_basic_enable)" = 1 ] && rollback_node="$(fss_get_current_node_id)" &&
					[ "${rollback_node}" = "$3" ] || exit 1
				apply_ss "$3"
			) || rollback_rc=$?
		fi
		case "${rollback_rc}" in
		0) echo_date "[failover] 已恢复原节点 $3。" ;;
		3) echo_date "[failover] 已恢复原节点 $3，运行状态发布仍失败。" ;;
		*)
			echo_date "[failover] 恢复原节点失败，停止未提交的代理并保留保护链。"
			install_fail_closed_guard || echo_date "[failover] 无法安装保护链，请检查现有防火墙。"
			stop_ipv6_delayed_recovery
			clear_ipv6_runtime_state
			rm -f "${FSS_SHUNT_DNS_READY_FILE}" "${FSS_IPV6_RUNTIME_STATE_FILE}.status_pending"
			kill_proxy_only
			;;
		esac
	fi
	unset_lock
	exit ${reload_rc}
	;;
reload_proxy_only)
	set_lock
	reload_rc=0
	reload_proxy_only || reload_rc=$?
	unset_lock
	exit ${reload_rc}
	;;
reload_node)
	set_lock
	reload_rc=0
	reload_node_only || reload_rc=$?
	unset_lock
	exit ${reload_rc}
	;;
recover_ipv6)
	set_lock
	reload_rc=0
	recover_ipv6 "$2" "$3" >> "${LOG_FILE}" 2>&1 || reload_rc=$?
	unset_lock
	exit ${reload_rc}
	;;
esac
