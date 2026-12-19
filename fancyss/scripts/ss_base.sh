#!/bin/sh

# fancyss script for asuswrt/merlin based router with software center

# 此脚本用以获取fancyss插件的所有数据 + 节点数据
# 同时可以存放一些公用的函数
# 其他脚本如果需要获取节点数据的，只需要引用本脚本即可！无需单独去拿插件数据
# 引用方法：source /koolshare/scripts/ss_base.sh

export KSROOT=/koolshare
source $KSROOT/scripts/base.sh
source $KSROOT/scripts/ss_node_common.sh
FSS_SHUNT_LIB_LOADED=0
fss_require_shunt_lib() {
	[ "${FSS_SHUNT_LIB_LOADED}" = "1" ] && return 0
	[ -f "$KSROOT/scripts/ss_node_shunt.sh" ] || return 1
	. "$KSROOT/scripts/ss_node_shunt.sh"
	FSS_SHUNT_LIB_LOADED=1
}
[ "${FSS_BASE_SKIP_SHUNT_SOURCE:-0}" = "1" ] || fss_require_shunt_lib >/dev/null 2>&1 || true
NEW_PATH=$(echo $PATH|tr ':' '\n'|sed '/opt/d;/mmc/d'|awk '!a[$0]++'|tr '\n' ':'|sed '$ s/:$//')
export PATH=${NEW_PATH}
source helper.sh
if [ "${FSS_BASE_SKIP_DBUS_EXPORT:-0}" != "1" ]; then
	fss_cleanup_acl_default_port_keys >/dev/null 2>&1
	eval $(dbus export ss | sed 's/export //' | sed 's/;export /\n/g;' | sed '/ssconf_.*$/d'|sed 's/^/export /' | tr '\n' ';')
	export FSS_GLOBAL_BASIC_MODE="${ss_basic_mode}"
fi
AIRPORT_DNS_ACTIVE="0"
AIRPORT_DNS_CURRENT_MATCHED="0"
AIRPORT_DNS_AIRPORT_IDENTITY=""
AIRPORT_DNS_AIRPORT_LABEL=""
AIRPORT_DNS_PREFERRED_PLAN=""
unset usb2jffs_time_hour
unset usb2jffs_week
unset usb2jffs_title
unset usb2jffs_day
unset usb2jffs_rsync
unset usb2jffs_sync
unset usb2jffs_inter_day
unset usb2jffs_inter_pre
unset usb2jffs_version
unset usb2jffs_mount_path
unset usb2jffs_inter_hour
unset usb2jffs_time_min
unset usb2jffs_inter_min
unset usb2jffs_backupfile_name
unset usb2jffs_backup_file
unset usb2jffs_mtd_jffs
unset usb2jffs_warn_2
unset DEVICENAME
unset DEVNAME
unset DEVPATH
unset DEVTYPE
unset INTERFACE
unset PRODUCT
unset USBPORT
unset SUBSYSTEM
unset SEQNUM
unset MAJOR
unset MINOR
unset SHLVL
unset TERM

alias echo_date='echo 【$(TZ=UTC-8 date -R +%Y%m%d\ %X)】:'

get_runtime_proxy_mode() {
	local mode="${ss_basic_mode}"

	if [ "${ss_basic_mode}" = "7" ] && ! type fss_shunt_effective_mode >/dev/null 2>&1; then
		fss_require_shunt_lib >/dev/null 2>&1 || true
	fi
	if type fss_shunt_effective_mode >/dev/null 2>&1; then
		mode="$(fss_shunt_effective_mode 2>/dev/null)"
		[ -n "${mode}" ] || mode="${ss_basic_mode}"
	fi
	echo "${mode}"
}

get_fancyss_default_furl() {
	echo "http://www.google.com/generate_204"
}

get_fancyss_default_curl() {
	echo "http://connectivitycheck.platform.hicloud.com/generate_204"
}

get_pkg_meta_from_file() {
	local file_path="$1"
	local field="$2"
	[ -f "${file_path}" ] || return 1
	tr -d '\r' < "${file_path}" | grep -Eo "PKG_${field}=.+" | awk -F "=" '{print $2}' | sed 's/"//g' | sed -n '1p'
}

get_pkg_meta() {
	local field="$1"
	local dbus_key="ss_basic_pkg_$(echo "${field}" | tr 'A-Z' 'a-z')"
	local value=""
	value="$(dbus get "${dbus_key}")"
	if [ -z "${value}" ];then
		value="$(get_pkg_meta_from_file /koolshare/webs/Module_shadowsocks.asp "${field}")"
	fi
	echo "${value}"
}

get_pkg_name() {
	get_pkg_meta "NAME"
}

get_pkg_arch() {
	get_pkg_meta "ARCH"
}

get_pkg_type() {
	get_pkg_meta "TYPE"
}

get_pkg_exta() {
	get_pkg_meta "EXTA"
}

get_pkg_full_name() {
	echo "$(get_pkg_name)_$(get_pkg_arch)_$(get_pkg_type)$(get_pkg_exta)"
}

FSS_BASE_DNS_LIB_LOADED=0
fss_require_base_dns() {
	[ "${FSS_BASE_DNS_LIB_LOADED}" = "1" ] && return 0
	[ -f "$KSROOT/scripts/ss_base_dns.sh" ] || return 1
	. "$KSROOT/scripts/ss_base_dns.sh"
	FSS_BASE_DNS_LIB_LOADED=1
}

fss_base_apply_node_no_udp() {
	if [ "${ss_basic_type}" == "6" ] || [ "${ss_basic_type}" == "9" ];then
		mangle=0
	fi
}

fss_base_apply_node_derived_env() {
	# 在同一进程中改选节点时，从 ACL 设置重新应用协议能力。
	[ -z "${FSS_ACL_MANGLE:-}" ] || mangle="${FSS_ACL_MANGLE}"
	if [ "${ss_basic_type}" == "6" ];then
		if [ "$(fss_detect_storage_schema 2>/dev/null)" = "2" ]; then
			ss_basic_password="${ss_basic_naive_pass}"
		else
			ss_basic_password=$(echo ${ss_basic_naive_pass} | base64_decode)
		fi
		ss_basic_server=${ss_basic_naive_server}
	elif [ "${ss_basic_type}" == "8" ];then
		ss_basic_server=${ss_basic_hy2_server}
	elif [ "${ss_basic_type}" == "9" ];then
		ss_basic_password="${ss_basic_anytls_pass}"
		ss_basic_server=${ss_basic_anytls_server}
	else
		if [ "$(fss_detect_storage_schema 2>/dev/null)" = "2" ]; then
			:
		else
			ss_basic_password=$(echo ${ss_basic_password} | base64_decode)
		fi
	fi
	ss_basic_server_orig=${ss_basic_server}
	if [ "${ss_basic_block_webrtc:-0}" = "1" ] && [ "${ss_basic_block_webrtc_action:-reject}" = "proxy" ];then
		mangle=1
	fi

	fss_base_apply_node_no_udp
}

