#!/bin/sh

if [ -z "${FSS_XRAY_HOT_SWITCH_SKIP_SOURCE:-}" ]; then
	source /koolshare/scripts/ss_base.sh
	source /koolshare/scripts/ss_node_shunt.sh
fi

XRAY_API_SERVER="${XRAY_API_SERVER:-127.0.0.1:10085}"
XAPI_TOOL_BIN="${XAPI_TOOL_BIN:-/koolshare/bin/xapi-tool}"
XRAY_BIN="${XRAY_BIN:-/koolshare/bin/xray}"
XRAY_RUNTIME_CONF="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
HOT_SWITCH_STATE_DIR="${HOT_SWITCH_STATE_DIR:-/tmp/fancyss_xray_hot_switch}"
HOT_SWITCH_LOCK_FILE="${HOT_SWITCH_LOCK_FILE:-/var/lock/fss_xray_hot_switch.lock}"
HOT_NEED_DNS_RELOAD_FILE="${HOT_NEED_DNS_RELOAD_FILE:-${HOT_SWITCH_STATE_DIR}/need_dns_reload}"
HOT_NODE_DOMAINS_FILE="${HOT_NODE_DOMAINS_FILE:-/tmp/ss_node_domains.txt}"

hot_switch_log() {
	if type echo_date >/dev/null 2>&1; then
		echo_date "[hot-switch] $*"
	else
		printf '[hot-switch] %s\n' "$*" >&2
	fi
}

hot_switch_ensure_state_dir() {
	mkdir -p "${HOT_SWITCH_STATE_DIR}" >/dev/null 2>&1 || return 1
}

hot_switch_mktemp_dir() {
	local prefix="$1"
	local parent_dir="$2"
	local dir=""
	local seq=0

	if type fss_mktemp_dir >/dev/null 2>&1; then
		fss_mktemp_dir "${prefix}" "${parent_dir}"
		return $?
	fi
	while [ "${seq}" -lt 64 ]; do
		dir="${parent_dir}/${prefix}.$$.${seq}"
		if mkdir -m 700 "${dir}" 2>/dev/null; then
			printf '%s\n' "${dir}"
			return 0
		fi
		seq=$((seq + 1))
	done
	return 1
}

hot_switch_node_needs_helper() {
	local node_id="$1"
	local meta_file=""
	local start_script=""

	for meta_file in \
		"${FSS_SHUNT_RUNTIME_ARTIFACT_DIR:-/tmp/fancyss_shunt/runtime_artifacts}/meta/${node_id}.meta" \
		"${FSS_WEBTEST_CACHE_DIR:-/koolshare/configs/fancyss/webtest_cache}/meta/${node_id}.meta"
	do
		if [ -f "${meta_file}" ] && grep -q '^has_start=1$' "${meta_file}" 2>/dev/null; then
			return 0
		fi
	done
	for start_script in \
		"${FSS_SHUNT_RUNTIME_ARTIFACT_DIR:-/tmp/fancyss_shunt/runtime_artifacts}/nodes/${node_id}_start.sh" \
		"${FSS_WEBTEST_CACHE_NODE_DIR:-/koolshare/configs/fancyss/webtest_cache/nodes}/${node_id}_start.sh"
	do
		if [ -f "${start_script}" ]; then
			return 0
		fi
	done
	return 1
}

hot_switch_invalidate_runtime_artifacts() {
	local specs_file="$1"
	local art_dir="${FSS_SHUNT_RUNTIME_ARTIFACT_DIR:-/tmp/fancyss_shunt/runtime_artifacts}"
	local locked="0"
	local id=""

	[ -d "${art_dir}" ] || return 0
	if type fss_shunt_runtime_artifact_lock_acquire >/dev/null 2>&1; then
		if fss_shunt_runtime_artifact_lock_acquire; then
			locked="1"
		else
			return 1
		fi
	fi
	rm -f "${art_dir}/cache.meta" >/dev/null 2>&1 || true
	if [ -f "${specs_file}" ]; then
		while IFS= read -r id; do
			[ -n "${id}" ] || continue
			rm -f \
				"${art_dir}/nodes/${id}_outbounds.json" \
				"${art_dir}/nodes/${id}_extra_outbounds.json" \
				"${art_dir}/nodes/${id}_start.sh" \
				"${art_dir}/nodes/${id}_stop.sh" \
				"${art_dir}/meta/${id}.meta" >/dev/null 2>&1 || true
		done < "${specs_file}"
	fi
	if [ "${locked}" = "1" ] && type fss_shunt_runtime_artifact_lock_release >/dev/null 2>&1; then
		fss_shunt_runtime_artifact_lock_release
	fi
	return 0
}

