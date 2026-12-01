#!/bin/sh

source /koolshare/scripts/ss_base.sh
source /koolshare/scripts/ss_node_shunt.sh

XRAY_API_SERVER="${XRAY_API_SERVER:-127.0.0.1:10085}"
XAPI_TOOL_BIN="${XAPI_TOOL_BIN:-/koolshare/bin/xapi-tool}"
XRAY_BIN="${XRAY_BIN:-/koolshare/bin/xray}"
XRAY_RUNTIME_CONF="${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}"
HOT_STATE_DIR="${HOT_STATE_DIR:-/tmp/fancyss_shunt_hot_reload}"
HOT_BASE_FILE="${HOT_STATE_DIR}/base.tsv"
HOT_LAST_FILE="${HOT_STATE_DIR}/applied.tsv"
HOT_NEXT_FILE="${HOT_STATE_DIR}/next.tsv"
HOT_STAGE_FILE="${HOT_STATE_DIR}/stage.tsv"
HOT_LOCK_FILE="${HOT_LOCK_FILE:-/var/lock/fss_shunt_hot_reload.lock}"
HOT_BASE_RULE_TS_FILE="${HOT_STATE_DIR}/base_rule_ts"
HOT_APPLIED_RULE_TS_FILE="${HOT_STATE_DIR}/applied_rule_ts"
HOT_BASE_RULES_B64_FILE="${HOT_STATE_DIR}/base_rules.b64"
HOT_BASE_DEFAULT_FILE="${HOT_STATE_DIR}/base_default_node"
HOT_BASE_DEFAULT_DIALER_FILE="${HOT_STATE_DIR}/base_default_dialer_node"
HOT_BASE_DEFAULT_DIALER_IDENTITY_FILE="${HOT_STATE_DIR}/base_default_dialer_identity"
HOT_NEED_DNS_RELOAD_FILE="${HOT_STATE_DIR}/need_dns_reload"
HOT_APPLIED_PROXY_DOMAINS_SIG_FILE="${HOT_STATE_DIR}/applied_proxy_domains.sig"

hot_log() {
	echo_date "[hot-reload] $*"
}

hot_ensure_state_dir() {
	mkdir -p "${HOT_STATE_DIR}" >/dev/null 2>&1 || return 1
}

hot_require_ready() {
	fss_shunt_mode_selected || {
		hot_log "当前不是 xray 分流模式，跳过。"
		return 1
	}
	[ -x "${XAPI_TOOL_BIN}" ] || {
		hot_log "缺少 xapi-tool，无法执行热重载。"
		return 1
	}
	pidof xray >/dev/null 2>&1 || {
		hot_log "Xray 未运行，无法执行热重载。"
		return 1
	}
	return 0
}

hot_runtime_target_tag() {
	local target_id="$1"
	if type fss_shunt_target_outbound_tag >/dev/null 2>&1; then
		fss_shunt_target_outbound_tag "${target_id}"
		return 0
	fi
	if fss_shunt_target_is_direct "${target_id}"; then
		echo direct
	elif fss_shunt_target_is_reject "${target_id}"; then
		echo reject
	else
		case "${target_id}" in
		*:NONE|*:none) echo "proxy${target_id%%:*}_d0" ;;
		*:*) echo "proxy${target_id%%:*}_d${target_id#*:}" ;;
		*) echo "proxy${target_id}" ;;
		esac
	fi
}

hot_target_loaded() {
	local target_id="$1"
	local tag="$(hot_runtime_target_tag "${target_id}")"
	grep -q '"tag"[[:space:]]*:[[:space:]]*"'"${tag}"'"' "${XRAY_RUNTIME_CONF}" 2>/dev/null
}

hot_build_next_state() {
	hot_ensure_state_dir || return 1
	fss_shunt_cleanup_runtime >/dev/null 2>&1 || true
	fss_shunt_prepare_runtime || return 1
	fss_shunt_write_hot_reload_state "${HOT_NEXT_FILE}" || return 1
	return 0
}

hot_mark_need_dns_reload() {
	local reason="${1:-}"
	hot_ensure_state_dir >/dev/null 2>&1 || return 1
	printf '%s\n' "${reason:-1}" > "${HOT_NEED_DNS_RELOAD_FILE}"
}

hot_proxy_domains_sig() {
	local proxy_file=""
	if type fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1; then
		fss_shunt_resolve_proxy_domain_file >/dev/null 2>&1 || true
		proxy_file="${FSS_SHUNT_PROXY_DOMAIN_FILE_RESULT}"
	elif type fss_shunt_get_proxy_domain_file >/dev/null 2>&1; then
		proxy_file="$(fss_shunt_get_proxy_domain_file 2>/dev/null)"
	fi
	if [ -n "${proxy_file}" ] && [ -s "${proxy_file}" ]; then
		fss_content_signature < "${proxy_file}"
	else
		echo "empty"
	fi
}

hot_node_needs_helper() {
	local node_id="$1"
	local meta_file=""
	local start_script=""
	for meta_file in \
		"${FSS_SHUNT_RUNTIME_ARTIFACT_DIR}/meta/${node_id}.meta" \
		"${FSS_WEBTEST_CACHE_DIR}/meta/${node_id}.meta"
	do
		if [ -f "${meta_file}" ] && grep -q '^has_start=1$' "${meta_file}" 2>/dev/null; then
			return 0
		fi
	done
	for start_script in \
		"${FSS_SHUNT_RUNTIME_ARTIFACT_DIR}/nodes/${node_id}_start.sh" \
		"${FSS_WEBTEST_CACHE_NODE_DIR}/${node_id}_start.sh"
	do
		if [ -f "${start_script}" ]; then
			return 0
		fi
	done
	return 1
}