fss_base_load_current_node_env() {
	[ "${FSS_CURRENT_NODE_ENV_LOADED:-0}" = "1" ] && return 0
	local cur_node=""
	local base_1=""
	local base_2=""
	if [ "${ss_basic_mode}" = "7" ]; then
		fss_require_shunt_lib >/dev/null 2>&1 || true
	fi
	if [ "${ss_basic_mode}" = "7" ] && type fss_shunt_resolve_default_node_id >/dev/null 2>&1; then
		fss_shunt_resolve_default_node_id >/dev/null 2>&1 || true
		cur_node="${FSS_SHUNT_DEFAULT_NODE_ID_PICK}"
	elif [ "${ss_basic_mode}" = "7" ] && type fss_shunt_get_default_node_id >/dev/null 2>&1; then
		cur_node=$(fss_shunt_get_default_node_id)
	elif type fss_resolve_current_node_id >/dev/null 2>&1; then
		fss_resolve_current_node_id >/dev/null 2>&1 || true
		cur_node="${FSS_CURRENT_NODE_ID_RESULT}"
	else
		cur_node=$(fss_get_current_node_id)
	fi
	base_1="name type mode server port method password ss_obfs ss_obfs_host rss_protocol rss_protocol_param rss_obfs rss_obfs_param v2ray_uuid v2ray_alterid v2ray_security v2ray_network v2ray_headtype_tcp v2ray_headtype_kcp v2ray_headtype_quic v2ray_grpc_mode v2ray_grpc_authority v2ray_network_path v2ray_network_host v2ray_kcp_seed v2ray_network_security v2ray_network_security_ai v2ray_network_security_sni v2ray_mux_concurrency v2ray_json xray_uuid xray_encryption xray_flow xray_network xray_headtype_tcp xray_headtype_kcp xray_headtype_quic xray_grpc_mode xray_grpc_authority xray_xhttp_mode xray_network_path xray_network_host xray_kcp_seed xray_network_security xray_network_security_ai xray_network_security_sni xray_pcs xray_vcn xray_svn xray_fingerprint xray_show xray_publickey xray_shortid xray_spiderx xray_prot xray_alterid xray_json tuic_json"
	base_2="v2ray_use_json v2ray_mux_enable v2ray_network_security_alpn_h2 v2ray_network_security_alpn_http xray_use_json xray_network_security_alpn_h2 xray_network_security_alpn_h3 xray_network_security_alpn_http trojan_ai trojan_uuid trojan_sni trojan_pcs trojan_vcn trojan_tfo trojan_plugin trojan_obfs trojan_obfshost trojan_obfsuri naive_prot naive_server naive_port naive_user naive_pass hy2_server hy2_port hy2_pass hy2_up hy2_dl hy2_obfs hy2_obfs_pass hy2_sni hy2_pcs hy2_vcn hy2_svn hy2_ai hy2_tfo hy2_cg anytls_server anytls_port anytls_pass anytls_sni anytls_ai"
	[ -z "${FSS_FAILOVER_TARGET_NODE:-}" ] || [ "${cur_node}" = "${FSS_FAILOVER_TARGET_NODE}" ] || return 1
	if [ -n "${FSS_FAILOVER_TARGET_NODE:-}" ] || { [ -n "${FSS_NODE_CURRENT_ID:-}" ] && [ "${FSS_NODE_CURRENT_ID}" != "${cur_node}" ]; }; then
		local field=""
		for field in ${base_1} ${base_2}; do
			[ "${field}" = "mode" ] || unset "ss_basic_${field}"
		done
	fi
	fss_export_current_node_env "${cur_node}" ${base_1} ${base_2} || return 1
	unset ss_basic_dialer_proxy ss_basic_dialer_proxy_identity ss_basic_dialer_proxy_name ss_basic_dialer_proxy_unresolved
	if type fss_node_get_dialer_proxy_meta >/dev/null 2>&1 && fss_node_get_dialer_proxy_meta "${cur_node}" >/dev/null 2>&1; then
		export ss_basic_dialer_proxy="${FSS_NODE_DIALER_PROXY}"
		export ss_basic_dialer_proxy_identity="${FSS_NODE_DIALER_PROXY_IDENTITY}"
		export ss_basic_dialer_proxy_name="${FSS_NODE_DIALER_PROXY_NAME}"
		export ss_basic_dialer_proxy_unresolved="${FSS_NODE_DIALER_PROXY_UNRESOLVED}"
	fi
	ssconf_basic_node=${cur_node}
	export ss_basic_mode="${FSS_GLOBAL_BASIC_MODE}"
	if [ "$(fss_detect_storage_schema)" = "2" ];then
		ss_failover_s4_3=$(fss_get_failover_node_id)
		export ss_failover_s4_3
	fi
	fss_base_apply_node_derived_env
	FSS_CURRENT_NODE_ENV_LOADED=1
}

[ "${FSS_BASE_EAGER_NODE_ENV:-1}" = "1" ] && fss_base_load_current_node_env
# ------------------------------------------------
mangle=0

resolve_acl_udp_flag() {
	local udp_flag="$1"
	local proxy_mode="$2"
	if [ "${proxy_mode}" == "3" ];then
		echo "1"
		return
	fi
	if [ -z "${udp_flag}" ];then
		if [ "${ss_basic_udpall}" == "1" ];then
			udp_flag="1"
		else
			udp_flag="0"
		fi
	fi
	echo "${udp_flag}"
}

normalize_acl_default_mode_raw() {
	case "$1" in
	follow | "")
		echo "follow"
		;;
	0)
		echo "0"
		;;
	2)
		# default ACL rule only supports follow-current-mode or no-proxy
		echo "follow"
		;;
	1 | 3 | 5 | 6)
		# legacy default-rule proxy modes are normalized to follow-current-mode
		echo "follow"
		;;
	*)
		echo "follow"
		;;
	esac
}

resolve_acl_default_mode() {
	local has_custom_rules="$1"
	local raw_mode
	local current_mode

	current_mode="$(get_runtime_proxy_mode)"
	raw_mode=$(normalize_acl_default_mode_raw "${ss_acl_default_mode}")
	if [ "${has_custom_rules}" = "1" ];then
		if [ "${raw_mode}" = "follow" ];then
			echo "${current_mode}"
		else
			echo "${raw_mode}"
		fi
	else
		echo "${current_mode}"
	fi
}

is_legacy_acl_default_follow_profile() {
	[ "$(normalize_acl_default_mode_raw "${ss_acl_default_mode}")" = "follow" ] || return 1
	[ "${ss_acl_default_mode_format}" != "2" ]
}

resolve_acl_default_udp_raw() {
	if is_legacy_acl_default_follow_profile;then
		echo "0"
	else
		echo "${ss_acl_default_udp}"
	fi
}

resolve_acl_default_ports_raw() {
	if is_legacy_acl_default_follow_profile;then
		echo "22,80,443,8080,8443"
	else
		echo "${ss_acl_default_ports}"
	fi
}

resolve_acl_ports() {
	local raw_ports="$1"
	local proxy_mode="$2"
	if [ -z "${raw_ports}" ];then
		case "${proxy_mode}" in
		0 | 3)
			raw_ports="all"
			;;
		1)
			raw_ports="80,443"
			;;
		*)
			raw_ports="22,80,443,8080,8443"
			;;
		esac
	fi
	if [ "${proxy_mode}" = "0" ] || [ "${proxy_mode}" = "3" ];then
		echo "all"
	else
		echo "${raw_ports}"
	fi
}

cleanup_acl_rule() {
	local acl="$1"
	local field=""
	for field in ip mac name mode port udp quic
	do
		dbus remove ss_acl_${field}_${acl}
		unset ss_acl_${field}_${acl}
	done
}

get_acl_host_ip() {
	local acl_ip="$1"
	case "${acl_ip}" in
	*/*)
		echo "${acl_ip%/*}"
		;;
	*)
		echo "${acl_ip}"
		;;
	esac
}

acl_is_cidr_rule() {
	case "$1" in
	*/*)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

is_valid_acl_mac() {
	echo "$1" | grep -Eiq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
}

normalize_acl_mac() {
	local acl_mac=$(echo "$1" | tr 'A-F' 'a-f')
	if is_valid_acl_mac "${acl_mac}"; then
		echo "${acl_mac}"
	fi
}

get_arp_mac_by_ip() {
	local host_ip="$(get_acl_host_ip "$1")"
	local acl_mac=""
	acl_mac=$(arp -n 2>/dev/null | awk -v target="(${host_ip})" '$2 == target {print $4; exit}')
	if [ -z "${acl_mac}" ]; then
		acl_mac=$(ip neigh show 2>/dev/null | awk -v target="${host_ip}" '$1 == target {for (i = 1; i <= NF; i++) if ($i == "lladdr") {print $(i + 1); exit}}')
	fi
	normalize_acl_mac "${acl_mac}"
}