hot_switch_node_is_custom_json_ineligible() {
	local node_id="$1"
	local node_type="" use_json="" json_text=""

	[ -n "${node_id}" ] || return 1
	if type fss_node_has_custom_multi_outbounds >/dev/null 2>&1 && fss_node_has_custom_multi_outbounds "${node_id}"; then
		return 0
	fi
	if ! type fss_get_node_field_plain >/dev/null 2>&1; then
		return 1
	fi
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

hot_switch_node_eligible() {
	local node_id="$1"
	local node_type="" ss_obfs=""

	case "${node_id}" in
	''|*[!0-9]*)
		return 1
		;;
	esac
	if type fss_get_node_field_plain >/dev/null 2>&1; then
		node_type="$(fss_get_node_field_plain "${node_id}" "type" 2>/dev/null || true)"
		case "${node_type}" in
		0|3|4|5|8)
			;;
		*)
			return 1
			;;
		esac
		if [ "${node_type}" = "0" ]; then
			ss_obfs="$(fss_get_node_field_plain "${node_id}" "ss_obfs" 2>/dev/null || true)"
			[ "${ss_obfs}" = "tls" ] && return 1
		fi
	fi
	if hot_switch_node_is_custom_json_ineligible "${node_id}"; then
		return 1
	fi
	return 0
}

hot_switch_remove_outbound() {
	local tag="$1"
	[ -n "${tag}" ] || return 0
	run "${XAPI_TOOL_BIN}" handler-remove-outbound --server "${XRAY_API_SERVER}" --tag "${tag}" >/dev/null 2>&1 || return 1
}

hot_switch_add_rule() {
	local rule_tag="$1"
	local target_tag="$2"
	[ -n "${rule_tag}" ] && [ -n "${target_tag}" ] || return 1
	run "${XAPI_TOOL_BIN}" routing-add-rule --server "${XRAY_API_SERVER}" \
		--rule-tag "${rule_tag}" --target-tag "${target_tag}" --network tcp,udp >/dev/null 2>&1 || return 1
}

hot_switch_remove_rule() {
	local rule_tag="$1"
	[ -n "${rule_tag}" ] || return 1
	run "${XAPI_TOOL_BIN}" routing-remove-rule --server "${XRAY_API_SERVER}" \
		--rule-tag "${rule_tag}" >/dev/null 2>&1 || return 1
}

hot_switch_add_outbound_from_file() {
	local outbound_file="$1"
	local work_dir="$2"
	local seq="$3"
	local ado_file="${work_dir}/ado_${seq}.json"
	local ret=0

	[ -x "${XRAY_BIN}" ] || return 1
	[ -s "${outbound_file}" ] || return 1
	{
		printf '{"outbounds":[\n'
		cat "${outbound_file}"
		printf '\n]}\n'
	} > "${ado_file}" || return 1

	run "${XRAY_BIN}" api ado --server="${XRAY_API_SERVER}" "${ado_file}" >/dev/null 2>&1
	ret=$?
	rm -f "${ado_file}" >/dev/null 2>&1 || true
	return "${ret}"
}

hot_switch_add_outbounds_batch() {
	local outbounds_json_file="$1"
	local work_dir="$2"
	local ado_file="${work_dir}/ado_batch.json"
	local ret=0

	[ -x "${XRAY_BIN}" ] || return 1
	[ -s "${outbounds_json_file}" ] || return 1
	{
		printf '{"outbounds":'
		cat "${outbounds_json_file}"
		printf '}\n'
	} > "${ado_file}" || return 1

	run "${XRAY_BIN}" api ado --server="${XRAY_API_SERVER}" "${ado_file}" >/dev/null 2>&1
	ret=$?
	rm -f "${ado_file}" >/dev/null 2>&1 || true
	return "${ret}"
}

hot_switch_slurp_planned_outbounds() {
	local plan_file="$1"
	local out_file="$2"
	local plan_seq="" plan_tag="" plan_json="" plan_addr=""

	set --
	if [ -s "${plan_file}" ]; then
		while IFS='|' read -r plan_seq plan_tag plan_json plan_addr; do
			[ -n "${plan_json}" ] || continue
			set -- "$@" "${plan_json}"
		done < "${plan_file}"
	fi
	if [ "$#" -eq 0 ]; then
		printf '[]\n' > "${out_file}"
		return $?
	fi
	run jq -s '.' "$@" > "${out_file}" 2>/dev/null
}

