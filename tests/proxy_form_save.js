// Run the management page's refresh, node selection and save entry points with in-memory DBus and form controls.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const page = fs.readFileSync('fancyss/webs/Module_shadowsocks.asp', 'utf8');
const menu = fs.readFileSync('fancyss/res/ss-menu.js', 'utf8');
const globals = {
    ss_basic_proxy_ipv6: '1', ss_basic_proxy_ipv6_outbound: 'node',
    ss_basic_proxy_ipv6_node: '27', ss_basic_proxy_ipv6_priority: 'fallback',
    ss_basic_block_webrtc: '1', ss_basic_block_webrtc_action: 'proxy',
    ss_basic_block_webrtc_node: '27', ss_basic_block_webrtc_ports: 'all',
    ss_basic_block_webrtc_ipv6: '0',
};
const checkboxes = new Set(['ss_basic_enable', 'ss_basic_proxy_ipv6', 'ss_basic_block_webrtc', 'ss_basic_block_webrtc_ipv6']);

function exercise(schema) {
    const fields = {};
    for (const id of [...Object.keys(globals), 'ss_basic_mode', 'ssconf_basic_node', 'ss_basic_name',
        'ss_basic_password', 'ss_basic_port', 'ss_basic_server', 'ss_basic_method', 'ss_basic_ss_obfs',
        'ss_basic_ss_obfs_host', 'ss_basic_xray_json', 'ss_basic_v2ray_json', 'ss_basic_tuic_json',
        'ss_basic_naive_pass', 'ss_basic_anytls_pass', 'ss_basic_enable', 'ss_basic_exclude', 'ss_basic_include', 'ss_failover_s4_3', 'ss_dnsmasq',
        'ss_wan_white_ip', 'ss_wan_white_domain', 'ss_wan_black_ip', 'ss_wan_black_domain',
        'ss_online_links', 'ss_basic_custom']) {
        fields[id] = {value: '', checked: false, getAttribute: () => checkboxes.has(id) ? 'checkbox' : null,
            appendChild() {}};
    }
    // Like an HTML select, assigning a value before its option exists clears the selection.
    for (const key of ['ss_basic_proxy_ipv6_node', 'ss_basic_block_webrtc_node', 'ss_basic_dialer_proxy']) {
        let options = new Set(['']);
        let value = '';
        fields[key] = {
            getAttribute: () => null,
            set innerHTML(_) { options.clear(); value = ''; },
            appendChild(option) { options.add(option.value); },
            set value(next) { value = options.has(next) ? next : ''; },
            get value() { return value; },
        };
    }
    const store = {...globals, ss_basic_enable: '1', ss_basic_mode: '7', ssconf_basic_node: '1',
        ssconf_basic_name_1: 'first', ssconf_basic_name_2: 'second'};
    const nodes = {'1': {name: 'first', type: '0'}, '2': {name: 'second', type: '0', block_webrtc_action: 'reject'}};
    let submitted;
    const ctx = vm.createContext({
        alert: () => {}, E: id => fields[id], document: {createElement: () => ({})},
        $: {ajax: options => options.success({result: [{...store}]}), extend: Object.assign},
        db_fss: {fss_data_schema: String(schema), fss_node_current: '1'}, confs: nodes, ss_nodes: ['1', '2', '27'],
        get_shunt_supported_target_nodes: () => ['1', '2', '27'].map(id => ({id, label: id})),
        refresh_fss_bundle: done => done(), resolve_node_id: id => id, get_saved_current_node_id: () => '1',
        refresh_options: () => { fields.ssconf_basic_node.value = '1'; },
        mainPanelNodeId: '', node_form_defaults: {}, current_mode_is_shunt: () => true,
        is_shunt_supported_node: id => !!nodes[id], get_shunt_default_node_id: () => '1',
        get_shunt_runtime_node_id: () => '1', get_node_identity: id => id,
        shuntRulesState: [], shuntCustomPresetsState: [], SHUNT_CUSTOM_PRESETS_FIELD_MAX: 8192,
        collect_smartdns_dns_groups_for_save: () => true, check_shunt_rule_limits: () => true,
        encode_shunt_custom_presets_payload: () => '', base64_encode_utf8: s => s,
        Base64: {encode: s => s, decode: s => s}, pattern: /\s/g,
        do_js_beautify: s => s, decode_legacy_anytls_pass_if_needed: s => s,
        resolve_config_submit_action: () => 'start', push_data: (script, action, data) => { submitted = data; },
        get_node_persistent_mode: () => '2', build_schema2_upsert_fields: () => ({}),
    });
    // Other panels, service dispatch and node-profile serialization are outside this form test.
    for (const stub of `sync_pkg_runtime_meta normalize_latency_val normalize_smartdns_mode_value
        init_smartdns_dns_ui generate_node_info sync_shunt_state_from_dbus refresh_html
        is_latency_feature_enabled init_subscription_manager_entry refresh_shunt_ui check_reference_notice
        toggle_func setTimeout version_show message_show need_auto_migrate_nodes refresh_basic_method_width
        refresh_basic_input_width sync_shunt_fallback_with_current_node is_shunt_direct_target
        set_ss_status_waiting acl_current_node_supports_udp should_touch_shunt_rule_ts
        strip_legacy_node_fields is_ws_available showhide`.split(/\s+/)) {
        ctx[stub] = () => {};
    }
    const functions = `get_dbus_data conf2obj init_global_form_options ssconf_node2obj ss_node_sel fill_main_panel_node rollback_shunt_node_selection
        get_node_dialer_raw_meta refresh_dialer_proxy_select validate_chain_dialer_selection
        is_node_type_chain_supported is_node_id_chain_supported apply_dialer_proxy_to_node_bag
        get_node_storage_schema is_node_runtime_field is_node_bool_field sync_ipv6_proxy_ui
        refresh_ipv6_node_options refresh_webrtc_node_options save compfilter get_compare_store
        get_node_type should_save_main_panel_node sync_shunt_current_node_selection`.split(/\s+/);
    ctx.$.inArray = (item, array) => array.indexOf(item);
    for (const match of page.matchAll(/^var NODE_(?:BOOL_FIELDS|RUNTIME_FIELDS|FIELD_REWRITE_LIST) = .*;$/gm)) {
        vm.runInContext(match[0], ctx);
    }
    for (const source of [page, menu]) {
        for (const match of source.matchAll(/^function (\w+)\([^\n]*\)\s*\{[^]*?^\}/gm)) {
            if (functions.includes(match[1])) vm.runInContext(match[0], ctx);
        }
    }
    ctx.verifyFields = () => {
        ctx.sync_ipv6_proxy_ui();
        ctx.refresh_webrtc_node_options();
    };
    function saveAndCheck(expectedChanges, currentNode) {
        submitted = undefined;
        ctx.save();
        assert.ok(submitted, 'save must submit a request');
        const settings = Object.fromEntries(Object.entries(submitted).filter(([key]) => key in globals));
        assert.deepEqual(settings, expectedChanges);
        if (currentNode) assert.equal(submitted[schema === 2 ? 'fss_node_current' : 'ssconf_basic_node'], currentNode);
        for (const [key, saved] of Object.entries(globals)) {
            const displayed = checkboxes.has(key) ? (fields[key].checked ? '1' : '0') : fields[key].value;
            assert.equal(displayed, expectedChanges[key] ?? saved, key);
        }
    }
    ctx.get_dbus_data();
    assert.equal(fields.ss_basic_name.value, 'first');
    saveAndCheck({});

    fields.ssconf_basic_node.value = '2';
    ctx.ss_node_sel();
    assert.equal(fields.ss_basic_name.value, 'second');
    saveAndCheck({}, '2');

    // Pending edits, including the empty WebRTC "follow current node" value, survive a further switch.
    fields.ss_basic_block_webrtc_node.value = '';
    fields.ss_basic_proxy_ipv6_node.value = '2';
    fields.ssconf_basic_node.value = '1';
    ctx.ss_node_sel();
    saveAndCheck({ss_basic_proxy_ipv6_node: '2', ss_basic_block_webrtc_node: ''});

    if (schema === 2) {
        nodes['1']._dialer_proxy_unresolved = '1';
        nodes['1']._dialer_proxy_name = 'Deleted relay';
        nodes['2']._dialer_proxy = '1';
        ctx.get_dbus_data();
        assert.equal(fields.ss_basic_dialer_proxy.value, '__unresolved__');
        submitted = undefined;
        assert.equal(ctx.save(), false);
        assert.equal(submitted, undefined);
        fields.ssconf_basic_node.value = '2';
        ctx.ss_node_sel();
        assert.equal(fields.ss_basic_dialer_proxy.value, '1');
        ctx.rollback_shunt_node_selection('1');
        assert.equal(fields.ss_basic_dialer_proxy.value, '__unresolved__');
        ctx.ss_node_sel();
        fields.ss_basic_dialer_proxy.value = '';
        saveAndCheck({});
    }

    // An unresolved stored IPv6 dialer only prevents saving while IPv6 is enabled.
    fields.ss_basic_mode.value = '7';
    ctx.normalize_shunt_rule = rule => rule;
    ctx.validate_shunt_branch_dialer = (target, dialer) => ({ok: dialer !== 'UNRESOLVED'});
    ctx.shuntRulesState = [{enabled: '1', target_node_id: '1', ipv6_mode: 'node',
        ipv6_node_id: '27', ipv6_dialer_node_id: 'UNRESOLVED'}];
    submitted = undefined;
    fields.ss_basic_proxy_ipv6.checked = true;
    assert.equal(ctx.save(), false);
    assert.equal(submitted, undefined);
    fields.ss_basic_proxy_ipv6.checked = false;
    ctx.save();
    assert.ok(submitted, 'disabled IPv6 branch must allow saving IPv4 settings');
    assert.equal(ctx.shuntRulesState[0].ipv6_dialer_node_id, 'UNRESOLVED');

    for (const key of Object.keys(globals)) delete store[key];
    ctx.get_dbus_data();
    assert.equal(fields.ss_basic_proxy_ipv6_outbound.value, 'follow');
    assert.equal(fields.ss_basic_proxy_ipv6_priority.value, 'override');
    assert.equal(fields.ss_basic_proxy_ipv6_node.value, '');
    assert.equal(fields.ss_basic_block_webrtc_action.value, 'reject');
    assert.equal(fields.ss_basic_block_webrtc_node.value, '');
    assert.equal(fields.ss_basic_block_webrtc_ports.value, 'common');
    assert.equal(fields.ss_basic_block_webrtc_ipv6.checked, true);
}