resolve_acl_mac() {
	local acl="$1"
	local acl_ip=""
	local orig_mac=""
	local acl_mac=""
	case "${acl}" in
	''|*[!0-9]*) return 1 ;;
	esac
	eval acl_ip=\$ss_acl_ip_${acl}
	eval orig_mac=\$ss_acl_mac_${acl}
	acl_mac="${orig_mac}"

	acl_mac=$(normalize_acl_mac "${acl_mac}")
	if acl_is_cidr_rule "${acl_ip}"; then
		if [ -n "${orig_mac}" ] && [ "${FSS_BASE_READONLY_ACL:-0}" != "1" ]; then
			dbus remove ss_acl_mac_${acl}
		fi
		unset ss_acl_mac_${acl}
		return 1
	fi

	if [ -z "${acl_mac}" ]; then
		acl_mac=$(get_arp_mac_by_ip "${acl_ip}")
	fi

	if [ -n "${acl_mac}" ]; then
		if [ "${acl_mac}" != "${orig_mac}" ] && [ "${FSS_BASE_READONLY_ACL:-0}" != "1" ]; then
			dbus set ss_acl_mac_${acl}=${acl_mac}
		fi
		eval ss_acl_mac_${acl}="${acl_mac}"
		echo "${acl_mac}"
		return 0
	fi

	if [ -n "${orig_mac}" ] && [ "${FSS_BASE_READONLY_ACL:-0}" != "1" ]; then
		dbus remove ss_acl_mac_${acl}
	fi
	unset ss_acl_mac_${acl}
	return 1
}

is_valid_acl_source() {
	local acl_ip="$1"
	local host_ip="${acl_ip}"
	local prefix="32"
	local octet=""

	case "${acl_ip}" in
	*/*)
		host_ip="${acl_ip%/*}"
		prefix="${acl_ip##*/}"
		case "${prefix}" in
		''|*[!0-9]*)
			return 1
			;;
		esac
		[ "${prefix}" -ge 0 ] && [ "${prefix}" -le 32 ] || return 1
		;;
	esac

	echo "${host_ip}" | grep -Eq "^([0-9]{1,3}[.]){3}[0-9]{1,3}$" || return 1
	for octet in $(echo "${host_ip}" | tr '.' ' ')
	do
		[ "${octet}" -ge 0 ] && [ "${octet}" -le 255 ] || return 1
	done
	return 0
}

get_acl_ip_mark() {
	local acl_ip="$1"
	local host_ip="${acl_ip}"
	local prefix="32"
	local o1 o2 o3 o4
	local m1 m2 m3 m4
	local n1 n2 n3 n4
	local rem

	case "${acl_ip}" in
	*/*)
		host_ip="${acl_ip%/*}"
		prefix="${acl_ip##*/}"
		;;
	esac

	IFS='.' read -r o1 o2 o3 o4 <<EOF
${host_ip}
EOF

	rem=${prefix}
	for idx in 1 2 3 4
	do
		local mask_val=0
		if [ "${rem}" -ge 8 ];then
			mask_val=255
			rem=$((rem - 8))
		elif [ "${rem}" -gt 0 ];then
			mask_val=$((256 - (1 << (8 - rem))))
			rem=0
		fi
		eval m${idx}=${mask_val}
	done

	n1=$((o1 & m1))
	n2=$((o2 & m2))
	n3=$((o3 & m3))
	n4=$((o4 & m4))
	printf "0x%02x%02x%02x%02x/0x%02x%02x%02x%02x\n" "${n1}" "${n2}" "${n3}" "${n4}" "${m1}" "${m2}" "${m3}" "${m4}"
}

is_acl_rule_complete() {
	local acl="$1"
	local acl_ip=""
	local acl_mode=""
	local acl_port=""
	case "${acl}" in
	''|*[!0-9]*) return 1 ;;
	esac
	eval acl_ip=\$ss_acl_ip_${acl}
	eval acl_mode=\$ss_acl_mode_${acl}
	eval acl_port=\$ss_acl_port_${acl}

	if [ -z "${acl_ip}" -o -z "${acl_mode}" -o -z "${acl_port}" ];then
		return 1
	fi

	is_valid_acl_source "${acl_ip}" || return 1
	return 0
}

get_acl_rule_indexes() {
	local all_acl_nu=$(dbus list ss_acl_mode_ | cut -d "=" -f 1 | cut -d "_" -f 4 | grep -E '^[0-9]+$' | sort -n)
	local valid_acl_nu=""
	local acl=""
	for acl in ${all_acl_nu}
	do
		if is_acl_rule_complete "${acl}";then
			resolve_acl_mac "${acl}" >/dev/null 2>&1
			valid_acl_nu="${valid_acl_nu} ${acl}"
		elif [ "${FSS_BASE_READONLY_ACL:-0}" != "1" ] && [ "${FSS_BASE_SKIP_DBUS_EXPORT:-0}" != "1" ]; then
			cleanup_acl_rule "${acl}"
		fi
	done
	echo ${valid_acl_nu}
}

if [ "${FSS_BASE_SKIP_DBUS_EXPORT:-0}" != "1" ]; then
	acl_nu=$(get_acl_rule_indexes)
	if [ -n "${acl_nu}" ];then
		default_mode=$(resolve_acl_default_mode 1)
	else
		default_mode=$(resolve_acl_default_mode 0)
	fi
	default_udp_flag=$(resolve_acl_udp_flag "$(resolve_acl_default_udp_raw)" "${default_mode}")
	if [ "${default_mode}" != "0" -a "${default_udp_flag}" == "1" ];then
		mangle=1
	fi

	for acl in ${acl_nu}
	do
		eval acl_mode=\$ss_acl_mode_${acl}
		eval acl_udp=\$ss_acl_udp_${acl}
		acl_udp=$(resolve_acl_udp_flag "${acl_udp}" "${acl_mode}")
		if [ "${acl_mode}" != "0" -a "${acl_udp}" == "1" ];then
			mangle=1
			break
		fi
	done

	if [ "${ss_basic_block_webrtc:-0}" = "1" ] && [ "${ss_basic_block_webrtc_action:-reject}" = "proxy" ];then
		mangle=1
	fi

	FSS_ACL_MANGLE="${mangle}"
	fss_base_apply_node_no_udp

	[ -z "$(dbus get ss_basic_furl)" ] && ss_basic_furl="$(get_fancyss_default_furl)"
	[ -z "$(dbus get ss_basic_curl)" ] && ss_basic_curl="$(get_fancyss_default_curl)"
fi

#----------------------------
fss_status_proxy_ipv6_flag() {
	local enabled="$(dbus get ss_basic_proxy_ipv6 2>/dev/null)"
	if [ "${enabled}" != "1" ]; then
		echo "0"
		return 0
	fi
	local outbound="$(dbus get ss_basic_proxy_ipv6_outbound 2>/dev/null)"
	local mode="$(dbus get ss_basic_mode 2>/dev/null)"
	local priority="$(dbus get ss_basic_proxy_ipv6_priority 2>/dev/null)"
	if [ "${outbound}" = "reject" ] && { [ "${mode}" != "7" ] || [ "${priority}" != "fallback" ]; }; then
		echo "0"
		return 0
	fi
	echo "1"
}

number_test(){
	case $1 in
		''|*[!0-9]*)
			echo 1
			;;
		*) 
			echo 0
			;;
	esac
}

cmd() {
	echo_date "$@"
	env -i PATH="${PATH}" "$@" >/dev/null 2>&1 &
}

run(){
	env -i PATH="${PATH}" "$@"
}

run_loud(){
	echo_date "$@"
	"$@"
}

run_bg(){
	env -i PATH="${PATH}" "$@" >/dev/null 2>&1 &
}

run_bg_detached(){
	env -i PATH="${PATH}" nohup "$@" </dev/null >/dev/null 2>&1 &
}