hot_switch_routes_match_runtime() {
	local config="$1"
	local live="$2"

	run "${XAPI_TOOL_BIN}" routing-list-rule --server "${XRAY_API_SERVER}" > "${live}" 2>/dev/null || return 1
	run jq -e --slurpfile live "${live}" '
		(.routing.rules | map({rule_tag: (.ruleTag // ""), tag: (.outboundTag // "")})) == $live[0].rules
	' "${config}" >/dev/null 2>&1
}

hot_switch_config_skeleton_ok() {
	local config="$1"

	[ -s "${config}" ] || return 1
	run jq -e '
		(.api.tag // "") == "api"
		and ((.api.services // []) | type == "array")
		and (((.api.services // []) | index("HandlerService")) != null)
		and (((.api.services // []) | index("RoutingService")) != null)
		and (((.inbounds // []) | map(select(.tag == "api-in" and .listen == "127.0.0.1" and .port == 10085)) | length) == 1)
		and (((.inbounds // []) | map(select(.protocol == "socks" and .port == 23456)) | length) >= 1)
		and (((.inbounds // []) | map(select(.protocol == "dokodemo-door" and .port == 3333)) | length) >= 1)
		and (((.outbounds // []) | map(select(.tag == "api")) | length) == 1)
		and ((.routing.rules // []) | type == "array")
		and ((.routing.rules[0].inboundTag // []) == ["api-in"] and (.routing.rules[0].outboundTag // "") == "api")
		and (((.routing.rules[-1].ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$")))
		and (((.routing.rules // []) | map(select(.inboundTag == ["api-in"] and .outboundTag == "api")) | length) == 1)
		and (((.routing.rules // []) | map(select(((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$")))) | length) == 1)
		and (((.routing.rules // []) | map(select(
			(.inboundTag != ["api-in"])
			and ((((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$")) | not))
			and ((.ruleTag // "") != "fss_in_ipv6_exit")
		)) | length) == 0)
	' "${config}" >/dev/null 2>&1
}

hot_switch_require_ready() {
	local conf="${XRAY_RUNTIME_CONF}"

	[ "${ss_basic_mode:-2}" != "7" ] || {
		hot_switch_log "当前处于分流模式（模式 7），跳过单节点热切。"
		return 1
	}
	[ -x "${XAPI_TOOL_BIN}" ] || {
		hot_switch_log "缺少 xapi-tool，无法执行无重启热切。"
		return 1
	}
	[ -x "${XRAY_BIN}" ] || {
		hot_switch_log "缺少 xray 可执行文件，无法执行无重启热切。"
		return 1
	}
	[ -s "${conf}" ] || {
		hot_switch_log "运行态配置文件缺失：${conf}"
		return 1
	}
	pidof xray >/dev/null 2>&1 || {
		hot_switch_log "Xray 主进程未运行，无法执行无重启热切。"
		return 1
	}
	if type fss_port_listened_by_bins >/dev/null 2>&1; then
		fss_port_listened_by_bins 10085 xray || {
			hot_switch_log "Xray 未监听本地 API 端口 10085，降级重载。"
			return 1
		}
		fss_port_listened_by_bins 23456 xray || {
			hot_switch_log "Xray 未监听本地 SOCKS 端口 23456，降级重载。"
			return 1
		}
		fss_port_listened_by_bins 3333 xray || {
			hot_switch_log "Xray 未监听透明代理端口 3333，降级重载。"
			return 1
		}
		if grep -q '"tag"[[:space:]]*:[[:space:]]*"tproxy-in-v6"' "${conf}" 2>/dev/null; then
			fss_port_listened_by_bins 3334 xray || {
				hot_switch_log "Xray 未监听独立 IPv6 端口 3334，降级重载。"
				return 1
			}
		fi
	fi
	hot_switch_config_skeleton_ok "${conf}" || {
		hot_switch_log "当前 xray.json 不含标准单节点 API/路由骨架，降级重载。"
		return 1
	}
	return 0
}

hot_switch_domain_in_runtime_direct() {
	local domain="$1"
	local f=""

	[ -n "${domain}" ] || return 0
	for f in "${HOT_NODE_DOMAINS_FILE}" /tmp/ss_node_domains_airport_*.txt; do
		[ -f "${f}" ] || continue
		if grep -Fxq "${domain}" "${f}" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

hot_switch_extract_outbound_addr() {
	local outbound_file="$1"

	[ -s "${outbound_file}" ] || return 0
	run jq -r '[.settings.vnext[]?.address, .settings.servers[]?.address, .settings.address] | map(select(type == "string" and length > 0)) | .[0] // empty' "${outbound_file}" 2>/dev/null
}

hot_switch_collect_unlisted_domain() {
	local outbound_file="$1"
	local unlisted_file="$2"
	local addr=""

	if [ "$#" -ge 3 ]; then
		addr="$3"
	else
		addr="$(hot_switch_extract_outbound_addr "${outbound_file}")"
	fi
	[ -n "${addr}" ] || return 0
	case "${addr}" in
	127.*|::1|localhost)
		return 0
		;;
	esac
	if printf '%s' "${addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
		return 0
	fi
	if printf '%s' "${addr}" | grep -Fq ':'; then
		return 0
	fi
	if ! hot_switch_domain_in_runtime_direct "${addr}"; then
		if [ ! -f "${unlisted_file}" ] || ! grep -Fxq "${addr}" "${unlisted_file}" 2>/dev/null; then
			printf '%s\n' "${addr}" >> "${unlisted_file}" || return 1
		fi
	fi
	return 0
}

hot_switch_bypass_outbound_server() {
	local outbound_file="$1"
	local addr="" resolved_ip="" node_ipv4_only="" resolved_any="0" has_ignlist6="0"
	local dns_flag="-46"

	if [ "$#" -ge 2 ]; then
		addr="$2"
	else
		[ -s "${outbound_file}" ] || return 0
		addr="$(hot_switch_extract_outbound_addr "${outbound_file}")"
	fi
	[ -n "${addr}" ] || return 0
	case "${addr}" in
	127.*|::1|localhost)
		return 0
		;;
	esac
	if ipset list -n ignlist6 >/dev/null 2>&1; then
		has_ignlist6="1"
	fi
	if printf '%s' "${addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
		ipset -! add ignlist "${addr}" >/dev/null 2>&1 || return 1
	elif printf '%s' "${addr}" | grep -Fq ':'; then
		if [ "${has_ignlist6}" = "1" ]; then
			ipset -! add ignlist6 "${addr}" >/dev/null 2>&1 || return 1
		fi
	else
		node_ipv4_only="${ss_basic_node_ipv4_only:-}"
		if [ -z "${node_ipv4_only}" ] && type dbus >/dev/null 2>&1; then
			node_ipv4_only="$(dbus get ss_basic_node_ipv4_only 2>/dev/null || true)"
		fi
		[ "${node_ipv4_only}" = "1" ] && dns_flag="-4"
		if [ -x "${FSS_DNSCLIENT_BIN:-/koolshare/bin/dnsclient}" ]; then
			for resolved_ip in $(run "${FSS_DNSCLIENT_BIN:-/koolshare/bin/dnsclient}" "${dns_flag}" -p 53 -t 1 -i 1 @127.0.0.1 "${addr}" 2>/dev/null); do
				case "${resolved_ip}" in
				127.*|::1|"") continue ;;
				esac
				if printf '%s' "${resolved_ip}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
					ipset -! add ignlist "${resolved_ip}" >/dev/null 2>&1 || true
					resolved_any="1"
				elif [ "${node_ipv4_only}" != "1" ] && [ "${has_ignlist6}" = "1" ] && printf '%s' "${resolved_ip}" | grep -Fq ':'; then
					ipset -! add ignlist6 "${resolved_ip}" >/dev/null 2>&1 || true
					resolved_any="1"
				fi
			done
		fi
		if type nslookup >/dev/null 2>&1; then
			for resolved_ip in $(nslookup "${addr}" 2>/dev/null | awk '/^Address [0-9]+: /{print $3}' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | grep -v '^127\.'); do
				ipset -! add ignlist "${resolved_ip}" >/dev/null 2>&1 || true
				resolved_any="1"
			done
		fi
		if [ "${node_ipv4_only}" = "1" ] && [ "${resolved_any}" != "1" ]; then
			hot_switch_log "⚠️新节点域名 ${addr} 已开启「节点域名仅解析 IPv4」，暂未解析到 IPv4(A) 记录。"
		fi
	fi
	return 0
}

hot_switch_normalize_outbound_file() {
	local src_file="$1"
	local dst_file="$2"
	local dialer_tag="${3:-}"
	local addr_out_file="${4:-}"
	local strip_tfo="0"
	local meta_raw="" ob_addr="" ss_proto="" ss_method="" ss_pass="" decoded_pass=""

	[ -s "${src_file}" ] || return 1
	[ -n "${LINUX_VER:-}" ] || LINUX_VER="$(uname -r 2>/dev/null | awk -F'.' '{print $1$2}' || true)"
	[ "${LINUX_VER:-}" = "26" ] && strip_tfo="1"
	if ! run jq --arg dp "${dialer_tag}" --arg strip_tfo "${strip_tfo}" '
		(if ($dp | length) > 0 then
			.streamSettings = ((.streamSettings // {}) | if type == "object" then . else {} end)
			| .streamSettings.sockopt = (((.streamSettings.sockopt // {}) | if type == "object" then . else {} end) + {"dialerProxy": $dp})
			| (if (.proxySettings | type) == "object" and ((.proxySettings.tag // "") == "") then del(.proxySettings.tag) else . end)
		else
			if (.streamSettings.sockopt | type) == "object" then
				del(.streamSettings.sockopt.dialerProxy)
			else
				.
			end
		end)
		| (if (.protocol // "") as $p | ($p == "vmess" or $p == "vless" or $p == "trojan" or $p == "shadowsocks" or $p == "socks" or $p == "http") then
			.streamSettings = ((.streamSettings // {}) | if type == "object" then . else {} end)
			| (.streamSettings.sockopt // {}) as $sockopt
			| .streamSettings.sockopt = (
				if ((($sockopt.tcpKeepAliveIdle? // 0) | type == "number" and . < 0) or
				    (($sockopt.tcpKeepAliveInterval? // 0) | type == "number" and . < 0)) then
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
		end)
		| (if $strip_tfo == "1" and (.streamSettings.sockopt | type) == "object" then
			del(.streamSettings.sockopt.tcpFastOpen)
		else
			.
		end)
	' "${src_file}" > "${dst_file}" 2>/dev/null; then
		return 1
	fi

	# Single jq read for outbound server address + SS-2022 password normalization metadata
	meta_raw="$(run jq -r '
		([.settings.vnext[]?.address, .settings.servers[]?.address, .settings.address] | map(select(type == "string" and length > 0)) | .[0] // ""),
		(.protocol // ""),
		(if (.protocol // "") == "shadowsocks" and ((.settings.servers? | type) == "array") then (.settings.servers[0].method // "") else "" end),
		(if (.protocol // "") == "shadowsocks" and ((.settings.servers? | type) == "array") then (.settings.servers[0].password // "") else "" end)
	' "${dst_file}" 2>/dev/null || true)"
	{
		IFS= read -r ob_addr || true
		IFS= read -r ss_proto || true
		IFS= read -r ss_method || true
		IFS= read -r ss_pass || true
	} <<EOF
${meta_raw}
EOF
	if [ -n "${addr_out_file}" ]; then
		printf '%s\n' "${ob_addr}" > "${addr_out_file}" 2>/dev/null || true
	fi

	# Parity with normalize_ss2022_password() in ssconfig.sh for base64-wrapped 2022-* passwords
	if [ "${ss_proto}" = "shadowsocks" ]; then
		case "${ss_method}" in
		2022-*)
			case "${ss_pass}" in
			""|*":"*) ;;
			*)
				if type base64_decode >/dev/null 2>&1; then
					decoded_pass="$(printf '%s' "${ss_pass}" | base64_decode 2>/dev/null || true)"
				elif type base64 >/dev/null 2>&1; then
					decoded_pass="$(printf '%s' "${ss_pass}" | base64 -d 2>/dev/null || true)"
				fi
				case "${decoded_pass}" in
				*":"*)
					run jq --arg pw "${decoded_pass}" '.settings.servers[0].password = $pw' "${dst_file}" > "${dst_file}.ss2022" 2>/dev/null &&
						mv -f "${dst_file}.ss2022" "${dst_file}" || rm -f "${dst_file}.ss2022" >/dev/null 2>&1 || true
					;;
				esac
				;;
			esac
			;;
		esac
	fi
	return 0
}

hot_switch_pick_tag_and_action() {
	local runtime_conf="$1"
	local cand_file="$2"
	local hop_id="$3"
	local gen_ts="$4"
	local reserved_tags="$5"
	local base_tag="proxy${hop_id}"
	local state="" gen_tag="" seq=0

	state="$(run jq -r --arg tag "${base_tag}" --slurpfile cand "${cand_file}" '
		(.outbounds // []) | map(select(.tag == $tag)) as $hits
		| if ($hits | length) == 0 then
			"missing"
		  elif ($hits | length) == 1 and ($hits[0] == ($cand[0] + {"tag": $tag})) then
			"match"
		  else
			"conflict"
		  end
	' "${runtime_conf}" 2>/dev/null)" || return 1

	case "${state}" in
	match)
		printf 'reuse|%s\n' "${base_tag}"
		return 0
		;;
	missing)
		case " ${reserved_tags} " in
		*" ${base_tag} "*) ;;
		*)
			printf 'add|%s\n' "${base_tag}"
			return 0
			;;
		esac
		;;
	esac

	gen_tag="proxy${hop_id}_g${gen_ts}"
	while :; do
		if ! run jq -e --arg tag "${gen_tag}" 'any(.outbounds[]?; .tag == $tag)' "${runtime_conf}" >/dev/null 2>&1; then
			case " ${reserved_tags} " in
			*" ${gen_tag} "*) ;;
			*)
				printf 'add|%s\n' "${gen_tag}"
				return 0
				;;
			esac
		fi
		seq=$((seq + 1))
		gen_tag="proxy${hop_id}_g${gen_ts}_${seq}"
	done
}

hot_switch_list_gc_candidates() {
	local config="$1"

	[ -s "${config}" ] || return 1
	run jq -r '
		(.outbounds // []) as $obs
		| (
			(["api", "fss_ipv6_out"] + [(.routing.rules // [])[]?.outboundTag | select(type == "string" and length > 0)])
			| unique
		) as $seed
		| ($seed | until(
			. as $cur
			| (
				$cur
				+ [
					$obs[]
					| select((.tag // "") as $t | ($cur | index($t)) != null)
					| (.streamSettings.sockopt.dialerProxy // empty), (.proxySettings.tag // empty)
					| select(type == "string" and length > 0)
				]
			) | unique | length == ($cur | length);
			. as $cur
			| (
				$cur
				+ [
					$obs[]
					| select((.tag // "") as $t | ($cur | index($t)) != null)
					| (.streamSettings.sockopt.dialerProxy // empty), (.proxySettings.tag // empty)
					| select(type == "string" and length > 0)
				]
			) | unique
		)) as $live
		| [
			$obs[]
			| select((.tag // "") as $t | ($t | startswith("proxy")) and (($live | index($t)) == null))
		]
		| (
			map(select(((.streamSettings.sockopt.dialerProxy // "") != "") or ((.proxySettings.tag // "") != "")))
			+ map(select(((.streamSettings.sockopt.dialerProxy // "") == "") and ((.proxySettings.tag // "") == "")))
		)
		| .[].tag
	' "${config}" 2>/dev/null
}

hot_switch_single_node() {
	local target_id="$1"

	case "${target_id}" in
	''|*[!0-9]*)
		return 1
		;;
	esac
	hot_switch_ensure_state_dir || return 1
	rm -f "${HOT_NEED_DNS_RELOAD_FILE}" >/dev/null 2>&1 || true
	hot_switch_require_ready || return 1
	hot_switch_node_eligible "${target_id}" || {
		hot_switch_log "目标节点 #${target_id} 不满足无重启热切条件（非 Xray 核心、自定义多出站/复杂 JSON 或依赖 helper），降级重载。"
		return 1
	}

	# 在子 shell 中管理 umask 077 私有事务目录与 Fail-Closed 回滚 trap；备份含节点凭据。
	(
		umask 077
		conf_dir="$(dirname "${XRAY_RUNTIME_CONF}")"
		work="$(hot_switch_mktemp_dir "${XRAY_RUNTIME_CONF##*/}.hotswitch" "${conf_dir}")" || exit 1
		trap 'rm -rf "${work}"' EXIT
		trap 'exit 1' INT TERM

		cp -p "${XRAY_RUNTIME_CONF}" "${work}/previous.json" || exit 1
		if ! hot_switch_routes_match_runtime "${work}/previous.json" "${work}/live.json"; then
			hot_switch_log "运行态路由与磁盘 xray.json 不一致，拒绝盲改并降级重载。"
			exit 1
		fi

		old_default_pair="$(run jq -r '
			(.routing.rules // [])
			| map(select(((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$"))))
			| if length == 1 then (.[0].ruleTag + "|" + (.[0].outboundTag // "")) else empty end
		' "${work}/previous.json" 2>/dev/null)" || exit 1
		old_default_tag="${old_default_pair%%|*}"
		old_outbound_tag="${old_default_pair#*|}"
		[ -n "${old_default_tag}" ] && [ -n "${old_outbound_tag}" ] || exit 1

		if type fss_chain_resolve_node_hops >/dev/null 2>&1; then
			hops="$(fss_chain_resolve_node_hops "${target_id}")" || {
				hot_switch_log "目标节点 #${target_id} 链式代理校验失败，降级重载。"
				exit 1
			}
		else
			hops="${target_id}"
		fi
		reversed="$(printf '%s\n' "${hops}" | awk 'NF {ids[++n]=$0} END {for (i=n; i>0; i--) print ids[i]}')" || exit 1
		[ -n "${reversed}" ] || exit 1

		while IFS= read -r hop_id; do
			[ -n "${hop_id}" ] || continue
			if ! hot_switch_node_eligible "${hop_id}"; then
				hot_switch_log "链路节点 #${hop_id} 不支持无重启热切，降级重载。"
				exit 1
			fi
		done <<-EOF
${reversed}
EOF

		specs_file="${work}/specs.txt"
		printf '%s\n' "${reversed}" | awk '!seen[$0]++' > "${specs_file}" || exit 1
		# Invalidate stale node-tool shunt runtime artifacts for target hops so in-place edits & sub updates always rebuild fresh outbounds
		hot_switch_invalidate_runtime_artifacts "${specs_file}" || {
			hot_switch_log "清理目标节点旧运行产物缓存失败，降级重载。"
			exit 1
		}
		if ! fss_shunt_try_prepare_webtest_outbounds "${specs_file}" "${specs_file}"; then
			hot_switch_log "生成目标节点 #${target_id} 出站片段失败，降级重载。"
			exit 1
		fi

		gen_ts="$(date +%s 2>/dev/null || echo 0)"
		: > "${work}/add_plan.tsv" || exit 1
		: > "${work}/added_tags.txt" || exit 1
		: > "${work}/unlisted_domains.txt" || exit 1
		prev_tag=""
		reserved_tags=""
		target_tag=""
		hop_seq=0

		while IFS= read -r hop_id; do
			[ -n "${hop_id}" ] || continue
			hop_seq=$((hop_seq + 1))
			src_out="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_outbounds.json"
			src_extra="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${hop_id}_extra_outbounds.json"
			if [ ! -s "${src_out}" ] || [ -s "${src_extra}" ]; then
				hot_switch_log "节点 #${hop_id} 出站文件缺失或包含多出站拓扑，降级重载。"
				exit 1
			fi
			if hot_switch_node_needs_helper "${hop_id}"; then
				hot_switch_log "节点 #${hop_id} 依赖外部 helper 进程，降级重载。"
				exit 1
			fi
			norm_file="${work}/norm_${hop_seq}.json"
			addr_file="${work}/addr_${hop_seq}.txt"
			if ! hot_switch_normalize_outbound_file "${src_out}" "${norm_file}" "${prev_tag}" "${addr_file}"; then
				hot_switch_log "规范化节点 #${hop_id} 出站片段失败，降级重载。"
				exit 1
			fi
			hop_addr=""
			[ -r "${addr_file}" ] && IFS= read -r hop_addr < "${addr_file}" || true
			hot_switch_collect_unlisted_domain "${norm_file}" "${work}/unlisted_domains.txt" "${hop_addr}" || exit 1
			pick="$(hot_switch_pick_tag_and_action "${work}/previous.json" "${norm_file}" "${hop_id}" "${gen_ts}" "${reserved_tags}")" || exit 1
			action="${pick%%|*}"
			assigned_tag="${pick#*|}"
			[ -n "${assigned_tag}" ] || exit 1
			reserved_tags="${reserved_tags} ${assigned_tag}"

			if [ "${action}" = "add" ]; then
				tagged_file="${work}/add_${hop_seq}.json"
				run jq --arg tag "${assigned_tag}" '. + {"tag": $tag}' "${norm_file}" > "${tagged_file}" 2>/dev/null || exit 1
				printf '%s|%s|%s|%s\n' "${hop_seq}" "${assigned_tag}" "${tagged_file}" "${hop_addr}" >> "${work}/add_plan.tsv" || exit 1
			fi
			prev_tag="${assigned_tag}"
			target_tag="${assigned_tag}"
		done <<-EOF
${reversed}
EOF
		[ -n "${target_tag}" ] || exit 1

		# If any target/chain domain is not yet in runtime direct DNS lists, return exit code 2
		# WITHOUT mutating HOT_NODE_DOMAINS_FILE, ipset, or Xray state so caller refreshes DNS first.
		if [ -s "${work}/unlisted_domains.txt" ]; then
			mkdir -p "$(dirname "${HOT_NEED_DNS_RELOAD_FILE}")" >/dev/null 2>&1 || exit 1
			cp -f "${work}/unlisted_domains.txt" "${HOT_NEED_DNS_RELOAD_FILE}" || exit 1
			hot_switch_log "检测到未收录节点域名，需先由上层刷新 DNS 后再执行无重启热切。"
			exit 2
		fi

		if [ ! -s "${work}/add_plan.tsv" ] && [ "${target_tag}" = "${old_outbound_tag}" ]; then
			hot_switch_log "目标节点 #${target_id}（${target_tag}）与当前运行态出站一致，跳过出站与路由变更。"
		else
			if ! hot_switch_slurp_planned_outbounds "${work}/add_plan.tsv" "${work}/added_obs.json"; then
				hot_switch_log "聚合待注入出站配置失败，降级重载。"
				exit 1
			fi

			# Step 3: Write Fail-Closed bypass rules for every outbound to be injected before any API write
			if [ -s "${work}/add_plan.tsv" ]; then
				while IFS='|' read -r plan_seq plan_tag plan_file plan_addr; do
					[ -n "${plan_tag}" ] || continue
					if ! hot_switch_bypass_outbound_server "${plan_file}" "${plan_addr}"; then
						hot_switch_log "写入出站 ${plan_tag} 绕过规则失败，降级重载。"
						exit 1
					fi
				done < "${work}/add_plan.tsv"
			fi

			new_default_tag="fss_default__g${gen_ts}"
			rule_seq=0
			while [ "${new_default_tag}" = "${old_default_tag}" ]; do
				rule_seq=$((rule_seq + 1))
				new_default_tag="fss_default__g${gen_ts}_${rule_seq}"
			done

			apply_routes_adrules_fallback() {
				run "${XRAY_BIN}" api adrules --server="${XRAY_API_SERVER}" "${XRAY_RUNTIME_CONF}" >/dev/null 2>&1 &&
					hot_switch_routes_match_runtime "${XRAY_RUNTIME_CONF}" "${work}/live.json"
			}

			apply_routes_xapi() {
				: > "${work}/route_mutated" || true
				if ! hot_switch_add_rule "${new_default_tag}" "${target_tag}"; then
					return 1
				fi
				if ! hot_switch_remove_rule "${old_default_tag}"; then
					return 1
				fi
				hot_switch_routes_match_runtime "${XRAY_RUNTIME_CONF}" "${work}/live.json"
			}

			restore_routes_rollback() {
				local rb_flags="" has_old="0" has_new="0"

				if hot_switch_routes_match_runtime "${XRAY_RUNTIME_CONF}" "${work}/live.json"; then
					return 0
				fi
				if [ -s "${work}/live.json" ]; then
					rb_flags="$(run jq -r --arg old_t "${old_default_tag}" --arg new_t "${new_default_tag}" '
						(if any(.rules[]?; .rule_tag == $old_t) then "1" else "0" end) + "|" +
						(if any(.rules[]?; .rule_tag == $new_t) then "1" else "0" end)
					' "${work}/live.json" 2>/dev/null || printf '0|0')"
					has_old="${rb_flags%%|*}"
					has_new="${rb_flags#*|}"
					# Zero-gap rollback: restore old default catch-all BEFORE removing the staged rule
					if [ "${has_old}" != "1" ]; then
						hot_switch_add_rule "${old_default_tag}" "${old_outbound_tag}" >/dev/null 2>&1 || true
					fi
					if [ "${has_new}" = "1" ]; then
						hot_switch_remove_rule "${new_default_tag}" >/dev/null 2>&1 || true
					fi
					if hot_switch_routes_match_runtime "${XRAY_RUNTIME_CONF}" "${work}/live.json"; then
						return 0
					fi
				fi
				hot_switch_log "xapi-tool 路由回滚后仍未与旧配置一致，尝试使用 xray api adrules 兜底恢复。"
				apply_routes_adrules_fallback
			}

			rollback_switch() {
				local routes_ok="1"
				trap '' INT TERM
				if [ -f "${work}/next_ready" ] && [ ! -f "${work}/next.json" ]; then
					if mv -f "${work}/previous.json" "${XRAY_RUNTIME_CONF}" 2>/dev/null; then
						if [ -f "${work}/route_mutated" ]; then
							if ! restore_routes_rollback; then
								routes_ok="0"
								hot_switch_log "无法确认 Xray 已恢复旧路由表，交由代理重载恢复。"
							fi
						fi
					else
						routes_ok="0"
						hot_switch_log "恢复磁盘 xray.json 失败，备份保留在 ${work}/previous.json。"
						return 1
					fi
				fi
				if [ "${routes_ok}" = "1" ] && [ -s "${work}/added_tags.txt" ]; then
					awk '{lines[NR]=$0} END {for (i=NR; i>=1; i--) print lines[i]}' "${work}/added_tags.txt" | while IFS= read -r rb_tag; do
						[ -n "${rb_tag}" ] || continue
						hot_switch_remove_outbound "${rb_tag}" >/dev/null 2>&1 || true
					done
				fi
				rm -rf "${work}"
			}

			trap 'rollback_switch' EXIT

			# Step 4: Batch-add new outbounds in dialer-first order via a single xray api ado call
			if [ -s "${work}/add_plan.tsv" ]; then
				plan_tags_csv=""
				while IFS='|' read -r plan_seq plan_tag plan_file plan_addr; do
					[ -n "${plan_tag}" ] || continue
					printf '%s\n' "${plan_tag}" >> "${work}/added_tags.txt" || exit 1
					if [ -n "${plan_tags_csv}" ]; then
						plan_tags_csv="${plan_tags_csv},${plan_tag}"
					else
						plan_tags_csv="${plan_tag}"
					fi
				done < "${work}/add_plan.tsv"
				hot_switch_log "批量动态注入出站：${plan_tags_csv}"
				if ! hot_switch_add_outbounds_batch "${work}/added_obs.json" "${work}"; then
					hot_switch_log "批量动态注入出站（${plan_tags_csv}）失败，回滚本次新增出站。"
					exit 1
				fi
			fi

			# Step 5: Construct next.json, atomically persist, switch default rule via xapi-tool and verify readback
			if ! run jq -e --arg target "${target_tag}" --arg new_rule_tag "${new_default_tag}" --slurpfile added "${work}/added_obs.json" '
				($added[0] | map(.tag)) as $add_tags
				| (((.outbounds // []) | map(select((.tag // "") as $t | ($add_tags | index($t)) == null))) + $added[0]) as $merged_obs
				| select(any($merged_obs[]; .tag == $target))
				| (.routing.rules // []) as $rules
				| ($rules | map(select(.inboundTag == ["api-in"] and .outboundTag == "api"))) as $api_rules
				| ($rules | map(select((.ruleTag // "") == "fss_in_ipv6_exit"))) as $ipv6_rules
				| ($rules | map(select(((.ruleTag // "") | test("^fss_default(__g[0-9]+(_[0-9]+)?)?$"))))) as $default_rules
				| select(($api_rules | length) == 1 and ($default_rules | length) == 1)
				| .outbounds = $merged_obs
				| .routing.rules = (
					$api_rules
					+ $ipv6_rules
					+ ($default_rules | map(.ruleTag = $new_rule_tag | .network = "tcp,udp" | .outboundTag = $target))
				)
			' "${work}/previous.json" > "${work}/next.json" 2>/dev/null; then
				hot_switch_log "构造目标路由配置失败，回滚本次新增出站。"
				exit 1
			fi

			: > "${work}/next_ready" || exit 1
			if ! mv -f "${work}/next.json" "${XRAY_RUNTIME_CONF}"; then
				hot_switch_log "原子写入 ${XRAY_RUNTIME_CONF} 失败，回滚本次新增出站。"
				exit 1
			fi
			if ! apply_routes_xapi; then
				hot_switch_log "xapi-tool 切换路由或回读校验失败，自动回滚至切换前配置。"
				exit 1
			fi

			# Commit point reached: disarm rollback trap before GC phase
			trap 'rm -rf "${work}"' EXIT
		fi

		# Step 6: Garbage-collect unreachable old proxy* outbounds (protecting api & fss_ipv6_out closure)
		gc_list="$(hot_switch_list_gc_candidates "${XRAY_RUNTIME_CONF}" || true)"
		if [ -n "${gc_list}" ]; then
			: > "${work}/gc_removed.txt"
			while IFS= read -r gc_tag; do
				[ -n "${gc_tag}" ] || continue
				if hot_switch_remove_outbound "${gc_tag}"; then
					printf '%s\n' "${gc_tag}" >> "${work}/gc_removed.txt"
				fi
			done <<-EOF
${gc_list}
EOF
			if [ -s "${work}/gc_removed.txt" ]; then
				gc_rm_lines="$(cat "${work}/gc_removed.txt" 2>/dev/null || true)"
				if [ -n "${gc_rm_lines}" ] && run jq --arg rm_lines "${gc_rm_lines}" '
					($rm_lines | split("\n") | map(select(length > 0))) as $rm
					| .outbounds = ((.outbounds // []) | map(select((.tag // "") as $t | ($rm | index($t)) == null)))
				' "${XRAY_RUNTIME_CONF}" > "${work}/pruned.json" 2>/dev/null; then
					mv -f "${work}/pruned.json" "${XRAY_RUNTIME_CONF}" >/dev/null 2>&1 || true
				fi
			fi
		fi
		hot_switch_log "已完成节点 #${target_id} 无重启出站热切（${target_tag}）。"
		exit 0
	)
}

if [ -z "${FSS_XRAY_HOT_SWITCH_LIB_ONLY:-}" ]; then
	exec 9>>"${HOT_SWITCH_LOCK_FILE}" || exit 1
	if ! flock -n 9; then
		hot_switch_log "已有单节点热切任务在执行或无法获取锁。"
		exit 1
	fi
	trap 'flock -u 9' EXIT
	trap 'exit 1' INT TERM

	case "$1" in
	stage)
		hot_switch_single_node "$2"
		;;
	*)
		echo "Usage: $0 stage <node_id>"
		exit 1
		;;
	esac
fi