hot_bypass_new_outbound_server() {
	local outbound_file="$1"
	local white_list_file="${HOT_WHITE_LIST_FILE:-/tmp/white_list.txt}"
	local node_domains_file="${HOT_NODE_DOMAINS_FILE:-/tmp/ss_node_domains.txt}"
	local addr=""
	local resolved_ip=""

	[ -s "${outbound_file}" ] || return 0
	addr="$(run jq -r '[.settings.vnext[]?.address, .settings.servers[]?.address, .settings.address] | map(select(type == "string" and length > 0)) | .[0] // empty' "${outbound_file}" 2>/dev/null)"
	[ -n "${addr}" ] || return 0
	case "${addr}" in
	127.*|::1|localhost)
		return 0
		;;
	esac
	if printf '%s' "${addr}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
		ipset -! add ignlist "${addr}" >/dev/null 2>&1 || return 1
		ipset -! add white_static "${addr}" >/dev/null 2>&1 || return 1
	elif printf '%s' "${addr}" | grep -Fq ':'; then
		ipset -! add ignlist6 "${addr}" >/dev/null 2>&1 || return 1
		ipset -! add white_static6 "${addr}" >/dev/null 2>&1 || return 1
	else
		if [ ! -f "${node_domains_file}" ] || ! grep -Fxq "${addr}" "${node_domains_file}" 2>/dev/null; then
			printf '%s\n' "${addr}" >> "${node_domains_file}" 2>/dev/null || true
		fi
		if [ ! -f "${white_list_file}" ] || ! grep -Fxq "${addr}" "${white_list_file}" 2>/dev/null; then
			printf '%s\n' "${addr}" >> "${white_list_file}" 2>/dev/null || true
			hot_log "新节点域名 ${addr} 已加入节点直连与白名单，热更新后联动刷新 DNS。"
			hot_mark_need_dns_reload "new_outbound_domain:${addr}"
		fi
		if type nslookup >/dev/null 2>&1; then
			for resolved_ip in $(nslookup "${addr}" 2>/dev/null | awk '/^Address [0-9]+: /{print $3}' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | grep -v '^127\.'); do
				ipset -! add ignlist "${resolved_ip}" >/dev/null 2>&1 || true
			done
		fi
	fi
	return 0
}

hot_remove_outbound() {
	local tag="$1"
	[ -n "${tag}" ] || return 0
	run "${XAPI_TOOL_BIN}" handler-remove-outbound --server "${XRAY_API_SERVER}" --tag "${tag}" >/dev/null 2>&1 || return 1
}