__timeout_init() {
	# Determine best available timeout implementation:
	# 1) system timeout (GNU/coreutils or BusyBox applet)
	# 2) busybox timeout applet (no symlink)
	# 3) shell fallback (sleep + kill + wait)
	__TIMEOUT_CMD=""
	__TIMEOUT_STYLE=""

	if type timeout >/dev/null 2>&1; then
		__TIMEOUT_CMD="timeout"
	elif type busybox >/dev/null 2>&1; then
		# Some firmwares ship timeout applet without /bin/timeout symlink
		if busybox timeout --help >/dev/null 2>&1; then
			__TIMEOUT_CMD="busybox timeout"
		fi
	fi

	if [ -n "${__TIMEOUT_CMD}" ]; then
		# Prefer GNU/coreutils style: timeout DURATION CMD...
		# BusyBox uses: timeout -t SECONDS [CMD...]
		if env -i PATH="${PATH}" ${__TIMEOUT_CMD} --help 2>&1 | grep -q -- "-t SECS"; then
			# Some BusyBox timeout returns 0 even on timeout; avoid it to keep 124 semantics.
			env -i PATH="${PATH}" ${__TIMEOUT_CMD} -t 1 sh -c "sleep 2" >/dev/null 2>&1
			if [ "$?" = "124" ]; then
				__TIMEOUT_STYLE="bb"
			else
				__TIMEOUT_CMD=""
				__TIMEOUT_STYLE=""
			fi
		elif env -i PATH="${PATH}" ${__TIMEOUT_CMD} 1 sh -c ":" >/dev/null 2>&1; then
			__TIMEOUT_STYLE="gnu"
		else
			__TIMEOUT_CMD=""
			__TIMEOUT_STYLE=""
		fi
	fi
}

__timeout_run() {
	# Usage: __timeout_run <seconds> <cmd...>
	# Returns 124 on timeout (GNU timeout convention).
	local _t="$1"
	shift

	[ -z "${1}" ] && return 127

	if [ -z "${__TIMEOUT_STYLE}" -a -z "${__TIMEOUT_CMD}" ]; then
		__timeout_init
	fi

	if [ -n "${__TIMEOUT_CMD}" -a "${__TIMEOUT_STYLE}" = "gnu" ]; then
		env -i PATH="${PATH}" ${__TIMEOUT_CMD} "${_t}" "$@"
		return $?
	elif [ -n "${__TIMEOUT_CMD}" -a "${__TIMEOUT_STYLE}" = "bb" ]; then
		env -i PATH="${PATH}" ${__TIMEOUT_CMD} -t "${_t}" "$@"
		return $?
	fi

	# Shell fallback: run command in background, kill it if still running after _t seconds.
	# Avoid setsid on BusyBox as it can detach and make wait() return immediately.
	local _cmd_pid _timer_pid _rc _timer_rc _kill_target _flag
	env -i PATH="${PATH}" "$@" &
	_cmd_pid=$!
	_kill_target="${_cmd_pid}"
	_flag="/tmp/.timeout_${$}_${_cmd_pid}"

	(
		sleep "${_t}"
		if kill -0 "${_cmd_pid}" >/dev/null 2>&1; then
			echo 1 > "${_flag}"
			kill -TERM ${_kill_target} >/dev/null 2>&1
			sleep 1
			kill -KILL ${_kill_target} >/dev/null 2>&1
			exit 124
		fi
		exit 0
	) &
	_timer_pid=$!

	wait "${_cmd_pid}"
	_rc=$?

	# If timeout fired, honor it.
	if [ -f "${_flag}" ]; then
		rm -f "${_flag}"
		wait "${_timer_pid}" >/dev/null 2>&1
		return 124
	fi

	# Stop timer early if command finished before timeout.
	if kill -0 "${_timer_pid}" >/dev/null 2>&1; then
		kill "${_timer_pid}" >/dev/null 2>&1
	fi
	wait "${_timer_pid}" >/dev/null 2>&1
	_timer_rc=$?

	[ "${_timer_rc}" = "124" ] && return 124
	return "${_rc}"
}

run5(){
	__timeout_run 5 "$@"
}

run2(){
	__timeout_run 2 "$@"
}

__valid_ip() {
	# 验证是否为ipv4或者ipv6地址，是则正确返回，不是返回空值
	local format_4=$(echo "$1" | grep -Eo "([0-9]{1,3}[\.]){3}[0-9]{1,3}$")
	local format_6=$(echo "$1" | grep -Eo '^\s*((([0-9A-Fa-f]{1,4}:){7}([0-9A-Fa-f]{1,4}|:))|(([0-9A-Fa-f]{1,4}:){6}(:[0-9A-Fa-f]{1,4}|((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){5}(((:[0-9A-Fa-f]{1,4}){1,2})|:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){4}(((:[0-9A-Fa-f]{1,4}){1,3})|((:[0-9A-Fa-f]{1,4})?:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){3}(((:[0-9A-Fa-f]{1,4}){1,4})|((:[0-9A-Fa-f]{1,4}){0,2}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){2}(((:[0-9A-Fa-f]{1,4}){1,5})|((:[0-9A-Fa-f]{1,4}){0,3}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){1}(((:[0-9A-Fa-f]{1,4}){1,6})|((:[0-9A-Fa-f]{1,4}){0,4}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(:(((:[0-9A-Fa-f]{1,4}){1,7})|((:[0-9A-Fa-f]{1,4}){0,5}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:)))(%.+)?\s*')
	if [ -n "${format_4}" -a -z "${format_6}" ]; then
		echo "${format_4}"
		return 0
	elif [ -z "${format_4}" -a -n "${format_6}" ]; then
		echo "$format_6"
		return 0
	else
		echo ""
		return 1
	fi
}

__valid_ip_silent() {
	# 验证是否为ipv4或者ipv6地址，是则正确返回，不是返回空值
	local format_4=$(echo "$1" | grep -Eo "([0-9]{1,3}[\.]){3}[0-9]{1,3}$")
	local format_6=$(echo "$1" | grep -Eo '^\s*((([0-9A-Fa-f]{1,4}:){7}([0-9A-Fa-f]{1,4}|:))|(([0-9A-Fa-f]{1,4}:){6}(:[0-9A-Fa-f]{1,4}|((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){5}(((:[0-9A-Fa-f]{1,4}){1,2})|:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){4}(((:[0-9A-Fa-f]{1,4}){1,3})|((:[0-9A-Fa-f]{1,4})?:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){3}(((:[0-9A-Fa-f]{1,4}){1,4})|((:[0-9A-Fa-f]{1,4}){0,2}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){2}(((:[0-9A-Fa-f]{1,4}){1,5})|((:[0-9A-Fa-f]{1,4}){0,3}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){1}(((:[0-9A-Fa-f]{1,4}){1,6})|((:[0-9A-Fa-f]{1,4}){0,4}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(:(((:[0-9A-Fa-f]{1,4}){1,7})|((:[0-9A-Fa-f]{1,4}){0,5}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:)))(%.+)?\s*')
	if [ -n "${format_4}" -a -z "${format_6}" ]; then
		return 0
	elif [ -z "${format_4}" -a -n "${format_6}" ]; then
		return 0
	else
		return 1
	fi
}

__valid_ip46() {
	# 验证是否为ipv4或者ipv6地址，ipv4返回0，ipv6返回1
	local format_4=$(echo "$1" | grep -Eo "([0-9]{1,3}[\.]){3}[0-9]{1,3}$")
	local format_6=$(echo "$1" | grep -Eo '^\s*((([0-9A-Fa-f]{1,4}:){7}([0-9A-Fa-f]{1,4}|:))|(([0-9A-Fa-f]{1,4}:){6}(:[0-9A-Fa-f]{1,4}|((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){5}(((:[0-9A-Fa-f]{1,4}){1,2})|:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})|:))|(([0-9A-Fa-f]{1,4}:){4}(((:[0-9A-Fa-f]{1,4}){1,3})|((:[0-9A-Fa-f]{1,4})?:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){3}(((:[0-9A-Fa-f]{1,4}){1,4})|((:[0-9A-Fa-f]{1,4}){0,2}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){2}(((:[0-9A-Fa-f]{1,4}){1,5})|((:[0-9A-Fa-f]{1,4}){0,3}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(([0-9A-Fa-f]{1,4}:){1}(((:[0-9A-Fa-f]{1,4}){1,6})|((:[0-9A-Fa-f]{1,4}){0,4}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:))|(:(((:[0-9A-Fa-f]{1,4}){1,7})|((:[0-9A-Fa-f]{1,4}){0,5}:((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}))|:)))(%.+)?\s*')
	if [ -n "${format_4}" -a -z "${format_6}" ]; then
		return 0
	elif [ -z "${format_4}" -a -n "${format_6}" ]; then
		return 1
	else
		return 2
	fi
}