exercise(1);
exercise(2);

function exerciseRuleIPv6() {
    const fields = {
        shunt_rule_source: 'netflix', shunt_rule_target: '22',
        shunt_rule_ipv6_mode: 'inherit', shunt_rule_ipv6_node: '',
    };
    const identities = {'22': 'netflix-node', '27': 'reused-id', '29': 'ipv6-node'};
    const ctx = vm.createContext({
        $: Object.assign(selector => ({val: () => fields[selector.slice(1)]}), {extend: Object.assign}),
        resolve_node_id: id => identities[id] ? id : '',
        resolve_node_id_by_identity: identity => Object.keys(identities).find(id => identities[id] === identity) || '',
        get_node_identity: id => identities[id] || '',
        is_shunt_supported_node: id => !!identities[id],
        is_shunt_direct_target: id => id === 'DIRECT',
        is_shunt_reject_target: id => id === 'REJECT',
        get_shunt_editor_selected_action: () => 'proxy',
        shuntPresetMap: {netflix: {label: 'Netflix'}},
        shuntRulesState: [],
        layer: {close() {}},
        render_shunt_rule_list() {},
        setTimeout() {},
        show_shunt_rule_restart_notice() {},
        SHUNT_MAX_RULES: 16,
        SHUNT_MAX_TARGETS: 2,
        alert() {},
    });
    const functions = ['normalize_shunt_rule', 'save_shunt_rule_editor_state', 'check_shunt_rule_limits'];
    for (const match of page.matchAll(/^function (\w+)\([^\n]*\)\s*\{[^]*?^\}/gm)) {
        if (functions.includes(match[1])) vm.runInContext(match[0], ctx);
    }
    const old = {id: 'netflix', target_node_id: '22'};
    assert.equal(ctx.normalize_shunt_rule(old, 1).ipv6_mode, 'inherit');
    assert.equal(ctx.normalize_shunt_rule({...old, ipv6_mode: 'node',
        ipv6_node_id: '27', ipv6_node_identity: 'ipv6-node'}, 1).ipv6_node_id, '29');
    fields.shunt_rule_ipv6_mode = 'node';
    assert.equal(ctx.save_shunt_rule_editor_state(old, '[]', 1), false);
    fields.shunt_rule_ipv6_node = '29';
    assert.equal(ctx.save_shunt_rule_editor_state(old, '[]', 1), true);
    assert.equal(ctx.shuntRulesState[0].target_node_id, '22');
    assert.equal(ctx.shuntRulesState[0].ipv6_node_id, '29');
    assert.equal(ctx.shuntRulesState[0].ipv6_node_identity, 'ipv6-node');
    assert.equal(ctx.check_shunt_rule_limits([...ctx.shuntRulesState, {target_node_id: '27'}]), false);
    fields.shunt_rule_ipv6_mode = 'reject';
    assert.equal(ctx.save_shunt_rule_editor_state(old, '[]', 1), true);
    assert.equal(ctx.shuntRulesState[0].ipv6_mode, 'reject');
    assert.equal(ctx.shuntRulesState[0].ipv6_node_id, '');
    assert.equal(ctx.shuntRulesState[0].target_node_id, '22');

    // Verify modal HTML placement: custom preset manager must not reference rule `editing`,
    // and shunt rule editor must render the IPv6 mode + node selectors.
    const opened = [];
    const editorCtx = vm.createContext({
        $: Object.assign(selector => ({width: () => 1024}), {extend: Object.assign}),
        window: {},
        shuntCustomPresetLayerIndex: null,
        shuntRuleEditorLayerIndex: null,
        confs: {'22': {name: 'N22'}, '27': {name: 'N27'}, '29': {name: 'N29'}},
        shuntRulesState: [{id: 'r1', enabled: '1', source: 'builtin', preset: 'netflix',
            target_node_id: '22', ipv6_mode: 'node', ipv6_node_id: '29', ipv6_node_identity: 'ipv6-node'}],
        resolve_node_id: id => identities[id] ? id : '',
        resolve_node_id_by_identity: identity => Object.keys(identities).find(id => identities[id] === identity) || '',
        get_node_identity: id => identities[id] || '',
        is_shunt_supported_node: id => id === '22' || id === '29',
        is_shunt_direct_target: id => id === 'DIRECT',
        is_shunt_reject_target: id => id === 'REJECT',
        get_default_shunt_source_value: () => 'netflix',
        get_shunt_action_from_target: () => 'proxy',
        get_shunt_preset_policy: () => 'proxy',
        get_shunt_rule_meta: () => ({label: 'Netflix', kindLabel: '内置', countText: '1', isCustom: false}),
        get_shunt_rule_detail_text: () => 'detail',
        get_shunt_target_node_label: id => 'Node-' + id,
        render_shunt_custom_preset_select: () => '<select id="shunt_custom_select"></select>',
        render_shunt_source_select: () => '<select id="shunt_rule_source"></select>',
        render_shunt_action_selector: () => '<select id="shunt_rule_action"></select>',
        render_shunt_target_select: (val, _opt, id) => `<select id="${id}" data-val="${val}"></select>`,
        render_shunt_rule_editor_preview: () => '',
        render_shunt_latency_chip: () => '',
        render_shunt_usage_chip: () => '',
        render_shunt_flow_link: () => '',
        render_shunt_metric_chip: (label, val) => `[${label}:${val}]`,
        htmlEscape: s => String(s || ''),
        close_shunt_hint() {},
        close_shunt_rule_editor() {},
        layer: {open: opts => opened.push(opts), close() {}},
    });
    const modalFns = ['normalize_shunt_rule', 'open_shunt_custom_presets_manager',
        'open_shunt_rule_editor', 'render_shunt_rule_card'];
    for (const match of page.matchAll(/^function (\w+)\([^\n]*\)\s*\{[^]*?^\}/gm)) {
        if (modalFns.includes(match[1])) vm.runInContext(match[0], editorCtx);
    }
    editorCtx.open_shunt_custom_presets_manager();
    assert.equal(opened.length, 1);
    assert.ok(!opened[0].content.includes('shunt_rule_ipv6_mode'), 'custom preset modal must not include rule IPv6 controls');
    editorCtx.open_shunt_rule_editor('r1');
    assert.equal(opened.length, 2);
    assert.ok(opened[1].content.includes('id="shunt_rule_ipv6_mode"'));
    assert.ok(opened[1].content.includes('id="shunt_rule_ipv6_node_row"'));
    assert.ok(opened[1].content.includes('id="shunt_rule_ipv6_node" data-val="29"'));
    const unsupportedCard = editorCtx.render_shunt_rule_card({
        id: 'r2', enabled: '1', source: 'builtin', preset: 'netflix',
        target_node_id: '22', ipv6_mode: 'node', ipv6_node_id: '27',
    }, 1);
    assert.ok(unsupportedCard.includes('[IPv6:节点不可用，拦截]'));
}

exerciseRuleIPv6();