hot_add_outbound_from_file() {
	local node_id="$1"
	local outbound_file="$2"
	local ado_file="${HOT_STATE_DIR}/.ado_${node_id}.$$.json"
	local ret=0

	[ -x "${XRAY_BIN}" ] || {
		hot_log "缺少 xray 可执行文件，无法动态注入出站 proxy${node_id}。"
		return 1
	}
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

hot_append_outbound_to_runtime_conf() {
	local outbound_file="$1"
	local tmp_conf="${XRAY_RUNTIME_CONF}.hot.$$"

	[ -f "${XRAY_RUNTIME_CONF}" ] && [ -s "${outbound_file}" ] || return 1
	if ! run jq --slurpfile ob "${outbound_file}" '
		.outbounds = ((.outbounds // []) | map(select(.tag != $ob[0].tag))) + [$ob[0]]
	' "${XRAY_RUNTIME_CONF}" > "${tmp_conf}" 2>/dev/null; then
		rm -f "${tmp_conf}" >/dev/null 2>&1 || true
		return 1
	fi
	mv -f "${tmp_conf}" "${XRAY_RUNTIME_CONF}" >/dev/null 2>&1 || {
		rm -f "${tmp_conf}" >/dev/null 2>&1 || true
		return 1
	}
	return 0
}

# Print missing specs in dialer-first order. A stale loaded outbound must be
# rebuilt before a rule or failover route can start using it.
hot_collect_missing_chain_nodes() {
	local target_spec="$1" base_id="" dialer_ov="" hops="" reversed="" hop_id="" dialer_tag="" state=""
	local total_hops=0 hop_idx=0 hop_spec="" hop_tag=""
	base_id="${target_spec%%:*}"
	case "${target_spec}" in
	*:*) dialer_ov="${target_spec#*:}" ;;
	esac
	if type fss_chain_resolve_target_hops >/dev/null 2>&1; then
		hops="$(fss_chain_resolve_target_hops "${base_id}" "${dialer_ov}")" || return 1
	else
		hops="$(fss_chain_resolve_node_hops "${base_id}")" || return 1
	fi
	reversed="$(printf '%s\n' "${hops}" | awk 'NF {ids[++n]=$0} END {for (i=n; i>0; i--) print ids[i]}')" || return 1
	[ -n "${reversed}" ] || return 1
	total_hops="$(printf '%s\n' "${reversed}" | awk 'NF {n++} END {print n+0}')"
	while IFS= read -r hop_id; do
		[ -n "${hop_id}" ] || continue
		hop_idx=$((hop_idx + 1))
		if [ "${hop_idx}" = "${total_hops}" ]; then
			hop_spec="${target_spec}"
			if type hot_runtime_target_tag >/dev/null 2>&1; then
				hop_tag="$(hot_runtime_target_tag "${target_spec}")"
			else
				case "${target_spec}" in
				*:NONE|*:none) hop_tag="proxy${target_spec%%:*}_d0" ;;
				*:*) hop_tag="proxy${target_spec%%:*}_d${target_spec#*:}" ;;
				*) hop_tag="proxy${target_spec}" ;;
				esac
			fi
		else
			hop_spec="${hop_id}"
			hop_tag="proxy${hop_id}"
		fi
		state="$(run jq -er --arg tag "${hop_tag}" --arg dialer "${dialer_tag}" '
			.outbounds | arrays | map(select(.tag == $tag))
			| if length == 0 then "missing"
			  elif length == 1 and (.[0].streamSettings.sockopt.dialerProxy // "") == $dialer
			       and (.[0].proxySettings.tag // "") == "" then "loaded"
			  else error("outbound binding mismatch") end
		' "${XRAY_RUNTIME_CONF}" 2>/dev/null)" || return 1
		if [ "${state}" = "missing" ]; then
			printf '%s\n' "${hop_spec}"
		elif [ "${state}" != "loaded" ] || fss_node_has_custom_multi_outbounds "${hop_id}"; then
			# Internal outbound links require rebuilding the custom JSON graph.
			return 1
		fi
		dialer_tag="${hop_tag}"
	done <<-EOF
${reversed}
EOF
	return 0
}

hot_ensure_targets_loaded() {
	local targets_file="${1:-${HOT_NEXT_FILE}}"
	local line tag target_id domain_files ip_files domain_rules ip_rules place
	local missing_ids_file="${HOT_STATE_DIR}/missing_ids.$$"
	local unique_ids_file="${HOT_STATE_DIR}/unique_ids.$$"
	local plain_ids_file="${HOT_STATE_DIR}/plain_ids.$$"
	local added_tags=""
	local added_tag=""
	local node_spec=""
	local base_id=""
	local file_key=""
	local out_tag=""
	local outbound_file=""
	local extra_file=""
	local extra_idx=0
	local extra_item=""
	local extra_tmp=""
	local extra_tag=""

	[ -s "${targets_file}" ] || return 0
	: > "${missing_ids_file}" || return 1
	while IFS='|' read -r tag target_id domain_files ip_files domain_rules ip_rules place
	do
		[ -n "${target_id}" ] || continue
		if fss_shunt_target_is_direct "${target_id}" || fss_shunt_target_is_reject "${target_id}"; then
			if ! hot_target_loaded "${target_id}"; then
				hot_log "基础出站 ${target_id} 未加载到运行中的 xray，需冷启动完整重建。"
				rm -f "${missing_ids_file}" >/dev/null 2>&1 || true
				return 1
			fi
			continue
		fi
		if ! hot_collect_missing_chain_nodes "${target_id}" >> "${missing_ids_file}"; then
			hot_log "分流节点 ${target_id} 的前置链路无法确认，回退重建出站。"
			rm -f "${missing_ids_file}"
			return 1
		fi
	done < "${targets_file}"

	if [ ! -s "${missing_ids_file}" ]; then
		rm -f "${missing_ids_file}" >/dev/null 2>&1 || true
		return 0
	fi

	# Deduplicate while preserving topological order (outermost hop first)
	awk '!seen[$0]++' "${missing_ids_file}" > "${unique_ids_file}" && mv -f "${unique_ids_file}" "${missing_ids_file}"
	awk 'NF && $0 !~ /:/' "${missing_ids_file}" > "${plain_ids_file}"
	hot_log "检测到未加载的新分流节点，尝试通过 xray api ado 动态注入出站..."
	if ! fss_shunt_try_prepare_webtest_outbounds "${missing_ids_file}" "${plain_ids_file}"; then
		hot_log "生成新分流节点出站配置失败，回退冷启动完整重建。"
		rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
		return 1
	fi

	while IFS= read -r node_spec
	do
		[ -n "${node_spec}" ] || continue
		base_id="${node_spec%%:*}"
		if type fss_shunt_spec_file_key >/dev/null 2>&1; then
			file_key="$(fss_shunt_spec_file_key "${node_spec}")"
		else
			file_key="${base_id}"
		fi
		out_tag="proxy${file_key}"
		outbound_file="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${file_key}_outbounds.json"
		extra_file="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${file_key}_extra_outbounds.json"
		if [ ! -s "${outbound_file}" ]; then
			hot_log "节点 ${node_spec} 出站配置缺失，回退冷启动完整重建。"
			for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
			rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
			return 1
		fi
		if hot_node_needs_helper "${base_id}"; then
			hot_log "节点 ${base_id} 依赖外部辅助进程，不支持动态注入，回退冷启动完整重建。"
			for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
			rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
			return 1
		fi
		if [ -s "${extra_file}" ]; then
			extra_idx=0
			while IFS= read -r extra_item
			do
				[ -n "${extra_item}" ] || continue
				extra_idx=$((extra_idx + 1))
				extra_tmp="${HOT_STATE_DIR}/.extra_${file_key}_${extra_idx}.$$.json"
				printf '%s\n' "${extra_item}" > "${extra_tmp}" || {
					for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
					rm -f "${missing_ids_file}" "${plain_ids_file}" "${extra_tmp}" >/dev/null 2>&1 || true
					return 1
				}
				extra_tag="$(run jq -r '.tag // empty' "${extra_tmp}" 2>/dev/null)"
				if ! hot_bypass_new_outbound_server "${extra_tmp}"; then
					for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
					rm -f "${missing_ids_file}" "${plain_ids_file}" "${extra_tmp}" >/dev/null 2>&1 || true
					return 1
				fi
				if ! hot_add_outbound_from_file "${file_key}_c${extra_idx}" "${extra_tmp}"; then
					hot_log "动态注入自定义前置出站 ${extra_tag:-#${extra_idx}} 失败，回滚本次新增出站。"
					for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
					rm -f "${missing_ids_file}" "${plain_ids_file}" "${extra_tmp}" >/dev/null 2>&1 || true
					return 1
				fi
				[ -n "${extra_tag}" ] && added_tags="${added_tags} ${extra_tag}"
				if ! hot_append_outbound_to_runtime_conf "${extra_tmp}"; then
					for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
					rm -f "${missing_ids_file}" "${plain_ids_file}" "${extra_tmp}" >/dev/null 2>&1 || true
					return 1
				fi
				rm -f "${extra_tmp}" >/dev/null 2>&1 || true
			done <<-EOF
$(run jq -c '.[]?' "${extra_file}" 2>/dev/null)
EOF
		fi
		if ! hot_bypass_new_outbound_server "${outbound_file}"; then
			for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
			rm -f "${missing_ids_file}" "${plain_ids_file}"
			return 1
		fi
		hot_log "动态注入新出站：${out_tag}"
		if ! hot_add_outbound_from_file "${file_key}" "${outbound_file}"; then
			hot_log "动态注入出站 ${out_tag} 失败，回滚本次新增出站。"
			for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
			rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
			return 1
		fi
		added_tags="${added_tags} ${out_tag}"
		hot_append_outbound_to_runtime_conf "${outbound_file}" || {
			hot_log "同步写入运行时 xray.json 失败，回滚本次新增出站。"
			for added_tag in ${added_tags}; do hot_remove_outbound "${added_tag}" >/dev/null 2>&1 || true; done
			rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
			return 1
		}
	done < "${missing_ids_file}"

	rm -f "${missing_ids_file}" "${plain_ids_file}" >/dev/null 2>&1 || true
	return 0
}

hot_verify_targets_loaded() {
	hot_ensure_targets_loaded
}

hot_remove_rule() {
	local tag="$1"
	[ -n "${tag}" ] || return 0
	run "${XAPI_TOOL_BIN}" routing-remove-rule --server "${XRAY_API_SERVER}" --rule-tag "${tag}" >/dev/null 2>&1 || return 1
}

hot_add_rule() {
	local tag="$1"
	local target_id="$2"
	local domain_files="$3"
	local ip_files="$4"
	local domain_rules="$5"
	local ip_rules="$6"
	local part=""
	local ip_rule_file=""
	local target_tag="$(hot_runtime_target_tag "${target_id}")"
	set -- routing-add-rule --server "${XRAY_API_SERVER}" --rule-tag "${tag}" --target-tag "${target_tag}"
	if [ -n "${domain_files}" ]; then
		set -- "$@" --domain-file "${domain_files}"
	fi
	if [ -n "${domain_rules}" ]; then
		OLDIFS="$IFS"
		IFS=','
		for part in ${domain_rules}
		do
			[ -n "${part}" ] || continue
			set -- "$@" --domain-rule "${part}"
		done
		IFS="$OLDIFS"
	fi
	if [ -n "${ip_files}" ]; then
		OLDIFS="$IFS"
		IFS=','
		for part in ${ip_files}
		do
			[ -n "${part}" ] || continue
			set -- "$@" --ip-file "${part}"
		done
		IFS="$OLDIFS"
	fi
	if [ -n "${ip_rules}" ]; then
		ip_rule_file="${HOT_STATE_DIR}/.${tag}.iprules.$$"
		printf '%s\n' "${ip_rules}" | tr ',' '\n' > "${ip_rule_file}"
		set -- "$@" --ip-file "${ip_rule_file}"
	fi
	if [ -z "${domain_files}${ip_files}${domain_rules}${ip_rules}" ]; then
		set -- "$@" --match-all
	fi
	run "${XAPI_TOOL_BIN}" "$@" >/dev/null 2>&1
	local ret=$?
	rm -f "${ip_rule_file}" >/dev/null 2>&1 || true
	[ "${ret}" = "0" ] || return 1
}

hot_reverse_rules_file() {
	local src_file="$1"
	local out_file="$2"

	[ -f "${src_file}" ] || return 1
	awk '{lines[NR]=$0} END {for (i=NR; i>=1; i--) print lines[i]}' "${src_file}" > "${out_file}"
}

hot_remove_rules_from_file() {
	local src_file="$1"
	local reverse="${2:-0}"
	local read_file="${src_file}"
	local reverse_file=""
	local old_tag=""

	[ -s "${src_file}" ] || return 0
	if [ "${reverse}" = "1" ]; then
		reverse_file="${HOT_STATE_DIR}/reverse.$$"
		hot_reverse_rules_file "${src_file}" "${reverse_file}" || return 1
		read_file="${reverse_file}"
	fi
	while IFS='|' read -r old_tag _
	do
		[ -n "${old_tag}" ] || continue
		hot_log "删除托管规则：${old_tag}"
		hot_remove_rule "${old_tag}" || {
			rm -f "${reverse_file}" >/dev/null 2>&1
			return 1
		}
	done < "${read_file}"
	rm -f "${reverse_file}" >/dev/null 2>&1
	return 0
}

hot_list_all_runtime_rule_tags() {
	local raw_file="${HOT_STATE_DIR}/.routing_list_raw.$$"
	local tags_file="${HOT_STATE_DIR}/.routing_list_tags.$$"

	hot_ensure_state_dir >/dev/null 2>&1 || return 1
	if ! run "${XAPI_TOOL_BIN}" routing-list-rule --server "${XRAY_API_SERVER}" > "${raw_file}" 2>/dev/null; then
		rm -f "${raw_file}" "${tags_file}" >/dev/null 2>&1 || true
		return 1
	fi
	if ! run jq -r '.rules[]? | (.rule_tag // empty)' "${raw_file}" > "${tags_file}" 2>/dev/null; then
		rm -f "${raw_file}" "${tags_file}" >/dev/null 2>&1 || true
		return 1
	fi
	cat "${tags_file}"
	local cat_rc=$?
	rm -f "${raw_file}" "${tags_file}" >/dev/null 2>&1 || true
	return "${cat_rc}"
}

hot_runtime_managed_rule_tags() {
	local all_tags=""
	all_tags="$(hot_list_all_runtime_rule_tags)" || return 1
	printf '%s\n' "${all_tags}" | awk '/^fss_/ && !/^fss_in_/'
}

hot_remove_runtime_rules_except() {
	local keep_file="$1"
	local runtime_tags_file="${HOT_STATE_DIR}/runtime_tags.$$"
	local reverse_file="${HOT_STATE_DIR}/runtime_reverse.$$"
	local old_tag=""

	hot_runtime_managed_rule_tags > "${runtime_tags_file}" 2>/dev/null || true
	[ -s "${runtime_tags_file}" ] || {
		rm -f "${runtime_tags_file}" >/dev/null 2>&1
		return 0
	}
	hot_reverse_rules_file "${runtime_tags_file}" "${reverse_file}" || {
		rm -f "${runtime_tags_file}" >/dev/null 2>&1
		return 1
	}
	while IFS= read -r old_tag
	do
		[ -n "${old_tag}" ] || continue
		if [ -n "${keep_file}" ] && [ -f "${keep_file}" ] && grep -q '^'"${old_tag}"'|' "${keep_file}" 2>/dev/null; then
			continue
		fi
		hot_log "删除旧规则：${old_tag}"
		hot_remove_rule "${old_tag}" || {
			rm -f "${runtime_tags_file}" "${reverse_file}" >/dev/null 2>&1
			return 1
		}
	done < "${reverse_file}"
	rm -f "${runtime_tags_file}" "${reverse_file}" >/dev/null 2>&1
	return 0
}

hot_apply_rules_from_file() {
	local src_file="$1"
	local tag=""
	local target_id=""
	local domain_files=""
	local ip_files=""
	local domain_rules=""
	local ip_rules=""
	local place=""

	[ -s "${src_file}" ] || return 0
	while IFS='|' read -r tag target_id domain_files ip_files domain_rules ip_rules place
	do
		[ -n "${tag}" ] || continue
		hot_log "追加新规则：${tag} -> ${target_id}"
		hot_add_rule "${tag}" "${target_id}" "${domain_files}" "${ip_files}" "${domain_rules}" "${ip_rules}" || return 1
	done < "${src_file}"
	return 0
}

hot_remove_all_managed_rules() {
	hot_remove_rules_from_file "${HOT_LAST_FILE}"
}

hot_apply_all_rules() {
	hot_apply_rules_from_file "${HOT_NEXT_FILE}"
}

hot_remove_staged_rules() {
	hot_remove_rules_from_file "${HOT_STAGE_FILE}" 1
}

hot_apply_staged_rules() {
	hot_apply_rules_from_file "${HOT_STAGE_FILE}"
}

hot_seed_state() {
	local sig=""
	sig="$(hot_proxy_domains_sig)" || return 1
	cp -f "${HOT_NEXT_FILE}" "${HOT_BASE_FILE}" >/dev/null 2>&1
	cp -f "${HOT_NEXT_FILE}" "${HOT_LAST_FILE}" >/dev/null 2>&1
	printf '%s\n' "$(hot_current_rule_ts)" > "${HOT_BASE_RULE_TS_FILE}"
	printf '%s\n' "$(hot_current_rule_ts)" > "${HOT_APPLIED_RULE_TS_FILE}"
	dbus get ss_basic_shunt_rules > "${HOT_BASE_RULES_B64_FILE}"
	dbus get ss_basic_shunt_default_node > "${HOT_BASE_DEFAULT_FILE}"
	dbus get ss_basic_shunt_default_dialer_node > "${HOT_BASE_DEFAULT_DIALER_FILE}"
	dbus get ss_basic_shunt_default_dialer_node_identity > "${HOT_BASE_DEFAULT_DIALER_IDENTITY_FILE}"
	printf '%s\n' "${sig}" > "${HOT_APPLIED_PROXY_DOMAINS_SIG_FILE}" || return 1
	rm -f "${HOT_NEED_DNS_RELOAD_FILE}" >/dev/null 2>&1 || true
}

hot_current_rule_ts() {
	local ts="${ss_basic_shunt_rule_ts:-$(dbus get ss_basic_shunt_rule_ts)}"
	printf '%s\n' "${ts}"
}

hot_seed_exists() {
	[ -s "${HOT_BASE_FILE}" ] && [ -s "${HOT_BASE_RULE_TS_FILE}" ] && [ -s "${HOT_LAST_FILE}" ] && [ -s "${HOT_APPLIED_RULE_TS_FILE}" ] && [ -f "${HOT_BASE_RULES_B64_FILE}" ] && [ -f "${HOT_BASE_DEFAULT_FILE}" ]
}

hot_seed_matches_current() {
	[ -s "${HOT_LAST_FILE}" ] && [ -s "${HOT_APPLIED_RULE_TS_FILE}" ] || return 1
	local current_ts="$(hot_current_rule_ts)"
	local saved_ts="$(sed -n '1p' "${HOT_APPLIED_RULE_TS_FILE}" 2>/dev/null)"
	[ -n "${current_ts}" ] || current_ts="0"
	[ -n "${saved_ts}" ] || saved_ts="0"
	[ "${current_ts}" = "${saved_ts}" ]
}

hot_clear_state() {
	rm -rf "${HOT_STATE_DIR}" >/dev/null 2>&1
}

hot_mark_applied_state() {
	local src_file="$1" sig="$2"
	cp -f "${src_file}" "${HOT_LAST_FILE}" >/dev/null 2>&1
	printf '%s\n' "$(hot_current_rule_ts)" > "${HOT_APPLIED_RULE_TS_FILE}"
	printf '%s\n' "${sig}" > "${HOT_APPLIED_PROXY_DOMAINS_SIG_FILE}"
}

hot_make_stage_tag() {
	local base_tag="$1"
	local generation="$2"
	[ -n "${base_tag}" ] || return 1
	[ -n "${generation}" ] || return 1
	printf '%s__%s\n' "${base_tag}" "${generation}"
}

hot_build_stage_state() {
	local generation="$1"
	local src_file="${2:-${HOT_NEXT_FILE}}"
	local out_file="${3:-${HOT_STAGE_FILE}}"
	local tag=""
	local target_id=""
	local domain_files=""
	local ip_files=""
	local domain_rules=""
	local ip_rules=""
	local place=""

	[ -n "${generation}" ] || return 1
	[ -f "${src_file}" ] || return 1
	: > "${out_file}" || return 1
	while IFS='|' read -r tag target_id domain_files ip_files domain_rules ip_rules place
	do
		[ -n "${tag}" ] || continue
		printf '%s|%s|%s|%s|%s|%s|%s\n' \
			"$(hot_make_stage_tag "${tag}" "${generation}")" \
			"${target_id}" \
			"${domain_files}" \
			"${ip_files}" \
			"${domain_rules}" \
			"${ip_rules}" \
			"${place}" >> "${out_file}"
	done < "${src_file}"
}

hot_stage_generation() {
	local generation="$(hot_current_rule_ts)"
	[ -n "${generation}" ] || generation="$(date +%s)_$$"
	printf '%s\n' "${generation}"
}

hot_has_per_rule_ipv6() {
	if type fss_shunt_rule_ipv6_requested >/dev/null 2>&1 && fss_shunt_rule_ipv6_requested; then
		return 0
	fi
	grep -Eq '"ruleTag"[[:space:]]*:[[:space:]]*"fss_.*_(domain|ip)_v6"' \
		"${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}" 2>/dev/null
}

hot_has_dedicated_ipv6() {
	if type fss_shunt_needs_ipv6_inbound >/dev/null 2>&1 && fss_shunt_needs_ipv6_inbound; then
		return 0
	fi
	# Removing the last custom rule still requires replacing the running inbound and DNS.
	grep -q '"tag"[[:space:]]*:[[:space:]]*"tproxy-in-v6"' "${XRAY_RUNTIME_CONF:-/koolshare/ss/xray.json}" 2>/dev/null
}

hot_reload_apply() {
	local generation=""
	local prev_proxy_sig=""
	local next_proxy_sig=""

	rm -f "${HOT_NEED_DNS_RELOAD_FILE}" >/dev/null 2>&1 || true
	hot_require_ready || return 1
	if hot_has_dedicated_ipv6; then
		hot_log "当前启用了自定义IPv6出口策略（tproxy-in-v6），分流规则变更回退至安全重启以保证IPv6路由顺序。"
		return 1
	fi
	hot_log "开始生成目标规则状态。"
	hot_build_next_state || {
		hot_log "生成目标规则状态失败。"
		return 1
	}

	if ! hot_seed_exists; then
		hot_log "缺少热重载基线，无法直接应用热更新。"
		return 1
	fi
	prev_proxy_sig="$(sed -n '1p' "${HOT_APPLIED_PROXY_DOMAINS_SIG_FILE}" 2>/dev/null)"
	next_proxy_sig="$(hot_proxy_domains_sig)" || return 1
	if [ "${prev_proxy_sig}" != "${next_proxy_sig}" ]; then
		hot_log "分流代理域名签名变化或基线缺失，热更新后将联动重载 DNS。"
		hot_mark_need_dns_reload "proxy_domains_changed" || return 1
	fi
	if hot_seed_matches_current; then
		hot_log "当前规则与已记录基线一致，无需重复热重载。"
		hot_mark_applied_state "${HOT_NEXT_FILE}" "${next_proxy_sig}"
		return $?
	fi

	hot_ensure_targets_loaded || return 1

	generation="$(hot_stage_generation)"
	hot_build_stage_state "${generation}" "${HOT_NEXT_FILE}" "${HOT_STAGE_FILE}" || {
		hot_log "生成热重载临时规则失败。"
		return 1
	}
	hot_apply_staged_rules || {
		hot_log "写入新规则失败，回滚本次新增规则。"
		hot_remove_staged_rules >/dev/null 2>&1 || true
		return 1
	}
	hot_remove_runtime_rules_except "${HOT_STAGE_FILE}" || {
		hot_log "删除旧规则失败。"
		return 1
	}
	hot_mark_applied_state "${HOT_STAGE_FILE}" "${next_proxy_sig}" || return 1
	hot_log "热重载完成。"
	return 0
}

hot_reload_seed() {
	hot_require_ready || return 1
	# Per-rule IPv6 changes always restart. Seeding would clear active outbound artifacts.
	if hot_has_per_rule_ipv6; then
		return 0
	fi
	hot_build_next_state || return 1
	hot_seed_state || return 1
	hot_log "已写入当前热重载基线。"
}

hot_reload_revert() {
	hot_require_ready || return 1
	[ -s "${HOT_BASE_FILE}" ] || {
		hot_log "缺少热重载基线，无法回滚。"
		return 1
	}
	if hot_has_dedicated_ipv6 || (
		[ -f "${HOT_BASE_RULES_B64_FILE}" ] &&
		ss_basic_shunt_rules="$(cat "${HOT_BASE_RULES_B64_FILE}")" && fss_shunt_needs_ipv6_inbound
	); then
		hot_log "IPv6 分流规则需完整重启，无法通过 Xray API 回滚。"
		return 1
	fi
	if [ -f "${HOT_BASE_RULES_B64_FILE}" ]; then
		ss_basic_shunt_rules="$(cat "${HOT_BASE_RULES_B64_FILE}")"
		dbus set ss_basic_shunt_rules="${ss_basic_shunt_rules}"
	fi
	if [ -f "${HOT_BASE_DEFAULT_FILE}" ]; then
		ss_basic_shunt_default_node="$(cat "${HOT_BASE_DEFAULT_FILE}")"
		dbus set ss_basic_shunt_default_node="${ss_basic_shunt_default_node}"
	fi
	if [ -f "${HOT_BASE_DEFAULT_DIALER_FILE}" ]; then
		ss_basic_shunt_default_dialer_node="$(cat "${HOT_BASE_DEFAULT_DIALER_FILE}")"
		dbus set ss_basic_shunt_default_dialer_node="${ss_basic_shunt_default_dialer_node}"
	fi
	if [ -f "${HOT_BASE_DEFAULT_DIALER_IDENTITY_FILE}" ]; then
		ss_basic_shunt_default_dialer_node_identity="$(cat "${HOT_BASE_DEFAULT_DIALER_IDENTITY_FILE}")"
		dbus set ss_basic_shunt_default_dialer_node_identity="${ss_basic_shunt_default_dialer_node_identity}"
	fi
	if [ -f "${HOT_BASE_RULE_TS_FILE}" ]; then
		ss_basic_shunt_rule_ts="$(cat "${HOT_BASE_RULE_TS_FILE}")"
		dbus set ss_basic_shunt_rule_ts="${ss_basic_shunt_rule_ts}"
	fi
	FSS_SHUNT_RUNTIME_READY=""
	FSS_SHUNT_RUNTIME_READY_KEY=""
	hot_build_next_state || {
		hot_log "回滚时重建基线状态失败。"
		return 1
	}
	hot_remove_all_managed_rules || {
		hot_log "回滚时删除旧规则失败。"
		return 1
	}
	hot_apply_all_rules || {
		hot_log "回滚时写入基线规则失败。"
		return 1
	}
	cp -f "${HOT_NEXT_FILE}" "${HOT_LAST_FILE}" >/dev/null 2>&1 || return 1
	cp -f "${HOT_BASE_RULE_TS_FILE}" "${HOT_APPLIED_RULE_TS_FILE}" >/dev/null 2>&1 || true
	hot_log "已回滚到热重载基线。"
	return 0
}

hot_ensure_single_target_loaded() {
	local target_id="$1"
	local missing_ids_file="${HOT_STATE_DIR}/single_missing.$$"
	local outbound_file="" missing_ids=""

	[ -n "${target_id}" ] || return 1
	missing_ids="$(hot_collect_missing_chain_nodes "${target_id}")" || {
		hot_log "备用节点 ${target_id} 的前置链路无法确认，回退重建出站。"
		return 1
	}
	[ -n "${missing_ids}" ] || return 0
	# This path injects one outbound. Rebuild if dialers or custom extras
	# must be installed with it.
	[ "${missing_ids}" = "${target_id}" ] || return 1
	fss_node_has_custom_multi_outbounds "${target_id}" && return 1
	hot_ensure_state_dir || return 1
	printf '%s\n' "${target_id}" > "${missing_ids_file}" || return 1
	if ! fss_shunt_try_prepare_webtest_outbounds "${missing_ids_file}"; then
		rm -f "${missing_ids_file}" >/dev/null 2>&1 || true
		return 1
	fi
	rm -f "${missing_ids_file}" >/dev/null 2>&1 || true

	outbound_file="${FSS_SHUNT_RUNTIME_OUTBOUND_DIR}/${target_id}_outbounds.json"
	[ -s "${outbound_file}" ] || return 1
	if hot_node_needs_helper "${target_id}"; then
		return 1
	fi
	hot_bypass_new_outbound_server "${outbound_file}" || return 1
	if ! hot_add_outbound_from_file "${target_id}" "${outbound_file}"; then
		return 1
	fi
	hot_append_outbound_to_runtime_conf "${outbound_file}" || {
		hot_remove_outbound "proxy${target_id}" >/dev/null 2>&1 || true
		return 1
	}
	return 0
}

hot_routes_match_runtime() {
	local config="$1" live="$2"
	run "${XAPI_TOOL_BIN}" routing-list-rule --server "${XRAY_API_SERVER}" > "${live}" || return 1
	run jq -e --slurpfile live "${live}" '
		(.routing.rules | map({rule_tag: (.ruleTag // ""), tag: (.outboundTag // "")})) == $live[0].rules
	' "${config}" >/dev/null
}

hot_replace_default_routes() {
	# 在子 shell 中管理私有事务目录；配置备份含节点凭据。
	(
		umask 077
		target="$1"
		default_tag="${2:-$1}"
		work="$(fss_mktemp_dir "${XRAY_RUNTIME_CONF##*/}.switch" "$(dirname "${XRAY_RUNTIME_CONF}")")" || exit 1
		trap 'rm -rf "${work}"' EXIT
		trap 'exit 1' INT TERM
		cp -p "${XRAY_RUNTIME_CONF}" "${work}/previous.json" || exit 1
		# API 只暴露标签和出站。顺序或内容与磁盘不符时，交由重载重新生成。
		hot_routes_match_runtime "${work}/previous.json" "${work}/live.json" || exit 1
		run jq -e --arg target "${target}" --arg fallback "${default_tag}" '
			def tagged($name): (.ruleTag // "") | test("^fss_" + $name + "(_s_[0-9_]+)?$");
			.routing.rules as $rules
			| select(any(.outbounds[]; .tag == $target) and any(.outbounds[]; .tag == $fallback))
			| ($rules | map(select(tagged("in_socks")))) as $socks
			| ($rules | map(select(tagged("in_dns_udp")))) as $dns
			| ($rules | map(select(tagged("status_probe")))) as $probe
			| ($rules | map(select(tagged("default")))) as $default
			| select(($socks | length) == 1 and $socks[0].inboundTag == ["socks-in"] and ($default | length) == 1)
			| select(([.inbounds[]?.tag | strings | select(startswith("dns_udp_"))] | sort)
			         == ([$dns[].inboundTag[]] | sort))
			| ($socks + $dns + $probe + $default) as $changed
			| ($rules - $changed) as $other
			| ($other | map(select(.inboundTag == ["api-in"]))) as $api
			| .routing.rules = ($api + (($socks + $dns + $probe) | map(.outboundTag = $target))
			                    + ($other - $api) + ($default | map(.outboundTag = $fallback)))
		' "${work}/previous.json" > "${work}/next.json" || exit 1

		assets="$(fss_shunt_xray_asset_dir 2>/dev/null)" || assets=""
		apply_routes() {
			set -- "${XRAY_BIN}" api adrules --server="${XRAY_API_SERVER}" "${XRAY_RUNTIME_CONF}"
			[ -z "${assets}" ] || set -- env "xray.location.asset=${assets}" "$@"
			run "$@" && hot_routes_match_runtime "${XRAY_RUNTIME_CONF}" "${work}/live.json"
		}
		# 同一文件系统内先原子写盘。直到运行态回读成功，都保留整表回滚入口。
		rollback_routes() {
			trap '' INT TERM
			if [ ! -f "${work}/next.json" ]; then
				if ! mv -f "${work}/previous.json" "${XRAY_RUNTIME_CONF}"; then
					hot_log "恢复磁盘配置失败，备份保留在 ${work}/previous.json。"
					return 1
				fi
				if ! apply_routes; then
					hot_log "无法确认 Xray 已恢复旧路由表，交由代理重载恢复。"
				fi
			fi
			rm -rf "${work}"
		}
		trap 'rollback_routes' EXIT
		mv -f "${work}/next.json" "${XRAY_RUNTIME_CONF}" || exit 1
		apply_routes || exit 1
		trap 'rm -rf "${work}"' EXIT
	)
}

hot_switch_default_node() {
	local target_node_id="$1" default_spec="" default_tag=""
	local switch_targets="${HOT_STATE_DIR}/switch_targets.$$"
	case "${target_node_id}" in ''|*[!0-9]*) return 1 ;; esac
	hot_ensure_state_dir || return 1
	rm -f "${HOT_NEED_DNS_RELOAD_FILE}" || return 1
	hot_require_ready || return 1
	if hot_has_per_rule_ipv6; then
		hot_log "按规则配置了 IPv6 出站，节点切换需完整重启以保留分流和 DNS 策略。"
		return 1
	fi
	if hot_node_needs_helper "${target_node_id}"; then
		hot_log "目标节点依赖外部 helper，回退重载。"
		return 1
	fi
	default_spec="$(fss_shunt_get_effective_default_spec "${target_node_id}")" || return 1
	case "${default_spec}" in
	"${target_node_id}")
		hot_ensure_single_target_loaded "${target_node_id}" || return 1
		;;
	"${target_node_id}":*)
		# Internal routes use the node itself. The fallback uses its branch dialer.
		printf '|%s|||||\n' "${target_node_id}" "${default_spec}" > "${switch_targets}" || return 1
		if ! hot_ensure_targets_loaded "${switch_targets}"; then
			rm -f "${switch_targets}"
			return 1
		fi
		rm -f "${switch_targets}"
		;;
	*) return 1 ;;
	esac
	default_tag="$(fss_shunt_target_outbound_tag "${default_spec}")" || return 1
	if ! hot_replace_default_routes "proxy${target_node_id}" "${default_tag}"; then
		hot_log "整表切换或配置持久化失败，回退重载。"
		return 1
	fi
	[ "${2:-}" != "stage" ] || return 0
	if [ -f "${HOT_NEED_DNS_RELOAD_FILE}" ]; then
		sh /koolshare/ss/ssconfig.sh reload_dns_process 9>&- || return 1
		rm -f "${HOT_NEED_DNS_RELOAD_FILE}" || return 1
	fi
	fss_shunt_store_default_node "${target_node_id}" || return 1
	dbus set ss_basic_shunt_rule_ts="$(date +%s)_$$" || return 1
	hot_log "兜底出站已切换至 ${default_tag}，健康探测与 DNS 中继使用 proxy${target_node_id}。"
}

exec 9>>"${HOT_LOCK_FILE}" || exit 1
if ! flock -n 9; then
	hot_log "已有热重载任务在执行或无法获取锁。"
	exit 1
fi
trap 'rm -f "${HOT_NEXT_FILE}" "${HOT_STAGE_FILE}"; flock -u 9' EXIT
trap 'exit 1' INT TERM

case "$1" in
apply|"")
	hot_reload_apply
	;;
seed)
	hot_reload_seed
	;;
revert)
	hot_reload_revert
	;;
stage_default_node)
	hot_switch_default_node "$2" stage
	;;
switch_default_node)
	hot_switch_default_node "$2"
	;;
clear)
	hot_clear_state
	hot_log "已清理热重载状态。"
	;;
*)
	echo "Usage: $0 [apply|seed|revert|switch_default_node <node_id>|clear]"
	exit 1
	;;
esac