fss_is_valid_wan_ipv4() {
	local ip="$1"
	[ -n "${ip}" ] || return 1
	printf '%s\n' "${ip}" | awk '
		{
			n = split($0, o, ".")
			if (n != 4) exit 1
			for (i = 1; i <= 4; i++) {
				if (o[i] !~ /^[0-9]+$/ || o[i] + 0 > 255) exit 1
			}
			if ($0 == "0.0.0.0" || o[1] + 0 == 127) exit 1
			exit 0
		}
	'
}

fss_wan_configured_ifaces() {
	local u
	for u do
		nvram get "wan${u}_gw_ifname" 2>/dev/null
		nvram get "wan${u}_pppoe_ifname" 2>/dev/null
		nvram get "wan${u}_ifname" 2>/dev/null
	done
	nvram get usb_modem_act_dev 2>/dev/null
}

fss_wan_default_ipv4_ifaces() {
	local wan_ifaces="$(fss_wan_configured_ifaces 0 1)"
	ip -4 route show default 2>/dev/null | awk -v names="${wan_ifaces}" '
		BEGIN {
			n = split(names, list, /[[:space:]]+/)
			for (i = 1; i <= n; i++) wan[list[i]] = 1
		}
		$1 == "default" {
			in_default = 1
			for (i = 2; i < NF; i++) {
				if ($i == "dev" && ($(i + 1) in wan) && !seen[$(i + 1)]++) {
					print $(i + 1)
				}
			}
			next
		}
		in_default && $1 == "nexthop" {
			for (i = 2; i < NF; i++) {
				if ($i == "dev" && ($(i + 1) in wan) && !seen[$(i + 1)]++) {
					print $(i + 1)
				}
			}
			next
		}
		{ in_default = 0 }
	'
}

fss_wan_unit_order() {
	local u="" wan_unit="" def_ifaces="" iface="" dev="" ip_val=""
	def_ifaces="$(fss_wan_default_ipv4_ifaces 2>/dev/null)"
	{
		for u in 0 1; do
			[ "$(nvram get "wan${u}_primary" 2>/dev/null)" = "1" ] && printf '%s\n' "${u}"
		done
		wan_unit="$(nvram get wan_unit 2>/dev/null)"
		case "${wan_unit}" in
		0|1) printf '%s\n' "${wan_unit}" ;;
		esac
		if [ -n "${def_ifaces}" ]; then
			for u in 0 1; do
				for dev in \
					"$(nvram get "wan${u}_gw_ifname" 2>/dev/null)" \
					"$(nvram get "wan${u}_pppoe_ifname" 2>/dev/null)" \
					"$(nvram get "wan${u}_ifname" 2>/dev/null)"
				do
					[ -n "${dev}" ] || continue
					for iface in ${def_ifaces}; do
						if [ "${iface}" = "${dev}" ]; then
							printf '%s\n' "${u}"
							break 2
						fi
					done
				done
			done
		fi
		for u in 0 1; do
			ip_val="$(nvram get "wan${u}_ipaddr" 2>/dev/null)"
			if [ "$(nvram get "wan${u}_state_t" 2>/dev/null)" = "2" ] && fss_is_valid_wan_ipv4 "${ip_val}"; then
				printf '%s\n' "${u}"
			fi
		done
		for u in 0 1; do
			ip_val="$(nvram get "wan${u}_ipaddr" 2>/dev/null)"
			if fss_is_valid_wan_ipv4 "${ip_val}"; then
				printf '%s\n' "${u}"
			fi
		done
		printf '0\n1\n'
	} | awk '!seen[$0]++'
}

fss_filter_valid_dns_list() {
	tr ' \t,' '\n\n\n' | awk '
		{
			sub(/[#@].*$/, "", $0)
			if ($0 == "" || $0 == "0.0.0.0" || $0 == "127.0.0.1" || $0 ~ /^127\./ || $0 == "::" || $0 == "::1") next
			if ($0 ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/) {
				n = split($0, o, ".")
				bad = 0
				for (i = 1; i <= 4; i++) {
					if (o[i] !~ /^[0-9]+$/ || o[i] + 0 > 255) { bad = 1; break }
				}
				if (bad) next
			} else if ($0 !~ /:/) {
				next
			}
			if (!seen[$0]++) print $0
		}
	'
}

fss_get_active_wan_dns_raw() {
	local u="" raw="" filtered="" first_unit=""
	for u in $(fss_wan_unit_order); do
		[ -n "${first_unit}" ] || first_unit="${u}"
		for raw in \
			"$(nvram get "wan${u}_dns" 2>/dev/null)" \
			"$(nvram get "wan${u}_dns_r" 2>/dev/null)" \
			"$(nvram get "wan${u}_xdns" 2>/dev/null)"
		do
			[ -n "${raw}" ] || continue
			filtered="$(printf '%s\n' "${raw}" | fss_filter_valid_dns_list | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
			if [ -n "${filtered}" ]; then
				printf '%s\n' "${filtered}"
				return 0
			fi
		done
		if [ "${u}" = "${first_unit}" ]; then
			raw="$(nvram get wan_dns 2>/dev/null)"
			if [ -n "${raw}" ]; then
				filtered="$(printf '%s\n' "${raw}" | fss_filter_valid_dns_list | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
				if [ -n "${filtered}" ]; then
					printf '%s\n' "${filtered}"
					return 0
				fi
			fi
		fi
	done
	return 1
}

fss_get_iface_ipv4() {
	local iface="$1" ip=""
	[ -n "${iface}" ] || return 1
	ip="$(ip -4 addr show dev "${iface}" 2>/dev/null | awk '$1 == "inet" { split($2, a, "/"); print a[1]; exit }')"
	if fss_is_valid_wan_ipv4 "${ip}"; then
		printf '%s\n' "${ip}"
		return 0
	fi
	ip="$(ifconfig "${iface}" 2>/dev/null | sed -n '2p' | grep -Eo 'inet addr:([0-9]{1,3}[\.]){3}[0-9]{1,3}' | awk -F ':' '{print $2}')"
	if fss_is_valid_wan_ipv4 "${ip}"; then
		printf '%s\n' "${ip}"
		return 0
	fi
	return 1
}

fss_get_active_wan_ipaddr_with_src() {
	local u="" val="" iface="" cand_ifaces=""
	for u in $(fss_wan_unit_order); do
		val="$(nvram get "wan${u}_ipaddr" 2>/dev/null)"
		if fss_is_valid_wan_ipv4 "${val}"; then
			printf '%s|%s\n' "${val}" "nvram get wan${u}_ipaddr"
			return 0
		fi
	done
	val="$(nvram get wan_ipaddr 2>/dev/null)"
	if fss_is_valid_wan_ipv4 "${val}"; then
		printf '%s|%s\n' "${val}" "nvram get wan_ipaddr"
		return 0
	fi
	cand_ifaces="$({
		fss_wan_default_ipv4_ifaces 2>/dev/null
		fss_wan_configured_ifaces $(fss_wan_unit_order)
	} | awk 'NF && !seen[$0]++')"
	for iface in ${cand_ifaces}; do
		case "${iface}" in
		lo|br*) continue ;;
		esac
		val="$(fss_get_iface_ipv4 "${iface}")" || continue
		printf '%s|%s\n' "${val}" "iface ${iface}"
		return 0
	done
	return 1
}

fss_get_active_wan_ipaddr() {
	local pair=""
	pair="$(fss_get_active_wan_ipaddr_with_src 2>/dev/null)" || return 1
	printf '%s\n' "${pair%%|*}"
}

fss_get_active_wan_realip_with_src() {
	local u="" val=""
	u="$(fss_wan_unit_order | head -n 1)"
	[ -n "${u}" ] || return 1
	case "$(nvram get "wan${u}_state_t" 2>/dev/null)" in
	""|2) ;;
	*) return 1 ;;
	esac
	val="$(nvram get "wan${u}_realip_ip" 2>/dev/null)"
	fss_is_valid_wan_ipv4 "${val}" || return 1
	printf '%s|%s\n' "${val}" "nvram: wan${u}_realip_ip"
}

fss_get_active_wan_netmask() {
	local u="" mask="" ip_val=""
	for u in $(fss_wan_unit_order); do
		ip_val="$(nvram get "wan${u}_ipaddr" 2>/dev/null)"
		mask="$(nvram get "wan${u}_netmask" 2>/dev/null)"
		if fss_is_valid_wan_ipv4 "${ip_val}" && [ -n "${mask}" ] && [ "${mask}" != "0.0.0.0" ]; then
			printf '%s\n' "${mask}"
			return 0
		fi
	done
	for u in $(fss_wan_unit_order); do
		mask="$(nvram get "wan${u}_netmask" 2>/dev/null)"
		if [ -n "${mask}" ] && [ "${mask}" != "0.0.0.0" ]; then
			printf '%s\n' "${mask}"
			return 0
		fi
	done
	return 1
}

__valid_port() {
	local port=$1
	if [ $(number_test ${port}) != "0" ];then
		echo ""
		return 1
	fi

	if [ ${port} -gt "1" -a ${port} -lt "65535" ];then
		echo "${port}"
		return 0
	else
		echo ""
		return 1
	fi
}

close_in_five() {
	# 局部重载的调用者负责完整重启；不能关闭插件或把失败报告成成功。
	if [ "${FSS_PARTIAL_RELOAD:-0}" = "1" ]; then
		echo_date "[partial-reload] 运行检查失败，交由调用者回退完整重启。"
		unset_lock
		exit 1
	fi
	# Fail-Closed 重启路径失败时绝不调用 disable_ss 清空防火墙规则，防止流量直连泄漏。
	if [ "${FSS_FAIL_CLOSED_RESTART:-0}" = "1" ]; then
		echo_date "[fail-closed] 重启或加载检查失败，为防止出口 IP 泄漏，保留现有 Fail-Closed 拦截状态，不自动关闭插件（如需恢复直连请手动关闭插件）。"
		echo_date "======================= 梅林固件 - 【科学上网】 ========================"
		unset_lock
		exit 1
	fi
	# 5秒关闭功能是为了让用户注意到关闭过程，从而及时得知错误信息
	# 插件在运行过程中不能使用此功能，不然插件被关闭了，无法进行故障转移功能
	# 在某些条件无法达成时使用5s关闭功能，比如系统配置为中继模式，jffs2_scripts未开启
	# 节点挂掉等其它情况，不建议使用，不然影响故障转移功能
	local flag=$1
	echo_date "插件将在5秒后自动关闭！！"
	local i=5
	while [ $i -ge 0 ]; do
		sleep 1
		echo_date $i
		let i--
	done
	if [ -z "${flag}" ];then
		# 彻底关闭插件
		dbus set ss_basic_enable="0"
		ss_basic_status=1
		disable_ss >/dev/null
		echo_date "科学上网插件已完全关闭！！"
	else
		# 关闭插件，但是开关保留开启，状态检测保持开启
		ss_basic_status=1
		disable_ss ${flag} >/dev/null
		# set ss_basic_wait=1，because ss_status.sh need to show something else
		dbus set ss_basic_wait=1
		# set ss_basic_status=1，because some scripts still running in background
		dbus set ss_basic_status=1
		if [ "$ss_failover_enable" == "1" ]; then
			echo "=========================================== start/restart ==========================================" >>/tmp/upload/ssf_status.txt
			echo "=========================================== start/restart ==========================================" >>/tmp/upload/ssc_status.txt
			run start-stop-daemon -S -q -b -x /koolshare/scripts/ss_status_main.sh
		fi
		echo_date "科学上网插件已关闭！！"
	fi
	echo_date "======================= 梅林固件 - 【科学上网】 ========================"
	unset_lock
	exit
}

detect_running_status(){
	# detect process by binary name and PIDFILE content
	local BINNAME=$1
	local PIDFILE=$2
	local FORCE=$3
	[ "${ss_basic_noruncheck}" == "1" -a -z "${FORCE}" ] && return
	local PID1
	local PID2
	local i=40
	if [ -n "${PIDFILE}" ];then
		until [ -n "${PID1}" -a -n "${PID2}" -a -n $(echo ${PID1} | grep -Eow ${PID2} 2>/dev/null) ]; do
			usleep 250000
			i=$(($i - 1))
			PID1=$(pidof ${BINNAME})
			PID2=$(cat ${PIDFILE})
			if [ "$i" -lt 1 ]; then
				echo_date "$1进程启动失败！请检查你的配置！"
				[ "${FSS_DETECT_RETURN_ONLY:-0}" = "1" ] && return 1
				#return 1
				close_in_five flag
				return 1
			fi
		done
		echo_date "$1启动成功！pid：${PID2}"
	else
		until [ -n "${PID1}" ]; do
			usleep 250000
			i=$(($i - 1))
			PID1=$(pidof ${BINNAME})
			if [ "$i" -lt 1 ]; then
				echo_date "$1进程启动失败，请检查你的配置！"
				[ "${FSS_DETECT_RETURN_ONLY:-0}" = "1" ] && return 1
				#return 1
				close_in_five flag
				return 1
			fi
		done
		echo_date "$1启动成功，pid：${PID1}"
	fi
}

detect_running_status2(){
	# detect process by binary name and key word
	local BINNAME=$1
	local KEY=$2
	local SLIENT=$3
	local FORCE=$4
	[ "${ss_basic_noruncheck}" == "1" -a -z "${FORCE}" ] && return
	local i=100
	local DPID
 	until [ -n "${DPID}" ]; do
 		# wait for 0.1s
		usleep 100000
		i=$(($i - 1))
		DPID=$(ps -w | grep "${BINNAME}" | grep -v "grep" | grep "${KEY}" | awk '{print $1}')
		if [ "$i" -lt 1 ]; then
			echo_date "$1进程启动失败，请检查你的配置！"
			[ "${FSS_DETECT_RETURN_ONLY:-0}" = "1" ] && return 1
			#return 1
			close_in_five flag
			return 1
		fi
	done
	if [ -z "${SLIENT}" ];then
		echo_date "$1启动成功，pid：${DPID}"
	fi
}

fss_listening_socket_inodes() {
	local port="$1"
	local proto_filter="${2:-any}"
	local bind_addr="${3:-}"
	local port_hex=""
	local proc_root="${FSS_PROC_ROOT:-/proc}"
	local protos="tcp tcp6 udp udp6"
	local proto=""
	local net_file=""
	printf '%s' "${port}" | grep -Eq '^[0-9]+$' || return 1
	[ "${port}" -gt 0 ] && [ "${port}" -le 65535 ] || return 1
	case "${proto_filter}" in
	tcp) protos="tcp tcp6" ;;
	udp) protos="udp udp6" ;;
	any|"") protos="tcp tcp6 udp udp6" ;;
	*) return 1 ;;
	esac
	bind_addr="${bind_addr#\[}"
	bind_addr="${bind_addr%\]}"
	port_hex="$(printf '%04X' "${port}")"
	for proto in ${protos}
	do
		net_file="${proc_root}/net/${proto}"
		[ -r "${net_file}" ] || continue
		awk -v port_hex="${port_hex}" -v proto="${proto}" -v bind_addr="${bind_addr}" '
			function addr_matches(ip_hex, want, is6) {
				if (want == "") return 1
				ip_hex = toupper(ip_hex)
				if (want == "127.0.0.1") {
					if (!is6) return (ip_hex == "0100007F" || ip_hex == "7F000001")
					return (ip_hex == "0000000000000000FFFF00000100007F" || ip_hex == "00000000000000000000FFFF7F000001")
				}
				if (want == "::1") {
					return (is6 && (ip_hex == "00000000000000000000000001000000" || ip_hex == "00000000000000000000000000000001"))
				}
				if (want == "::") {
					return (is6 && ip_hex == "00000000000000000000000000000000")
				}
				if (want == "0.0.0.0") {
					return (!is6 && ip_hex == "00000000")
				}
				return 1
			}
			FNR > 1 {
				split($2, local_addr, ":")
				if (toupper(local_addr[2]) != port_hex) next
				is6 = (proto ~ /6$/) ? 1 : 0
				if (!addr_matches(local_addr[1], bind_addr, is6)) next
				if (proto ~ /^tcp/) {
					if ($4 != "0A") next
				} else {
					split($3, rem_addr, ":")
					if ($4 != "07" || rem_addr[2] != "0000") next
				}
				if ($10 != "" && $10 != "0") print $10
			}
		' "${net_file}" 2>/dev/null
	done | awk '!seen[$0]++'
}

fss_port_listened_by_bins_proto() {
	local port="$1"
	local proto="${2:-any}"
	local bind_addr="${3:-}"
	shift 3
	local bins="$*"
	local bin=""
	local pid=""
	local fd=""
	local link=""
	local inode=""
	local inodes=""
	[ -n "${port}" ] && [ -n "${bins}" ] || return 1

	case "${proto}" in
	both|tcp+udp|udp+tcp)
		fss_port_listened_by_bins_proto "${port}" tcp "${bind_addr}" "$@" || return 1
		fss_port_listened_by_bins_proto "${port}" udp "${bind_addr}" "$@" || return 1
		return 0
		;;
	any|tcp|udp)
		;;
	*)
		return 1
		;;
	esac

	bind_addr="${bind_addr#\[}"
	bind_addr="${bind_addr%\]}"

	if netstat -nlp 2>/dev/null | awk -v port="${port}" -v proto="${proto}" -v bind_addr="${bind_addr}" -v bins="${bins}" '
		BEGIN {
			count = split(bins, wanted, " ")
			for (i = 1; i <= count; i++) names[wanted[i]] = 1
		}
		function host_matches(host, want, sock_proto) {
			if (want == "") return 1
			gsub(/^\[|\]$/, "", host)
			host = tolower(host)
			want = tolower(want)
			if (want == "127.0.0.1") return (host == "127.0.0.1" || host == "::ffff:127.0.0.1")
			if (want == "::1") return (host == "::1")
			if (want == "::") return (host == "::" || (sock_proto ~ /6$/ && (host == "*" || host == "")))
			if (want == "0.0.0.0") return (host == "0.0.0.0" || (sock_proto !~ /6$/ && host == "*"))
			return (host == want)
		}
		/^(tcp|udp)/ {
			if (proto == "tcp" && $1 !~ /^tcp/) next
			if (proto == "udp" && $1 !~ /^udp/) next
			addr = $4
			idx = match(addr, /:[^:]+$/)
			if (idx <= 0) next
			p = substr(addr, idx + 1)
			if (p != port) next
			host = substr(addr, 1, idx - 1)
			if (!host_matches(host, bind_addr, $1)) next
			if ($1 ~ /^tcp/ && $6 != "LISTEN") next
			if ($1 ~ /^udp/ && $5 !~ /:\*$/) next
			if ($NF !~ /^[0-9]+\//) next
			name = $NF
			sub(/^.*\//, "", name)
			if (name in names) found = 1
		}
		END { exit(found ? 0 : 1) }
	'; then
		return 0
	fi

	inodes="$(fss_listening_socket_inodes "${port}" "${proto}" "${bind_addr}" | tr '\n' ' ')"
	[ -n "${inodes}" ] || return 1
	for bin in "$@"
	do
		for pid in $(pidof "${bin}" 2>/dev/null)
		do
			[ -d "${FSS_PROC_ROOT:-/proc}/${pid}/fd" ] || continue
			for fd in "${FSS_PROC_ROOT:-/proc}/${pid}/fd/"*
			do
				[ -e "${fd}" ] || [ -L "${fd}" ] || continue
				link="$(readlink "${fd}" 2>/dev/null)" || continue
				case "${link}" in
				socket:\[*\])
					inode="${link#socket:\[}"
					inode="${inode%\]}"
					case " ${inodes} " in
					*" ${inode} "*) return 0 ;;
					esac
					;;
				esac
			done
		done
	done
	return 1
}

fss_port_listened_by_bins() {
	local port="$1"
	shift
	local bins="$*"
	local bin=""
	local pid=""
	local fd=""
	local link=""
	local inode=""
	local inodes=""
	[ -n "${port}" ] && [ -n "${bins}" ] || return 1

	if netstat -nlp 2>/dev/null | awk -v port="${port}" -v bins="${bins}" '
		BEGIN {
			count = split(bins, wanted, " ")
			for (i = 1; i <= count; i++) names[wanted[i]] = 1
		}
		/^(tcp|udp)/ {
			n = split($4, address, ":")
			if (address[n] != port) next
			if ($1 ~ /^tcp/ && $6 != "LISTEN") next
			if ($1 ~ /^udp/ && $5 !~ /:\*$/) next
			if ($NF !~ /^[0-9]+\//) next
			name = $NF
			sub(/^.*\//, "", name)
			if (name in names) found = 1
		}
		END { exit(found ? 0 : 1) }
	'; then
		return 0
	fi

	inodes="$(fss_listening_socket_inodes "${port}" | tr '\n' ' ')"
	[ -n "${inodes}" ] || return 1
	for bin in "$@"
	do
		for pid in $(pidof "${bin}" 2>/dev/null)
		do
			[ -d "${FSS_PROC_ROOT:-/proc}/${pid}/fd" ] || continue
			for fd in "${FSS_PROC_ROOT:-/proc}/${pid}/fd/"*
			do
				[ -e "${fd}" ] || [ -L "${fd}" ] || continue
				link="$(readlink "${fd}" 2>/dev/null)" || continue
				case "${link}" in
				socket:\[*\])
					inode="${link#socket:\[}"
					inode="${inode%\]}"
					case " ${inodes} " in
					*" ${inode} "*) return 0 ;;
					esac
					;;
				esac
			done
		done
	done
	return 1
}

fss_port_owner_pids() {
	local port="$1"
	local proc_root="${FSS_PROC_ROOT:-/proc}"
	local pids=""
	local inodes=""
	local fd=""
	local link=""
	local inode=""
	local pid=""
	printf '%s' "${port}" | grep -Eq '^[0-9]+$' || return 1
	[ "${port}" -gt 0 ] && [ "${port}" -le 65535 ] || return 1

	pids="$(netstat -nlp 2>/dev/null | awk -v port="${port}" '
		/^(tcp|udp)/ {
			n = split($4, address, ":")
			if (address[n] != port) next
			if ($1 ~ /^tcp/ && $6 != "LISTEN") next
			if ($1 ~ /^udp/ && $5 !~ /:\*$/) next
			if ($NF ~ /^[0-9]+\//) {
				split($NF, owner, "/")
				if (!seen[owner[1]]++) print owner[1]
			}
		}
	')"
	if [ -n "${pids}" ]; then
		printf '%s\n' "${pids}"
		return 0
	fi

	inodes="$(fss_listening_socket_inodes "${port}" | tr '\n' ' ')"
	[ -n "${inodes}" ] || return 1
	for fd in "${proc_root}/"[0-9]*"/fd/"*
	do
		[ -e "${fd}" ] || [ -L "${fd}" ] || continue
		link="$(readlink "${fd}" 2>/dev/null)" || continue
		case "${link}" in
		socket:\[*\])
			inode="${link#socket:\[}"
			inode="${inode%\]}"
			case " ${inodes} " in
			*" ${inode} "*)
				pid="${fd%/fd/*}"
				pid="${pid##*/}"
				if [ -n "${pid}" ]; then
					if [ -n "${pids}" ]; then
						pids="${pids}
${pid}"
					else
						pids="${pid}"
					fi
				fi
				;;
			esac
			;;
		esac
	done
	[ -n "${pids}" ] || return 1
	printf '%s\n' "${pids}" | awk '!seen[$0]++'
	return 0
}

fss_socks5_open_bin() {
	local proc_root="${FSS_PROC_ROOT:-/proc}"
	local bins="v2ray xray naive tuic-client anytls-zig rss-local"
	local matched=""
	local inodes=""
	local bin=""
	local pid=""
	local fd=""
	local link=""
	local inode=""

	matched="$(netstat -nlp 2>/dev/null | awk -v port="23456" -v bins="${bins}" '
		BEGIN {
			count = split(bins, order, " ")
			for (i = 1; i <= count; i++) wanted[order[i]] = 1
		}
		/^tcp/ {
			n = split($4, address, ":")
			if (address[n] != port || $6 != "LISTEN") next
			if ($NF ~ /^[0-9]+\//) {
				name = $NF
				sub(/^.*\//, "", name)
				if (name in wanted) found[name] = 1
			}
		}
		END {
			for (i = 1; i <= count; i++) {
				if (order[i] in found) {
					print order[i]
					exit 0
				}
			}
			exit 1
		}
	')"
	if [ -n "${matched}" ]; then
		printf '%s\n' "${matched}"
		return 0
	fi

	inodes="$(fss_listening_socket_inodes 23456 | tr '\n' ' ')"
	[ -n "${inodes}" ] || return 1
	for bin in ${bins}
	do
		for pid in $(pidof "${bin}" 2>/dev/null)
		do
			[ -d "${proc_root}/${pid}/fd" ] || continue
			for fd in "${proc_root}/${pid}/fd/"*
			do
				[ -e "${fd}" ] || [ -L "${fd}" ] || continue
				link="$(readlink "${fd}" 2>/dev/null)" || continue
				case "${link}" in
				socket:\[*\])
					inode="${link#socket:\[}"
					inode="${inode%\]}"
					case " ${inodes} " in
					*" ${inode} "*)
						printf '%s\n' "${bin}"
						return 0
						;;
					esac
					;;
				esac
			done
		done
	done
	return 1
}

detect_running_status3(){
	# detect process by listening port, protocol, bind address, and owning process
	local BINNAME=$1
	local PORT=$2
	local VERBOSE=$3
	local FORCE=$4
	local PROTO="${5:-any}"
	local BIND_ADDR="${6:-}"
	local ON_FAIL="${7:-}"
	[ "${ss_basic_noruncheck}" == "1" -a -z "${FORCE}" ] && return
	local i=50
	local RET=""
	local listen_port=""
	local old_ifs=""
	until [ -n "${RET}" ]; do
		# wait for 0.1s
		usleep 100000
		i=$(($i - 1))
		old_ifs="${IFS}"
		IFS='|'
		for listen_port in ${PORT}
		do
			IFS="${old_ifs}"
			if [ -n "${BIND_ADDR}" ] || [ "${PROTO}" != "any" ]; then
				if fss_port_listened_by_bins_proto "${listen_port}" "${PROTO}" "${BIND_ADDR}" "${BINNAME}"; then
					RET="${BINNAME}"
					break
				fi
			else
				if fss_port_listened_by_bins "${listen_port}" "${BINNAME}"; then
					RET="${BINNAME}"
					break
				fi
			fi
			IFS='|'
		done
		IFS="${old_ifs}"
		if [ "$i" -lt 1 ]; then
			if [ -n "${BIND_ADDR}" ] || [ "${PROTO}" != "any" ]; then
				echo_date "$1进程启动失败（${BIND_ADDR:-*}:${PORT} ${PROTO}），请检查你的配置！"
			else
				echo_date "$1进程启动失败，请检查你的配置！"
			fi
			if [ "${ON_FAIL}" = "return" ] || [ "${FSS_DETECT_RETURN_ONLY:-0}" = "1" ]; then
				return 1
			fi
			#return 1
			close_in_five flag
			return 1
		fi
	done
	if [ "${VERBOSE}" == "1" ];then
		local _pid=$(pidof ${BINNAME})
		if [ -n "${_pid}" ];then
			echo_date "$1启动成功，pid：${_pid}"
		else
			echo_date "$1启动成功"
		fi
	fi
}

get_rand_port(){
	get_avail_ports 1 "$@" | sed -n '1p'
}

get_avail_ports(){
	local need="$1"
	local tmp_dir=""
	local used_file="${tmp_dir}/used.txt"
	local extra_file=""
	local tmp_seed=""
	local tmp_try=0
	local ret=0

	printf '%s' "${need}" | grep -Eq '^[0-9]+$' || need=1
	[ "${need}" -gt 0 ] || need=1
	tmp_seed=$(date +%s 2>/dev/null)
	[ -n "${tmp_seed}" ] || tmp_seed="0"
	while [ "${tmp_try}" -lt 128 ]
	do
		tmp_dir="/tmp/fss_ports.${tmp_seed}.$$.$tmp_try"
		if mkdir "${tmp_dir}" 2>/dev/null; then
			break
		fi
		tmp_try=$((tmp_try + 1))
	done
	[ -n "${tmp_dir}" ] && [ -d "${tmp_dir}" ] || return 1
	used_file="${tmp_dir}/used.txt"
	: > "${used_file}"

	# `-nlp` 只能看到监听端口，测速时大量已建立/TIME_WAIT 的本地端口也会占用 bind。
	netstat -an 2>/dev/null | awk '
		/^(tcp|udp|raw)/ {
			n = split($4, parts, ":")
			port = parts[n]
			if (port ~ /^[0-9]+$/) {
				print port
			}
		}
	' > "${used_file}"
	shift
	for extra_file in "$@"
	do
		[ -f "${extra_file}" ] || continue
		cat "${extra_file}" >> "${used_file}"
	done
	awk -v need="${need}" -v seed="${tmp_seed}" '
		/^[0-9]+$/ {
			used[$1] = 1
			next
		}
		END {
			min = 2000
			max = 65000
			range = max - min + 1
			if (need < 1) {
				need = 1
			}
			srand(seed + 0)
			start = int(rand() * range)
			count = 0
			for (offset = 0; offset < range && count < need; offset++) {
				port = min + ((start + offset) % range)
				if (!(port in used)) {
					print port
					used[port] = 1
					count++
				}
			}
			if (count < need) {
				exit 1
			}
		}
	' "${used_file}"
	ret=$?
	rm -rf "${tmp_dir}"
	return "${ret}"
}

kill_used_port(){
	# ports will be used in fancyss
	local ports="3333 3334 23456 7913 1051 1052 2051 2052 2055 2056 1091 1092 1093"
	local relay_port
	local relay_port_base="${SMARTDNS_RELAY_PORT_BASE}"
	local relay_port_max="${SMARTDNS_RELAY_PORT_MAX}"
	printf '%s' "${relay_port_base}" | grep -Eq '^[0-9]+$' || relay_port_base=1055
	printf '%s' "${relay_port_max}" | grep -Eq '^[0-9]+$' || relay_port_max=1070
	relay_port=${relay_port_base}
	while [ "${relay_port}" -le "${relay_port_max}" ]
	do
		ports="${ports} ${relay_port}"
		relay_port=$((relay_port + 1))
	done
	# get all used port in system
	local LISTENS=$(netstat -nlp 2>/dev/null | grep -E "^tcp|^udp|^raw" | awk '{print $4}'|awk -F ":" '{print $NF}'|sort -un)
	# get target ports that have been used
	local used_ports=$(echo ${ports} ${LISTENS} | sed 's/[[:space:]]/\n/g' | sort -n | uniq -d | tr '\n' ' ' | sed 's/[[:space:]]$//g')
	# kill ports taken program
	if [ -n "${used_ports}" ];then
		echo_date "检测到冲突端口：${used_ports}，尝试关闭占用端口的程序..."
		for used_port in ${used_ports}
		do
			local _conflic_pid=""
			local _conflic_prg=""
			for _conflic_pid in $(fss_port_owner_pids "${used_port}" 2>/dev/null)
			do
				_conflic_prg="$(cat "${FSS_PROC_ROOT:-/proc}/${_conflic_pid}/comm" 2>/dev/null)"
				if [ "${FSS_SKIP_XRAY_PORT_CLEANUP}" = "1" ] && [ "${_conflic_prg}" = "xray" ]; then
					echo_date "[hot-reload] 冲突端口 ${used_port} 当前由 xray 占用，保留现有进程。"
					continue
				fi
				echo_date "关闭冲突端口 ${used_port} 占用程序：${_conflic_prg}，pid：${_conflic_pid}"
				kill -9 "${_conflic_pid}" >/dev/null 2>&1
			done
		done
	fi
}

set_default() {
	local var_name="$1"
	local default_value="$2"
	
	# 使用间接变量引用获取变量的值
	eval "current_value=\$$var_name"
	
	# 如果该变量为空，则赋值并更新 dbus
	if [ -z "$current_value" ]; then
		eval "$var_name=\$default_value"
		dbus set "$var_name=$default_value"
	fi
}
