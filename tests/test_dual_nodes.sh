#!/usr/bin/env bash

set -euo pipefail

# shellcheck source=tests/test_helper.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

# shellcheck source=../vpsbox.sh
source "$REPO_DIR/vpsbox.sh"

# 双节点夹具只验证配置与事务，不访问软件源安装宿主机依赖。
node_dependencies_available() { return 0; }
missing_node_commands() { printf '\n'; }

mkdir -p "$TEST_TMP/bin"
cat > "$TEST_TMP/bin/sing-box" <<'EOF'
#!/bin/sh
validate_config() {
    jq -e '
        (.inbounds | type == "array" and length > 0) and
        (all(.inbounds[];
            if .type == "shadowsocks" then
                (.listen_port | type == "number") and
                (.method == "2022-blake3-aes-128-gcm") and
                (.password | type == "string" and length > 0)
            elif .type == "vless" then
                (.listen_port | type == "number") and
                (.users | type == "array" and length > 0) and
                (.tls.enabled == true) and
                (.tls.reality.enabled == true) and
                (.tls.reality.handshake.server_port == 443)
            else
                false
            end
        )) and
        (.outbounds | type == "array" and length == 1) and
        (.outbounds[0].type == "direct") and
        (.outbounds[0].tag | type == "string" and startswith("direct-"))
    ' "$1" >/dev/null
}

case "${1:-}" in
    version) printf 'sing-box version 1.13.14\n' ;;
    check)
        case "${2:-}" in
            -c)
                [ -f "${3:-}" ] && validate_config "$3"
                ;;
            -C)
                found=0
                for file in "${3:-}"/*.json; do
                    [ -f "$file" ] || continue
                    found=1
                    validate_config "$file" || exit 1
                done
                [ "$found" -eq 1 ]
                ;;
            *) exit 2 ;;
        esac
        ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$TEST_TMP/bin/sing-box"
PATH="$TEST_TMP/bin:$PATH"
export PATH

node_permission_semantics_available() {
    local probe="$TEST_TMP/node-permission-capability" file
    local owner group dir_mode file_mode supported=0

    file="$probe/file"
    mkdir -p "$probe" || return 1
    : > "$file" || { rm -rf "$probe"; return 1; }
    if command chown 0:0 "$probe" "$file" 2>/dev/null &&
        command chmod 700 "$probe" &&
        command chmod 600 "$file"; then
        owner="$(stat -c '%u' "$file" 2>/dev/null || true)"
        group="$(stat -c '%g' "$file" 2>/dev/null || true)"
        dir_mode="$(stat -c '%a' "$probe" 2>/dev/null || true)"
        file_mode="$(stat -c '%a' "$file" 2>/dev/null || true)"
        if [ "$owner" = 0 ] && [ "$group" = 0 ] &&
            [ "$dir_mode" = 700 ] && [ "$file_mode" = 600 ]; then
            supported=1
        fi
    fi
    rm -rf "$probe" || return 1
    [ "$supported" -eq 1 ]
}

DUAL_NODES_REAL_PERMISSIONS=0
if node_permission_semantics_available; then
    DUAL_NODES_REAL_PERMISSIONS=1
else
    # 不支持 root 属主/Unix 模式的宿主仍运行配置与事务测试；严格验收会因权限专项 SKIP 而失败。
    chown() { return 0; }
    node_file_is_secure() {
        [ -f "$1" ] && [ ! -L "$1" ]
    }
    node_cleanup_source_file_is_safe() {
        [ -f "$1" ] && [ ! -L "$1" ]
    }
    node_uri_file_is_safe() {
        [ -f "$1" ] && [ ! -L "$1" ] &&
            [ "$(stat -c '%a' "$1" 2>/dev/null)" = "600" ]
    }
    node_dir_is_secure() {
        [ -d "$1" ] && [ ! -L "$1" ]
    }
    node_backup_file_is_safe() {
        [ -f "$1" ] && [ ! -L "$1" ]
    }
fi

cleanup() {
    rm -rf -- "$TEST_TMP"
}
trap cleanup EXIT

# 服务接管检查不得读取 WSL 宿主的活动服务或本地 unit。需要运行态的用例单独覆盖。
mock_singbox_update_service_files "$TEST_TMP/default-units"
service_manager_is_active() { return 1; }

set_node_paths() {
    CONFIG_DIR="$1"
    URI_FILE="$CONFIG_DIR/vpsbox-uri.txt"
    NODE_CONFIG_DIR="$CONFIG_DIR/vpsbox.d"
    SS_CONFIG_PATH="$NODE_CONFIG_DIR/10-ss.json"
    VLESS_CONFIG_PATH="$NODE_CONFIG_DIR/20-vless-reality.json"
    SS_STATE_FILE="$CONFIG_DIR/vpsbox-ss.env"
    VLESS_STATE_FILE="$CONFIG_DIR/vpsbox-vless.env"
    SS_URI_FILE="$CONFIG_DIR/vpsbox-ss-uri.txt"
    VLESS_URI_FILE="$CONFIG_DIR/vpsbox-vless-uri.txt"
    VPSBOX_STATE_DIR="$CONFIG_DIR/vpsbox-state"
    # shellcheck disable=SC2034 # 一键检测只读取本用例的系统改动记录。
    CHANGE_MANIFEST="$VPSBOX_STATE_DIR/changes.env"
    NODE_TRANSACTION_DIR="$VPSBOX_STATE_DIR/node-transaction"
    NODE_TRANSACTION_BACKUP="$NODE_TRANSACTION_DIR/backup"
    # shellcheck disable=SC2034 # 被被测的节点事务函数动态读取。
    NODE_TRANSACTION_STAGE="$NODE_TRANSACTION_DIR/stage"
    ACTIVE_NODE_BACKUP=""
}

write_ss_state_fixture() {
    local file="$1" port="${2:-20001}" config_id="${3:-111111111111111111111111}"
    cat > "$file" <<EOF
PROTOCOL=shadowsocks
CONFIG_ID=$config_id
DOMAIN=ss.example.com
NAME=ss-node
PORT=$port
PASSWORD=QUFBQUFBQUFBQUFBQUFBQQ==
METHOD=$SS_METHOD
EOF
    chmod 600 "$file"
}

write_vless_state_fixture() {
    local file="$1" port="${2:-20002}" config_id="${3:-222222222222222222222222}"
    cat > "$file" <<EOF
PROTOCOL=vless-reality
CONFIG_ID=$config_id
DOMAIN=vless.example.com
NAME=vless-node
PORT=$port
UUID=11111111-2222-4333-8444-555555555555
FLOW=xtls-rprx-vision
REALITY_SERVER_NAME=addons.mozilla.org
REALITY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
REALITY_PUBLIC_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
REALITY_SHORT_ID=0123456789abcdef
FINGERPRINT=chrome
EOF
    chmod 600 "$file"
}

write_ss_config_fixture() {
    local file="$1" port="${2:-20001}" config_id="${3:-111111111111111111111111}"
    cat > "$file" <<EOF
{
  "inbounds": [{
    "type": "shadowsocks",
    "tag": "vpsbox-${config_id}-ss-in",
    "listen": "0.0.0.0",
    "listen_port": $port,
    "method": "$SS_METHOD",
    "password": "QUFBQUFBQUFBQUFBQUFBQQ=="
  }],
  "outbounds": [{"type": "direct", "tag": "direct-${config_id}-ss"}]
}
EOF
    chmod 600 "$file"
}

write_vless_config_fixture() {
    local file="$1" port="${2:-20002}" config_id="${3:-222222222222222222222222}"
    cat > "$file" <<EOF
{
  "inbounds": [{
    "type": "vless",
    "tag": "vpsbox-${config_id}-vless-reality-in",
    "listen": "0.0.0.0",
    "listen_port": $port,
    "users": [{
      "name": "vpsbox",
      "uuid": "11111111-2222-4333-8444-555555555555",
      "flow": "xtls-rprx-vision"
    }],
    "tls": {
      "enabled": true,
      "server_name": "addons.mozilla.org",
      "reality": {
        "enabled": true,
        "handshake": {"server": "addons.mozilla.org", "server_port": 443},
        "private_key": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "short_id": ["0123456789abcdef"]
      }
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct-${config_id}-vless"}]
}
EOF
    chmod 600 "$file"
}

test_fake_singbox_rejects_invalid_config_schema() {
    local config="$TEST_TMP/invalid-singbox-schema.json"

    cat > "$config" <<'EOF'
{
  "log": { "level": "info" },
  "inbounds": [
    {
      "type": "shadowsocks",
      "listen_port": 20001,
      "method": "2022-blake3-aes-128-gcm",
      "password": "QUFBQUFBQUFBQUFBQUFBQQ=="
    }
  ],
  "outbounds": [ { "type": "invalid", "tag": "direct-test" } ]
}
EOF
    if sing-box check -c "$config" >/dev/null 2>&1; then
        fail "测试用 sing-box 不得无条件接受无效 outbound 类型"
    fi
}

test_service_actions_validate_config_before_mutation() {
    local mode protocol validity

    for mode in restart rebuild light; do
        for protocol in ss vless; do
            for validity in invalid valid; do
                (
                    local action=start_service_action running=1 enabled=0
                    local target log output expected
                    set_node_paths "$TEST_TMP/service-check-$mode-$protocol-$validity"
                    mock_singbox_update_service_files "$CONFIG_DIR/units"
                    mkdir -p "$NODE_CONFIG_DIR"
                    chmod 700 "$CONFIG_DIR" "$NODE_CONFIG_DIR"
                    write_ss_config_fixture "$SS_CONFIG_PATH"
                    write_ss_state_fixture "$SS_STATE_FILE"
                    write_vless_config_fixture "$VLESS_CONFIG_PATH"
                    write_vless_state_fixture "$VLESS_STATE_FILE"
                    target="$(node_config_path "$protocol")"
                    if [ "$validity" = invalid ]; then
                        jq '.outbounds[0].type = "invalid"' "$target" > "$CONFIG_DIR/changed.json"
                    else
                        # 合法的自定义监听地址可以偏离模板，不能被新增校验误拒。
                        jq '.inbounds[0].listen = "127.0.0.1"' "$target" > "$CONFIG_DIR/changed.json"
                    fi
                    cat "$CONFIG_DIR/changed.json" > "$target"
                    require_valid_node_state_if_present || fail "夹具必须通过核心完整性检查"
                    if [ "$validity" = invalid ]; then
                        if check_node_config_set >/dev/null 2>&1; then
                            fail "无效夹具必须被完整配置检查拒绝"
                        fi
                    else
                        check_node_config_set || fail "合法自定义配置必须通过完整检查"
                    fi

                    log="$CONFIG_DIR/calls"
                    output="$CONFIG_DIR/output"
                    : > "$log"
                    [ "$mode" != restart ] || action=restart_service_action
                    [ "$mode" != light ] || running=0
                    repair_node_uri_cache_best_effort() { return 0; }
                    install_singbox_if_missing() { printf 'install\n' >> "$log"; }
                    sing-box() {
                        printf '%s\n' "$*" >> "$log"
                        command sing-box "$@"
                    }
                    service_is_running() { [ "$running" = 1 ]; }
                    service_manager_is_active() { [ "$running" = 1 ]; }
                    verify_current_node_runtime() { [ "$running" = 1 ]; }
                    singbox_service_definition_is_current() { [ "$mode" = light ]; }
                    singbox_config_pids() { if [ "$running" = 1 ]; then printf '12345\n'; fi; }
                    service_is_enabled() { [ "$enabled" = 1 ]; }
                    service_enable() { printf 'enable\n' >> "$log"; enabled=1; }
                    setup_service() { printf 'setup\n' >> "$log"; enabled=1; }
                    service_stop() { printf 'stop\n' >> "$log"; running=0; }
                    stop_singbox_config_processes() { printf 'stop-managed\n' >> "$log"; running=0; }
                    service_start() { printf 'start\n' >> "$log"; running=1; }

                    expected="$(printf 'install\ncheck -C %s' "$NODE_CONFIG_DIR")"
                    if [ "$validity" = invalid ]; then
                        if "$action" > "$output" 2>&1; then
                            fail "$mode/$protocol 必须拒绝无效配置"
                        fi
                        assert_eq "$expected" "$(cat "$log")" \
                            "校验失败不得修改服务定义、自启或启停服务"
                        assert_eq 0 "$enabled" "校验失败必须保留自启状态"
                        if [ "$mode" = light ]; then
                            assert_eq 0 "$running" "校验失败不得启动已停止的服务"
                        else
                            assert_eq 1 "$running" "校验失败必须保留旧服务运行"
                        fi
                        assert_file_contains "$output" '配置检查失败'
                    else
                        "$action" > "$output" 2>&1 || fail "$mode/$protocol 合法配置应成功"
                        if [ "$mode" = light ]; then
                            expected+=$'\nenable\nstart'
                        else
                            expected+=$'\nsetup\nstop\nstop-managed\nstart'
                        fi
                        assert_eq "$expected" "$(cat "$log")" "完整检查必须先于服务修改"
                        assert_eq 1 "$running" "合法配置应启动服务"
                        assert_eq 1 "$enabled" "合法配置保留现有自启行为"
                    fi
                )
            done
        done
    done
}

test_service_config_check_uses_service_working_directory() {
    local manager action

    for manager in systemd openrc; do
        for action in start_service_action restart_service_action; do
            (
                local caller="$TEST_TMP/caller-$manager-$action" certificate expected_dir log
                set_node_paths "$TEST_TMP/relative config-$manager-$action"
                mock_singbox_update_service_files "$CONFIG_DIR/units"
                service_manager_is_active() { return 0; }
                service_is_enabled() { return 0; }
                singbox_config_pids() { printf '12345\n'; }
                mkdir -p "$NODE_CONFIG_DIR" "$caller"
                chmod 700 "$CONFIG_DIR" "$NODE_CONFIG_DIR"
                write_ss_config_fixture "$SS_CONFIG_PATH"
                write_ss_state_fixture "$SS_STATE_FILE"
                is_systemd() { [ "$manager" = systemd ]; }
                expected_dir="$CONFIG_DIR"
                certificate=ca.pem
                if [ "$manager" = openrc ]; then
                    expected_dir=/
                    certificate="${CONFIG_DIR#/}/ca.pem"
                fi
                jq --arg path "$certificate" '.outbounds = [{type:"http", tag:"custom-http",
                    server:"example.com", server_port:443,
                    tls:{enabled:true, certificate_path:$path}}]' \
                    "$SS_CONFIG_PATH" > "$CONFIG_DIR/changed.json"
                cat "$CONFIG_DIR/changed.json" > "$SS_CONFIG_PATH"
                # 此替身只验证相对文件解析，不替代 sing-box 的证书格式校验。
                printf 'service-certificate\n' > "$CONFIG_DIR/ca.pem"
                mkdir -p "$caller/$(dirname "$certificate")"
                printf 'caller-decoy\n' > "$caller/$certificate"
                log="$CONFIG_DIR/calls"
                : > "$log"
                sing-box() {
                    local path
                    [ "$1" = check ] && [ "$2" = -C ] || return 2
                    printf '%s\n' "$PWD" >> "$log"
                    path="$(jq -r '.outbounds[0].tls.certificate_path' "$3/10-ss.json")"
                    [ -f "$path" ] && [ "$(cat "$path")" = service-certificate ]
                }
                repair_node_uri_cache_best_effort() { return 0; }
                install_singbox_if_missing() { return 0; }
                service_is_running() { return 0; }
                verify_current_node_runtime() { return 0; }
                singbox_service_definition_is_current() { return 1; }
                setup_service() { printf 'setup\n' >> "$log"; }
                restart_singbox_cleanly() { printf 'restart\n' >> "$log"; }

                cd -- "$caller"
                "$action" >/dev/null
                assert_eq "$expected_dir" "$(head -n 1 "$log")" "校验必须使用目标服务目录"
                assert_file_contains "$log" '^restart$' "合法相对路径不得阻止服务启动"
                assert_eq "$caller" "$PWD" "成功校验不得改变调用者工作目录"

                rm -- "$CONFIG_DIR/ca.pem"
                : > "$log"
                if "$action" > "$CONFIG_DIR/failure.out" 2>&1; then
                    fail "服务目录缺少引用文件时必须拒绝，不能采用调用目录同名文件"
                fi
                assert_eq "$expected_dir" "$(cat "$log")" "失败时不得修改服务"
                assert_eq "$caller" "$PWD" "失败校验不得改变调用者工作目录"
            )
        done
    done
}

test_ipv6_detection_reads_zero_size_stream_and_rejects_unavailable() {
    (
        local disabled="$TEST_TMP/disable-ipv6" addresses="$TEST_TMP/if-inet6" fd
        printf '0\n' > "$disabled"
        # 与 procfs 一样：stat 大小为 0，但读取可得到地址记录。
        exec {fd}< <(printf '00000000000000000000000000000001 01 80 10 80 lo\n')
        [ ! -s "/dev/fd/$fd" ] || fail '测试输入必须报告零大小'
        ipv6_listen_available "/dev/fd/$fd" "$disabled"
        exec {fd}<&-
        printf '00000000000000000000000000000001 01 80 10 80 lo\n' > "$addresses"
        ipv6_listen_available "$addresses" "$disabled"
        printf '1\n' > "$disabled"
        if ipv6_listen_available "$addresses" "$disabled"; then fail 'IPv6 禁用时必须拒绝'; fi
        printf 'invalid\n' > "$disabled"
        if ipv6_listen_available "$addresses" "$disabled"; then fail '禁用状态不可解析时必须拒绝'; fi
        printf '0\n' > "$disabled"
        : > "$addresses"
        if ipv6_listen_available "$addresses" "$disabled"; then fail '空地址表必须拒绝'; fi
        if ipv6_listen_available "$addresses.missing" "$disabled"; then fail '缺少地址表必须拒绝'; fi
    )
}

test_ipv6_host_state_and_uri_round_trip() {
    (
        local input domain expected='2001:db8::10'
        set_node_paths "$TEST_TMP/ipv6-host"
        mkdir -p "$CONFIG_DIR"
        # 同时覆盖没有 Python 的运行环境。
        command() {
            if [ "${1:-}" = -v ] && [ "${2:-}" = python3 ]; then return 1; fi
            builtin command "$@"
        }
        public_ipv4() { fail '手动 IPv6 不应触发公网 IPv4 探测'; }
        for input in "$expected" "[$expected]"; do
            domain=''
            prompt_node_host domain '地址：' <<< "$input" >/dev/null
            assert_eq "$expected" "$domain"
            save_vless_reality_state "$domain" ipv6-node 20002 \
                11111111-2222-4333-8444-555555555555 addons.mozilla.org \
                AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA \
                BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB \
                0123456789abcdef 222222222222222222222222
            load_state_file "$VLESS_STATE_FILE" vless-reality
            assert_eq "$expected" "$DOMAIN"
            generate_link_from_loaded_state > "$CONFIG_DIR/link"
            assert_file_contains "$CONFIG_DIR/link" '^vless://[^@]+@\[2001:db8::10\]:20002\?'
            assert_file_contains "$CONFIG_DIR/link" 'sni=addons.mozilla.org'
        done
        prompt_node_host domain '地址：' <<< $'2001::db8::1\n[2001:db8::10]' > "$CONFIG_DIR/invalid.out" 2>&1
        assert_eq "$expected" "$domain"
        assert_file_contains "$CONFIG_DIR/invalid.out" '格式不正确'
        prompt_node_host domain '地址：' <<< '2001:db8:0:0:0:0:0:10' >/dev/null
        assert_eq '2001:db8:0:0:0:0:0:10' "$domain"
    )
}

test_node_templates_use_one_listener_for_each_ipv6_mode() {
    local available bind_only
    for available in 0 1; do
        for bind_only in 0 1; do
            (
                local expected=0.0.0.0 file
                set_node_paths "$TEST_TMP/ipv6-template-$available-$bind_only"
                ipv6_listen_available() { [ "$available" = 1 ]; }
                sysctl() { printf '%s\n' "$bind_only"; }
                [ "$available" = 0 ] || expected=::
                write_vless_reality_config 20002 11111111-2222-4333-8444-555555555555 \
                    addons.mozilla.org AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA \
                    0123456789abcdef 222222222222222222222222 >/dev/null
                write_config 20001 QUFBQUFBQUFBQUFBQUFBQQ== 111111111111111111111111 >/dev/null
                for file in "$VLESS_CONFIG_PATH" "$SS_CONFIG_PATH"; do
                    jq -e --arg listen "$expected" \
                        '(.inbounds | length) == 1 and .inbounds[0].listen == $listen' "$file" >/dev/null
                done
            )
        done
    done
}

test_vless_ipv6_unavailable_rejected_before_transaction() {
    (
        set_node_paths "$TEST_TMP/ipv6-preflight"
        mkdir -p "$NODE_CONFIG_DIR"
        forbid_init
        ipv6_listen_available() { return 1; }
        begin_node_creation_transaction() { forbid 'IPv6 不可用时不得创建事务'; }
        prompt_reality_server() { forbid 'IPv6 不可用时不应继续目标探测'; }
        if create_vless_reality_node <<< '[2001:db8::10]' > "$TEST_TMP/ipv6-preflight.out" 2>&1; then
            fail 'IPv6 不可用时必须拒绝创建'
        fi
        assert_file_contains "$TEST_TMP/ipv6-preflight.out" '无法提供 IPv6 监听'
        assert_no_forbidden
        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$NODE_TRANSACTION_DIR" ]
    )
}

test_ss_ipv6_unavailable_rejected_before_and_during_transaction() {
    (
        local before
        setup_vless_ipv6_creation_case ss-ipv6-disabled
        before="$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        ipv6_listen_available() { return 1; }
        if create_or_rebuild_node <<< $'y\n[2001:db8::10]' > "$CONFIG_DIR/preflight.out" 2>&1; then
            fail 'IPv6 不可用时不得重建 Shadowsocks 节点'
        fi
        assert_file_contains "$CONFIG_DIR/preflight.out" '无法提供 IPv6 监听'
        [ ! -e "$NODE_TRANSACTION_DIR" ]
        begin_node_creation_transaction Shadowsocks
        if prepare_shadowsocks_node_stage 2001:db8::10 ss-ipv6 20002 >/dev/null 2>&1; then
            fail '准备时缺少 IPv6 监听条件应取消事务'
        fi
        assert_eq "$before" "$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        [ ! -e "$NODE_TRANSACTION_DIR" ]
    )
}

setup_vless_ipv6_creation_case() {
    set_node_paths "$TEST_TMP/$1"
    mkdir -p "$NODE_CONFIG_DIR"
    chmod 700 "$CONFIG_DIR" "$NODE_CONFIG_DIR"
    write_ss_config_fixture "$SS_CONFIG_PATH"
    write_ss_state_fixture "$SS_STATE_FILE"
    ipv6_test_active=0
    ipv6_test_ready=1
    ipv6_test_udp=1
    OS=unknown
    is_systemd() { return 1; }
    service_is_running() { [ "$ipv6_test_active" = 1 ]; }
    service_manager_is_active() { [ "$ipv6_test_active" = 1 ]; }
    service_is_enabled() { return 1; }
    service_disable() { return 0; }
    service_stop() { ipv6_test_active=0; }
    singbox_config_pids() { if [ "$ipv6_test_active" = 1 ]; then echo 4321; fi; }
    stop_singbox_config_processes() { return 0; }
    install_singbox_if_missing() { return 0; }
    ipv6_listen_available() { return 0; }
    reality_tls_probe_supported() { return 1; }
    choose_node_port() { printf '20002\n'; }
    confirm_default_yes() { return 0; }
    sleep() { return 0; }
    sing-box() {
        case "${1:-} ${2:-} ${3:-} ${4:-}" in
            'generate uuid  ') printf '11111111-2222-4333-8444-555555555555\n' ;;
            'generate rand 8 --hex') printf '0123456789abcdef\n' ;;
            'generate rand 12 --hex') printf '222222222222222222222222\n' ;;
            'check '*) command sing-box "$@" ;;
            *) return 1 ;;
        esac
    }
    generate_reality_keypair() {
        printf '%s\n' AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
    }
    firewall_prepare_port_transition() {
        assert_eq '20002:' "$1:$2" 'VLESS 只申请 TCP 端口'
    }
    firewall_complete_port_transition() { return 0; }
    firewall_runtime_enabled() { return 1; }
    setup_service() { return 0; }
    restart_singbox_cleanly() { ipv6_test_active=1; }
    ss() {
        case "$*" in
            '-H -6 -ltnp')
                if [ "$ipv6_test_ready" = 1 ]; then printf 'LISTEN 0 4096 [::]:20002 [::]:* users:(("sing-box",pid=4321,fd=3))\n'; fi ;;
            '-H -ltnp') printf 'LISTEN 0 4096 0.0.0.0:20002 0.0.0.0:* users:(("sing-box",pid=4321,fd=3))\nLISTEN 0 4096 0.0.0.0:20001 0.0.0.0:* users:(("sing-box",pid=4321,fd=3))\n' ;;
            '-H -lunp')
                if [ "$ipv6_test_udp" = 1 ]; then printf 'UNCONN 0 0 0.0.0.0:20001 0.0.0.0:* users:(("sing-box",pid=4321,fd=3))\n'; fi ;;
            *) return 2 ;;
        esac
    }
}

test_vless_ipv6_creation_preserves_sibling_and_requires_ipv6_tcp() {
    (
        local before
        setup_vless_ipv6_creation_case ipv6-create
        before="$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        create_vless_reality_node <<< $'[2001:db8::10]\n\n' > "$TEST_TMP/ipv6-create.out" 2>&1
        assert_eq "$before" "$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        assert_eq normal "$(protocol_node_status vless)"
        assert_file_contains "$VLESS_URI_FILE" '^vless://[^@]+@\[2001:db8::10\]:20002\?'
        jq -e '(.inbounds | length) == 1 and .inbounds[0].listen == "::"' "$VLESS_CONFIG_PATH" >/dev/null
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '成功后应提交并清理事务'
        verify_all_node_runtime
        assert_file_contains "$TEST_TMP/ipv6-create.out" '地址 +\[2001:db8::10\]:20002'
        self_check_node_stack > "$CONFIG_DIR/check-ready.out"
        assert_file_contains "$CONFIG_DIR/check-ready.out" 'OK.*VLESS Reality 节点.*\[2001:db8::10\]:20002 / IPv6 TCP 监听正常'
        ipv6_test_ready=0
        if verify_all_node_runtime; then fail 'IPv4 监听不能代替 IPv6 VLESS 监听'; fi
        self_check_node_stack > "$CONFIG_DIR/check-ipv4-only.out"
        assert_file_contains "$CONFIG_DIR/check-ipv4-only.out" 'FAIL.*VLESS Reality 节点.*IPv6 TCP 未监听'
        ipv6_test_ready=1
        ipv6_test_udp=0
        if verify_all_node_runtime; then fail 'IPv6 VLESS 成功不能掩盖 SS 缺少 UDP'; fi
        # shellcheck disable=SC2034 # 生产防火墙生成函数通过 source 读取。
        FW_ALLOWED_TCP=20002
        firewall_write_config "$CONFIG_DIR/firewall.nft"
        assert_file_contains "$CONFIG_DIR/firewall.nft" '^table inet vpsbox'
        assert_file_contains "$CONFIG_DIR/firewall.nft" 'tcp dport \{ 20002 \} accept'
        assert_file_contains "$CONFIG_DIR/firewall.nft" 'meta l4proto ipv6-icmp accept'
    )
}

test_vless_ipv6_creation_failure_restores_original_nodes() {
    (
        local before
        setup_vless_ipv6_creation_case ipv6-rollback
        write_vless_config_fixture "$VLESS_CONFIG_PATH" 20003
        write_vless_state_fixture "$VLESS_STATE_FILE" 20003
        before="$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE" "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE")"
        ipv6_test_ready=0
        if create_vless_reality_node <<< $'y\n2001:db8::10\n\n' > "$TEST_TMP/ipv6-rollback.out" 2>&1; then
            fail '只存在 IPv4 监听时创建必须失败'
        fi
        assert_file_contains "$TEST_TMP/ipv6-rollback.out" '节点端口未完整监听'
        assert_eq "$before" "$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE" "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE")"
        assert_eq 0 "$ipv6_test_active" '回滚应恢复原停止状态'
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '成功回滚应清理事务'
    )
}

test_vless_ipv6_disabled_during_preparation_cancels_transaction() {
    (
        local before
        setup_vless_ipv6_creation_case ipv6-disabled-late
        before="$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        begin_node_creation_transaction 'VLESS Reality'
        ipv6_listen_available() { return 1; }
        if prepare_vless_reality_node_stage 2001:db8::10 ipv6-node 20002 addons.mozilla.org 0 >/dev/null; then
            fail '准备过程中 IPv6 不可用必须取消'
        fi
        assert_eq "$before" "$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$NODE_TRANSACTION_DIR" ]
    )
}

test_ss_ipv6_rebuild_requires_ipv6_tcp_and_udp() {
    (
        local before udp=missing status=0
        setup_vless_ipv6_creation_case ss-ipv6
        before="$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        random_password() { load_protocol_state ss && printf '%s' "$PASSWORD"; }
        firewall_prepare_port_transition() { assert_eq '20002:20002' "$1:$2"; }
        ss() {
            case "$*" in
                '-H -6 -ltnp') printf 'LISTEN 0 4096 [::]:20002 [::]:* users:(("sing-box",pid=4321,fd=3))\n' ;;
                '-H -6 -lunp')
                    case "$udp" in
                        ready) printf 'UNCONN 0 0 [::]:20002 [::]:* users:(("sing-box",pid=4321,fd=3))\n' ;;
                        error) return 1 ;;
                    esac ;;
                '-H -ltnp'|'-H -lunp') printf 'UNCONN 0 0 0.0.0.0:20002 0.0.0.0:* users:(("sing-box",pid=4321,fd=3))\n' ;;
                *) return 2 ;;
            esac
        }
        if create_or_rebuild_node <<< $'y\n[2001:db8::10]\n' > "$CONFIG_DIR/missing.out" 2>&1; then
            fail 'IPv4 UDP 不可替代 IPv6 UDP'
        fi
        assert_file_contains "$CONFIG_DIR/missing.out" '节点端口未完整监听'
        assert_eq "$before" "$(sha256sum "$SS_CONFIG_PATH" "$SS_STATE_FILE")"
        assert_eq 0 "$ipv6_test_active"
        udp=error
        ipv6_test_active=1 port_listener_ready 20002 both ipv6 || status=$?
        assert_eq 2 "$status"
        udp=ready
        create_or_rebuild_node <<< $'y\n2001:db8::10\n' > "$CONFIG_DIR/ready.out" 2>&1
        assert_eq '[2001:db8::10]:20002' "$(node_address)"
        assert_file_contains "$CONFIG_DIR/ready.out" '地址 +\[2001:db8::10\]:20002'
        assert_file_contains "$SS_URI_FILE" '^ss://[^@]+@\[2001:db8::10\]:20002#'
        self_check_node_stack > "$CONFIG_DIR/check-ready.out"
        assert_file_contains "$CONFIG_DIR/check-ready.out" 'OK.*Shadowsocks 节点.*IPv6 TCP、UDP 监听正常'
        udp=missing
        self_check_node_stack > "$CONFIG_DIR/check-missing.out"
        assert_file_contains "$CONFIG_DIR/check-missing.out" 'FAIL.*Shadowsocks 节点.*IPv6 TCP、UDP 未完整监听'
    )
}

test_ipv6_tcp_listener_collection_failure_is_not_success() {
    (
        ss() { return 42; }
        local status=0
        port_listener_ready 20002 tcp ipv6 || status=$?
        assert_eq 2 "$status"
        singbox_config_pids() { echo 4321; }
        ss() { printf 'LISTEN 0 4096 [::]:20003 [::]:* users:(("sing-box",pid=4321,fd=3))\n'; }
        if port_listener_ready 20002 tcp ipv6; then fail '其他 IPv6 端口不得误报'; fi
    )
}

test_complete_configs_merge_with_unique_tags() {
    (
        local vless_before
        set_node_paths "$TEST_TMP/config-pair"
        listen_mode() { printf '%s\n' ipv4; }

        write_vless_reality_config \
            20002 11111111-2222-4333-8444-555555555555 addons.mozilla.org \
            AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 0123456789abcdef \
            222222222222222222222222
        write_vless_state_fixture "$VLESS_STATE_FILE"
        vless_before="$(cat "$VLESS_CONFIG_PATH")"
        write_config 20001 QUFBQUFBQUFBQUFBQUFBQQ== 111111111111111111111111
        write_ss_state_fixture "$SS_STATE_FILE"
        check_node_config_set

        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        assert_file_contains "$SS_CONFIG_PATH" '"tag": "direct-111111111111111111111111-ss"'
        assert_file_contains "$VLESS_CONFIG_PATH" '"type": "vless"'
        assert_file_contains "$VLESS_CONFIG_PATH" '"tag": "direct-222222222222222222222222-vless"'
        assert_file_not_contains "$SS_CONFIG_PATH" '"tag": "direct"'
        assert_file_not_contains "$VLESS_CONFIG_PATH" '"tag": "direct"'
        assert_eq "$vless_before" "$(cat "$VLESS_CONFIG_PATH")" \
            "创建 Shadowsocks 时不得改写既有 VLESS Reality 完整配置"
    )
}

test_create_shadowsocks_preserves_vless_and_tolerates_uri_cache_failure() {
    (
        local vless_config_before vless_state_before
        local event_log="$TEST_TMP/create-shadowsocks-uri.events"
        local output="$TEST_TMP/create-shadowsocks-uri.out"
        set_node_paths "$TEST_TMP/create-shadowsocks"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE" 20002
        write_uri_files
        vless_config_before="$(cat "$VLESS_CONFIG_PATH")"
        vless_state_before="$(cat "$VLESS_STATE_FILE")"
        : > "$event_log"

        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        install_singbox_if_missing() { return 0; }
        prompt_node_host() { printf -v "$1" '%s' ss.example.com; }
        choose_node_port() { printf '%s\n' 20001; }
        confirm_default_yes() { return 0; }
        random_password() { printf '%s\n' QUFBQUFBQUFBQUFBQUFBQQ==; }
        listen_mode() { printf '%s\n' ipv4; }
        sing-box() {
            case "${1:-} ${2:-} ${3:-} ${4:-}" in
                "generate rand 12 --hex") printf '%s\n' 111111111111111111111111 ;;
                "check "*) command sing-box "$@" ;;
                *) return 1 ;;
            esac
        }
        firewall_prepare_port_transition() { return 0; }
        setup_service() { return 0; }
        restart_singbox_cleanly() { return 0; }
        verify_all_node_runtime() { return 0; }
        firewall_complete_port_transition() { return 0; }
        view_node_link() { return 0; }
        repair_node_uri_cache() {
            if [ -z "${ACTIVE_NODE_BACKUP:-}" ] &&
                [ ! -e "$NODE_TRANSACTION_DIR/pending" ]; then
                printf '%s\n' uri-after-commit >> "$event_log"
            else
                printf '%s\n' uri-before-commit >> "$event_log"
            fi
            return 1
        }
        node_uri_cache_status() { printf '%s\n' stale; }
        rollback_node_files_transaction() {
            printf '%s\n' rollback-files >> "$event_log"
            return 1
        }
        rollback_active_node_transaction() {
            printf '%s\n' rollback-active >> "$event_log"
            return 1
        }

        create_or_rebuild_node <<< $'\n' > "$output" 2>&1

        protocol_node_exists ss ||
            fail "创建后的 Shadowsocks 节点应可独立读取"
        assert_eq "$vless_config_before" "$(cat "$VLESS_CONFIG_PATH")" \
            "创建 Shadowsocks 时不得改写 VLESS Reality 配置"
        assert_eq "$vless_state_before" "$(cat "$VLESS_STATE_FILE")" \
            "创建 Shadowsocks 时不得改写 VLESS Reality 状态"
        assert_file_contains "$event_log" '^uri-after-commit$' \
            "Shadowsocks 创建必须先提交核心事务，再尝试修复 URI 缓存"
        assert_file_not_contains "$event_log" '^(uri-before-commit|rollback-)' \
            "URI 缓存失败不得提前发生或触发 Shadowsocks 核心事务回滚"
        assert_file_contains "$output" '核心配置不受影响' \
            "Shadowsocks URI 缓存重建失败应仅给出告警"
    )
}

test_create_vless_preserves_shadowsocks_and_tolerates_uri_cache_failure() {
    (
        local ss_config_before ss_state_before
        local event_log="$TEST_TMP/create-vless-uri.events"
        local output="$TEST_TMP/create-vless-uri.out"
        set_node_paths "$TEST_TMP/create-vless"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE" 20001
        write_uri_files
        ss_config_before="$(cat "$SS_CONFIG_PATH")"
        ss_state_before="$(cat "$SS_STATE_FILE")"
        : > "$event_log"

        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        install_singbox_if_missing() { return 0; }
        prompt_node_host() { printf -v "$1" '%s' vless.example.com; }
        reality_tls_probe_supported() { return 1; }
        check_reality_server() { fail "OpenSSL 探测能力不足时不得检查单个 Reality 目标"; }
        select_fastest_reality_server() {
            fail "OpenSSL 探测能力不足时不得探测 Reality 域名池"
        }
        choose_node_port() { printf '%s\n' 20002; }
        confirm_default_yes() { return 0; }
        listen_mode() { printf '%s\n' ipv4; }
        sing-box() {
            case "${1:-} ${2:-} ${3:-} ${4:-}" in
                "generate uuid  ") printf '%s\n' 11111111-2222-4333-8444-555555555555 ;;
                "generate rand 8 --hex") printf '%s\n' 0123456789abcdef ;;
                "generate rand 12 --hex") printf '%s\n' 222222222222222222222222 ;;
                "check "*) command sing-box "$@" ;;
                *) return 1 ;;
            esac
        }
        generate_reality_keypair() {
            printf '%s\n%s\n' \
                AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA \
                BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
        }
        firewall_prepare_port_transition() { return 0; }
        setup_service() { return 0; }
        restart_singbox_cleanly() { return 0; }
        verify_all_node_runtime() { return 0; }
        firewall_complete_port_transition() { return 0; }
        view_node_link() { return 0; }
        repair_node_uri_cache() {
            if [ -z "${ACTIVE_NODE_BACKUP:-}" ] &&
                [ ! -e "$NODE_TRANSACTION_DIR/pending" ]; then
                printf '%s\n' uri-after-commit >> "$event_log"
            else
                printf '%s\n' uri-before-commit >> "$event_log"
            fi
            return 1
        }
        node_uri_cache_status() { printf '%s\n' stale; }
        rollback_node_files_transaction() {
            printf '%s\n' rollback-files >> "$event_log"
            return 1
        }
        rollback_active_node_transaction() {
            printf '%s\n' rollback-active >> "$event_log"
            return 1
        }

        create_vless_reality_node <<< $'\n\n' > "$output" 2>&1

        protocol_node_exists vless ||
            fail "创建后的 VLESS Reality 节点应可独立读取"
        assert_file_contains "$VLESS_STATE_FILE" '^REALITY_SERVER_NAME=www\.dell\.com$' \
            "VLESS Reality state must keep the fixed fallback target"
        assert_file_contains "$output" '已使用默认 Reality 目标：www\.dell\.com' \
            "OpenSSL 探测能力不足时必须显示固定默认目标"
        assert_eq "$ss_config_before" "$(cat "$SS_CONFIG_PATH")" \
            "创建 VLESS Reality 时不得改写 Shadowsocks 配置"
        assert_eq "$ss_state_before" "$(cat "$SS_STATE_FILE")" \
            "创建 VLESS Reality 时不得改写 Shadowsocks 状态"
        assert_file_contains "$event_log" '^uri-after-commit$' \
            "VLESS Reality 创建必须先提交核心事务，再尝试修复 URI 缓存"
        assert_file_not_contains "$event_log" '^(uri-before-commit|rollback-)' \
            "URI 缓存失败不得提前发生或触发 VLESS Reality 核心事务回滚"
        assert_file_contains "$output" '核心配置不受影响' \
            "VLESS Reality URI 缓存重建失败应仅给出告警"
    )
}

test_independent_states_and_links_are_aggregated() {
    (
        set_node_paths "$TEST_TMP/state-links"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_state_fixture "$VLESS_STATE_FILE"

        write_uri_files

        assert_file_contains "$SS_URI_FILE" '^ss://'
        assert_file_contains "$VLESS_URI_FILE" '^vless://'
        [ "$(wc -l < "$URI_FILE")" -eq 2 ] || fail "汇总链接文件应包含两个节点"
        [ "$(sed -n '1p' "$URI_FILE")" = "$(cat "$SS_URI_FILE")" ] ||
            fail "汇总链接第一行应为 Shadowsocks"
        [ "$(sed -n '2p' "$URI_FILE")" = "$(cat "$VLESS_URI_FILE")" ] ||
            fail "汇总链接第二行应为 VLESS Reality"
    )
}

test_service_definition_uses_independent_config_directory() {
    (
        set_node_paths "$TEST_TMP/service-mode"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        render_singbox_systemd_service /usr/bin/sing-box > "$TEST_TMP/sing-box.service"
        assert_file_contains "$TEST_TMP/sing-box.service" "^WorkingDirectory=$CONFIG_DIR$"
        assert_file_contains "$TEST_TMP/sing-box.service" "ExecStart=/usr/bin/sing-box run -C $NODE_CONFIG_DIR"
        assert_file_not_contains "$TEST_TMP/sing-box.service" ' run -c '
        render_singbox_openrc_service /usr/bin/sing-box > "$TEST_TMP/sing-box.init"
        assert_file_not_contains "$TEST_TMP/sing-box.init" '^directory=' \
            "OpenRC 模板应保留系统服务默认的根工作目录"
    )
}

test_uri_cache_is_derived_from_core_state() {
    (
        set_node_paths "$TEST_TMP/derived-uri"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        printf 'stale-protocol\n' > "$SS_URI_FILE"
        printf 'stale-aggregate\n' > "$URI_FILE"
        chmod 600 "$SS_URI_FILE" "$URI_FILE"

        require_valid_node_state_if_present ||
            fail "URI 缓存陈旧不得破坏核心节点完整性"
        protocol_node_exists ss ||
            fail "URI 缓存陈旧时仍应识别 Shadowsocks 核心节点"
        [ "$(node_uri_cache_status)" = stale ] ||
            fail "陈旧 URI 缓存必须被单独识别"
        repair_node_uri_cache ||
            fail "安全的陈旧 URI 缓存应能一次原子重建"
        assert_eq current "$(node_uri_cache_status)" \
            "URI 缓存重建后必须与核心状态一致"
        assert_file_contains "$SS_URI_FILE" '^ss://'
        assert_file_contains "$URI_FILE" '^ss://'

        rm -f "$URI_FILE" "$SS_URI_FILE" "$VLESS_URI_FILE"
        assert_eq stale "$(node_uri_cache_status)" \
            "核心节点存在但 URI 全部缺失时必须识别为缓存缺失"
        repair_node_uri_cache ||
            fail "缺失的 URI 缓存应能从核心状态重建"
        assert_eq current "$(node_uri_cache_status)"
    )
}

test_uri_cache_repair_refuses_unsafe_paths() {
    (
        local target="$TEST_TMP/unsafe-uri-target"

        if [ "$DUAL_NODES_REAL_PERMISSIONS" -ne 1 ]; then
            skip "需要真实的 root 属主与 Unix 权限语义"
            return "$SKIP_STATUS"
        fi
        require_real_symlink file || return "$?"
        set_node_paths "$TEST_TMP/unsafe-uri"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files

        chmod 666 "$SS_URI_FILE"
        assert_eq unsafe "$(node_uri_cache_status)" \
            "权限不安全的 URI 必须分类为 unsafe"
        if repair_node_uri_cache >/dev/null 2>&1; then
            fail "权限不安全的 URI 缓存不得被自动覆盖"
        fi
        assert_file_contains "$SS_URI_FILE" '^ss://'
        assert_eq 666 "$(stat -c '%a' "$SS_URI_FILE")" \
            "自动修复不得偷偷收紧不安全 URI 的权限"

        chmod 600 "$SS_URI_FILE"
        command chown 65534:65534 "$SS_URI_FILE"
        assert_eq unsafe "$(node_uri_cache_status)" \
            "所有者不安全的 URI 必须分类为 unsafe"
        if repair_node_uri_cache >/dev/null 2>&1; then
            fail "所有者不安全的 URI 缓存不得被自动覆盖"
        fi
        assert_eq 65534 "$(stat -c '%u' "$SS_URI_FILE")" \
            "自动修复不得替换所有者不安全的 URI"
        command chown root:root "$SS_URI_FILE"

        chmod 400 "$SS_URI_FILE"
        assert_eq current "$(node_uri_cache_status)" \
            "root 所有的 0400 只读 URI 应视为安全且保持可用"
        repair_node_uri_cache ||
            fail "安全的只读 URI 不应阻止缓存检查"
        assert_eq 400 "$(stat -c '%a' "$SS_URI_FILE")" \
            "只读检查不得擅自把用户设置的安全 0400 权限改回 0600"
        assert_eq current "$(node_uri_cache_status)"

        printf 'keep-target\n' > "$target"
        rm -f "$SS_URI_FILE"
        ln -s "$target" "$SS_URI_FILE"
        assert_eq unsafe "$(node_uri_cache_status)" \
            "URI 符号链接必须分类为 unsafe"
        if repair_node_uri_cache >/dev/null 2>&1; then
            fail "URI 符号链接不得被自动覆盖"
        fi
        [ -L "$SS_URI_FILE" ] || fail "自动修复不得替换 URI 符号链接"
        assert_file_contains "$target" '^keep-target$'

        rm -f "$SS_URI_FILE"
        mkdir "$SS_URI_FILE"
        assert_eq unsafe "$(node_uri_cache_status)" \
            "非普通 URI 文件必须分类为 unsafe"
        if repair_node_uri_cache >/dev/null 2>&1; then
            fail "非普通 URI 文件不得被自动覆盖"
        fi
        [ -d "$SS_URI_FILE" ] || fail "自动修复不得删除非普通 URI 文件"
        require_valid_node_state_if_present ||
            fail "不安全 URI 缓存不得使配置与状态一致的核心节点失效"
        protocol_node_exists ss ||
            fail "不安全 URI 缓存存在时仍应识别有效的 Shadowsocks 节点"
    )
}

test_unsafe_uri_cache_does_not_block_node_transaction() {
    (
        local target="$TEST_TMP/transaction-uri-target"

        require_real_symlink file || return "$?"
        set_node_paths "$TEST_TMP/transaction-unsafe-uri"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        printf 'keep-target\n' > "$target"
        ln -s "$target" "$SS_URI_FILE"
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }

        begin_node_transaction static ||
            fail "URI 是派生缓存，不安全 URI 不应阻止核心节点事务"
        cancel_unmodified_node_transaction ||
            fail "未修改事务应能正常清理"
        [ -L "$SS_URI_FILE" ] ||
            fail "事务准备不得擅自替换 URI 符号链接"
        assert_file_contains "$target" '^keep-target$'
    )
}

test_stopped_sibling_port_is_rejected() {
    (
        local output="$TEST_TMP/sibling-port.out"
        ss() { :; }
        docker_reserved_ports_for_port_choice() { printf '\n'; }
        ssh_effective_ports_csv() { printf '%s\n' 22; }
        port_is_effective_ssh_port() { return 1; }
        port_in_use_for_protocols() { return 1; }

        choose_node_port "" tcp "" 20001 <<< $'20001\n20002' > "$output"
        assert_file_contains "$output" '^20002$'
    ) 2> "$TEST_TMP/sibling-port.err"
    assert_file_contains "$TEST_TMP/sibling-port.err" '端口 20001 已被另一个节点使用'
}

test_ssh_port_changes_respect_stopped_node_ports() {
    (
        local output="$TEST_TMP/ssh-node-port.out"
        set_node_paths "$TEST_TMP/ssh-node-port"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH" 23333
        write_ss_state_fixture "$SS_STATE_FILE" 23333
        write_vless_config_fixture "$VLESS_CONFIG_PATH" 22
        write_vless_state_fixture "$VLESS_STATE_FILE" 22
        SSHD_MAIN_CONF="$CONFIG_DIR/sshd_config"
        printf 'Port 2201\n' > "$SSHD_MAIN_CONF"
        ss() { :; }
        sshd_binary() { printf '/bin/true\n'; }
        ssh_socket_activation_enabled_or_active() { return 1; }
        ssh_effective_ports_csv() { printf '2201\n'; }
        docker_reserved_ports_for_port_choice() { printf '\n'; }
        validate_ssh_access_controls() { :; }
        firewall_runtime_enabled() { return 1; }
        forbid_init
        apply_ssh_port_target_transaction() { forbid '节点占用的端口不得进入 SSH 事务'; }
        assert_eq 2202 "$(choose_ssh_target_port <<< $'\n22\n2202' 2> "$output")"
        assert_file_contains "$output" '23333 已被受管节点使用'
        assert_file_contains "$output" '22 已被受管节点使用'
        if restore_ssh_port_to_22 <<< YES > "$output" 2>&1; then fail '恢复到 22 不得占用停服节点端口'; fi
        assert_file_contains "$output" 'TCP 22 已被受管节点使用'
        rm -- "$SS_STATE_FILE"
        if apply_ssh_port_change <<< $'2202\nYES' > "$output" 2>&1; then fail '节点残缺时不得猜测可用端口'; fi
        assert_file_contains "$output" '无法可靠读取受管节点端口'
        assert_no_forbidden
    )
}

test_stopped_target_port_is_rechecked_against_system_listeners() {
    (
        local output="$TEST_TMP/stopped-target-port.out"
        ss() { :; }
        docker_reserved_ports_for_port_choice() { printf '\n'; }
        ssh_effective_ports_csv() { printf '%s\n' 22; }
        port_is_effective_ssh_port() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { [ "$1" = 20001 ]; }

        choose_node_port 20001 tcp tcp "" <<< $'20001\n20002' > "$output"
        assert_file_contains "$output" '^20002$'
    ) 2> "$TEST_TMP/stopped-target-port.err"
    assert_file_contains "$TEST_TMP/stopped-target-port.err" '端口 20001 已被占用'
}

test_delete_one_protocol_keeps_sibling_running() {
    (
        local event_log="$TEST_TMP/delete-events"
        set_node_paths "$TEST_TMP/delete-one"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        # shellcheck disable=SC2218 # 先调用生产实现生成基线，随后才覆盖为事件记录 mock。
        write_uri_files
        : > "$event_log"

        begin_node_transaction() {
            mkdir -p "$NODE_TRANSACTION_BACKUP"
            printf '1\n' > "$NODE_TRANSACTION_BACKUP/service-running"
        }
        mark_node_transaction_mutated() { printf 'mutated\n' >> "$event_log"; }
        commit_node_transaction() { printf 'commit\n' >> "$event_log"; }
        rollback_active_node_transaction() { printf 'rollback\n' >> "$event_log"; }
        firewall_prepare_port_transition() { printf 'prepare\n' >> "$event_log"; }
        service_stop() { printf 'stop\n' >> "$event_log"; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { return 1; }
        write_uri_files() { printf 'links\n' >> "$event_log"; }
        check_node_config_set() { return 0; }
        setup_service() { printf 'setup %s\n' "$1" >> "$event_log"; }
        restart_singbox_cleanly() { printf 'restart\n' >> "$event_log"; }
        verify_all_node_runtime() { printf 'verify\n' >> "$event_log"; }
        firewall_complete_port_transition() { printf 'complete\n' >> "$event_log"; }

        delete_vless_reality_node <<< y >/dev/null

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$VLESS_STATE_FILE" ] ||
            fail "目标 VLESS 文件应被删除"
        [ -e "$SS_CONFIG_PATH" ] && [ -e "$SS_STATE_FILE" ] ||
            fail "Shadowsocks 兄弟节点文件必须保留"
        assert_file_contains "$event_log" '^setup preserve-enabled$'
        assert_file_contains "$event_log" '^restart$'
        assert_file_contains "$event_log" '^verify$'
        assert_file_contains "$event_log" '^complete$'
    )
}

test_delete_one_protocol_keeps_stopped_service_stopped() {
    (
        local output="$TEST_TMP/delete-stopped.out"
        set_node_paths "$TEST_TMP/delete-stopped"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        forbid_init
        is_systemd() { return 1; }
        service_manager_is_active() { return 1; }
        service_is_enabled() { return 1; }
        service_stop() { :; }
        stop_singbox_config_processes() { :; }
        singbox_config_pids() { :; }
        port_in_use_for_protocols() { return 1; }
        firewall_prepare_port_transition() { :; }
        firewall_complete_port_transition() { :; }
        sleep() { :; }
        setup_service() { forbid '停服时不得重新设置服务或启用自启'; }
        restart_singbox_cleanly() { forbid '停服时不得启动其他节点'; }
        verify_all_node_runtime() { forbid '停服时不得要求端口监听'; }

        delete_node <<< y > "$output" 2>&1
        assert_eq vless "$(configured_node_protocols)"
        assert_file_contains "$output" '服务保持停止'
        assert_no_forbidden
        [ ! -e "$NODE_TRANSACTION_DIR" ]
    )
}

test_delete_last_protocol_disables_service() {
    (
        local event_log="$TEST_TMP/delete-last-events"
        set_node_paths "$TEST_TMP/delete-last"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files
        : > "$event_log"

        begin_node_transaction() {
            mkdir -p "$NODE_TRANSACTION_BACKUP"
            printf '0\n' > "$NODE_TRANSACTION_BACKUP/service-running"
        }
        mark_node_transaction_mutated() { printf 'mutated\n' >> "$event_log"; }
        commit_node_transaction() { printf 'commit\n' >> "$event_log"; }
        rollback_active_node_transaction() { printf 'rollback\n' >> "$event_log"; }
        firewall_prepare_port_transition() { printf 'prepare\n' >> "$event_log"; }
        service_stop() { printf 'stop\n' >> "$event_log"; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { return 1; }
        service_disable() { printf 'disable\n' >> "$event_log"; }
        service_is_enabled() { return 1; }
        firewall_complete_port_transition() { printf 'complete\n' >> "$event_log"; }

        delete_vless_reality_node <<< y >/dev/null

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$VLESS_STATE_FILE" ] ||
            fail "最后一个节点的文件应被删除"
        assert_file_contains "$event_log" '^disable$'
        assert_file_contains "$event_log" '^complete$'
        assert_file_not_contains "$event_log" '^(setup|restart)$'
    )
}

test_delete_residual_node_without_singbox_keeps_sibling_static() {
    (
        local event_log="$TEST_TMP/delete-without-singbox.events"
        local output="$TEST_TMP/delete-without-singbox.out"
        set_node_paths "$TEST_TMP/delete-without-singbox"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files
        : > "$event_log"

        command() {
            if [ "${1:-}" = -v ]; then
                case "${2:-}" in sing-box|ss) return 1 ;; esac
            fi
            builtin command "$@"
        }
        missing_node_commands() {
            local command_name
            for command_name in "$@"; do
                [ "$command_name" != ss ] || { printf 'ss\n'; return 0; }
            done
            printf '\n'
        }
        # shellcheck disable=SC2120 # 调用来自运行时 source 的生产函数。
        begin_node_transaction() { printf 'transaction:%s\n' "$1" >> "$event_log"; }
        mark_node_transaction_mutated() { printf '%s\n' mutated >> "$event_log"; }
        commit_node_transaction() { printf '%s\n' commit >> "$event_log"; }
        rollback_active_node_transaction() { printf '%s\n' rollback >> "$event_log"; }
        firewall_prepare_port_transition() { printf '%s\n' prepare >> "$event_log"; }
        firewall_complete_port_transition() { printf '%s\n' complete >> "$event_log"; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        service_stop() { printf '%s\n' unexpected:service-stop >> "$event_log"; return 1; }
        stop_singbox_config_processes() { printf '%s\n' unexpected:process-stop >> "$event_log"; return 1; }
        port_in_use_for_protocols() { printf '%s\n' unexpected:port-check >> "$event_log"; return 1; }
        setup_service() { printf '%s\n' unexpected:setup >> "$event_log"; return 1; }
        restart_singbox_cleanly() { printf '%s\n' unexpected:restart >> "$event_log"; return 1; }
        verify_all_node_runtime() { printf '%s\n' unexpected:verify >> "$event_log"; return 1; }

        delete_vless_reality_node <<< y > "$output"

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$VLESS_STATE_FILE" ] ||
            fail "sing-box 缺失时应能删除目标残留节点"
        [ -e "$SS_CONFIG_PATH" ] && [ -e "$SS_STATE_FILE" ] ||
            fail "sing-box 缺失时必须保留兄弟节点配置"
        assert_file_contains "$event_log" '^transaction:static$'
        assert_file_contains "$event_log" '^complete$'
        assert_file_not_contains "$event_log" '^(unexpected:|rollback$)'
        assert_file_contains "$output" '其他节点配置已保留，但 sing-box 未安装，当前不会运行'
    )
}

test_residual_node_deletion_preserves_reused_firewall_ports() {
    local scenario tcp udp
    for scenario in tcp udp unavailable free; do
        (
            set_node_paths "$TEST_TMP/residual-$scenario"
            mkdir -p "$NODE_CONFIG_DIR"
            write_ss_config_fixture "$SS_CONFIG_PATH"
            write_ss_state_fixture "$SS_STATE_FILE"
            RUNTIME_DIR="$CONFIG_DIR/run"
            mkdir "$RUNTIME_DIR"
            FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
            FW_ALLOWED_TCP=22,20001 FW_ALLOWED_UDP=20001
            firewall_write_config "$FIREWALL_CONFIG"
            command() { [ "$*" != '-v sing-box' ] && builtin command "$@"; }
            service_manager_is_active() { return 1; }
            service_is_enabled() { return 1; }
            singbox_config_pids() { :; }
            is_systemd() { return 1; }
            prepare_runtime_dir() { :; }
            firewall_active_config_ready_for_sync() { :; }
            firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
            firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
            nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$FIREWALL_CONFIG"; }
            ssh_effective_ports_csv() { echo 22; }
            ssh_listening_ports_csv() { echo 22; }
            ss() {
                case "$scenario:$*" in
                    unavailable:*) return 1 ;;
                    'tcp:-H -ltn') echo 'LISTEN 0 128 0.0.0.0:20001 0.0.0.0:*' ;;
                    'udp:-H -lun') echo 'UNCONN 0 0 0.0.0.0:20001 0.0.0.0:*' ;;
                esac
            }
            delete_node_protocol ss <<< y > "$RUNTIME_DIR/out" 2>&1
            [ ! -e "$SS_CONFIG_PATH" ] || fail '静态删除应移除节点配置'
            tcp=22 udp=''
            case "$scenario" in tcp|unavailable) tcp=22,20001 ;; esac
            case "$scenario" in udp|unavailable) udp=20001 ;; esac
            assert_eq "$tcp" "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)" "$scenario TCP"
            assert_eq "$udp" "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)" "$scenario UDP"
        )
    done
}

test_delete_last_residual_node_without_singbox_skips_missing_service() {
    (
        local event_log="$TEST_TMP/delete-last-without-singbox.events"
        local output="$TEST_TMP/delete-last-without-singbox.out"
        set_node_paths "$TEST_TMP/delete-last-without-singbox"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files
        : > "$event_log"

        command() {
            if [ "${1:-}" = -v ]; then
                case "${2:-}" in sing-box|ss) return 1 ;; esac
            fi
            builtin command "$@"
        }
        # shellcheck disable=SC2120 # 调用来自运行时 source 的生产函数。
        begin_node_transaction() { printf 'transaction:%s\n' "$1" >> "$event_log"; }
        mark_node_transaction_mutated() { printf '%s\n' mutated >> "$event_log"; }
        commit_node_transaction() { printf '%s\n' commit >> "$event_log"; }
        rollback_active_node_transaction() { printf '%s\n' rollback >> "$event_log"; }
        firewall_prepare_port_transition() { printf '%s\n' prepare >> "$event_log"; }
        firewall_complete_port_transition() { printf '%s\n' complete >> "$event_log"; }
        service_manager_is_active() { return 1; }
        service_is_enabled() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { printf '%s\n' unexpected:port-check >> "$event_log"; return 1; }
        service_stop() { printf '%s\n' unexpected:service-stop >> "$event_log"; return 1; }
        service_disable() { printf '%s\n' unexpected:disable >> "$event_log"; return 1; }
        stop_singbox_config_processes() { printf '%s\n' unexpected:process-stop >> "$event_log"; return 1; }

        delete_vless_reality_node <<< y > "$output"

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -e "$VLESS_STATE_FILE" ] ||
            fail "sing-box 缺失时应能删除最后一个残留节点"
        assert_file_contains "$event_log" '^transaction:static$'
        assert_file_contains "$event_log" '^complete$'
        assert_file_not_contains "$event_log" '^(unexpected:|rollback$)'
        assert_file_contains "$output" 'sing-box 未安装，无需停止服务'
    )
}

test_delete_damaged_protocol_keeps_valid_sibling_running() {
    (
        local event_log="$TEST_TMP/delete-damaged-with-sibling.events"
        local active=1
        local output="$TEST_TMP/delete-damaged-with-sibling.out"
        local ss_config_before ss_state_before

        set_node_paths "$TEST_TMP/delete-damaged-with-sibling"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files
        # 磁盘配置可运行，只有状态文件损坏，允许停服后恢复健康节点。
        printf '%s\n' 'broken' > "$VLESS_STATE_FILE"
        assert_eq damaged "$(protocol_node_status vless)" \
            "测试前提：目标 VLESS 节点必须处于损坏状态"
        ss_config_before="$(cat "$SS_CONFIG_PATH")"
        ss_state_before="$(cat "$SS_STATE_FILE")"
        : > "$event_log"
        forbid_init

        require_node_commands() { return 0; }
        service_is_running() { [ "$active" = 1 ]; }
        service_is_enabled() { return 0; }
        service_stop() { active=0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { [ "$active" = 1 ]; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() {
            forbid "损坏配置对应的可解析 state 端口不得用于占用检查"
        }
        firewall_prepare_port_transition() {
            forbid "损坏配置对应的可解析 state 端口不得用于防火墙删除"
        }
        firewall_complete_port_transition() {
            forbid "cleanup 不得提交未建立的防火墙端口事务"
        }
        setup_service() { printf '%s\n' setup >> "$event_log"; }
        restart_singbox_cleanly() { printf '%s\n' restart >> "$event_log"; }
        verify_all_node_runtime() { printf '%s\n' verify >> "$event_log"; }

        delete_vless_reality_node <<< y > "$output" 2>&1 ||
            fail "应能安全删除损坏的 VLESS 节点并保留健康兄弟节点"

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -L "$VLESS_CONFIG_PATH" ] &&
            [ ! -e "$VLESS_STATE_FILE" ] && [ ! -L "$VLESS_STATE_FILE" ] ||
            fail "损坏目标节点的配置与状态文件都应被删除"
        assert_eq "$ss_config_before" "$(cat "$SS_CONFIG_PATH")" \
            "清理损坏目标时不得改写健康兄弟节点配置"
        assert_eq "$ss_state_before" "$(cat "$SS_STATE_FILE")" \
            "清理损坏目标时不得改写健康兄弟节点状态"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "删除损坏目标后健康兄弟节点必须保持完整"
        assert_eq $'setup\nrestart\nverify' "$(cat "$event_log")" \
            "健康兄弟节点必须重新建立服务、启动并验证运行状态"
        assert_file_contains "$output" '其他节点继续运行'
        assert_no_forbidden "损坏节点清理错误使用了不可信 state 端口"
    )
}

test_delete_partial_damaged_protocol_does_not_guess_firewall_port() {
    (
        local output="$TEST_TMP/delete-partial-damaged.out"

        set_node_paths "$TEST_TMP/delete-partial-damaged"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        printf '%s\n' '{"broken":true}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"
        assert_eq damaged "$(protocol_node_status vless)" \
            "测试前提：缺少状态文件的 VLESS 节点必须处于损坏状态"
        forbid_init

        require_node_commands() { return 0; }
        service_is_running() { return 1; }
        service_is_enabled() { return 0; }
        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() {
            forbid "没有可信目标端口时不得执行端口占用检查"
        }
        firewall_prepare_port_transition() {
            forbid "损坏节点端口未知时不得开始端口删除事务"
        }
        firewall_complete_port_transition() {
            forbid "损坏节点端口未知时不得提交端口删除事务"
        }
        firewall_runtime_enabled() { return 1; }
        firewall_control_plane_present() { return 0; }
        setup_service() { forbid '清理损坏节点不得启用原本停止的服务'; }
        restart_singbox_cleanly() { forbid '清理损坏节点不得启动原本停止的服务'; }
        verify_all_node_runtime() { forbid '原服务已停止，无需验收监听'; }

        delete_vless_reality_node <<< y > "$output" 2>&1 ||
            fail "状态文件缺失时仍应能清理固定路径上的损坏 VLESS 配置"
        assert_file_contains "$output" '服务保持停止'

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -L "$VLESS_CONFIG_PATH" ] ||
            fail "残缺目标的配置文件应被删除"
        [ ! -e "$VLESS_STATE_FILE" ] && [ ! -L "$VLESS_STATE_FILE" ] ||
            fail "残缺目标不得产生新的状态文件"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "清理残缺目标后健康兄弟节点必须保持完整"
        assert_file_contains "$output" '未自动猜测或删除防火墙端口' \
            "防火墙持久控制面存在时必须明确保留无法确认的旧端口规则"
        assert_no_forbidden "残缺节点清理使用了未经确认的目标端口"
    )
}

test_damaged_cleanup_checks_config_in_service_working_directory() {
    (
        local before="$PWD" output="$TEST_TMP/cleanup-cwd.out"
        set_node_paths "$TEST_TMP/cleanup-cwd"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        is_systemd() { return 0; }
        service_is_running() { return 0; }
        sing-box() {
            [ "$PWD" = "$CONFIG_DIR" ] && [ "$*" = "check -C $NODE_CONFIG_DIR" ] &&
                touch "$TEST_TMP/checked-from-service-dir"
        }
        delete_vless_reality_node <<< n > "$output" 2>&1
        [ -e "$TEST_TMP/checked-from-service-dir" ] || fail '清理前应使用服务工作目录检查配置'
        assert_eq "$before" "$PWD"
    )
}

test_running_service_with_invalid_disk_config_blocks_damaged_cleanup() {
    (
        local output="$TEST_TMP/delete-running-invalid.out"

        set_node_paths "$TEST_TMP/delete-running-invalid"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        printf '%s\n' '{"broken":true}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"
        forbid_init

        require_node_commands() { return 0; }
        service_is_running() { return 0; }
        service_stop() { forbid "运行中的无效磁盘配置不得进入停止服务阶段"; }
        stop_singbox_config_processes() { forbid "运行中的无效磁盘配置不得停止进程"; }
        begin_node_transaction() { forbid "运行中的无效磁盘配置不得建立删除事务"; }
        firewall_prepare_port_transition() { forbid "运行中的无效磁盘配置不得修改防火墙"; }

        if delete_vless_reality_node <<< y > "$output" 2>&1; then
            fail "运行中的 sing-box 对应无效磁盘配置时必须拒绝清理"
        fi

        [ -f "$VLESS_CONFIG_PATH" ] ||
            fail "拒绝清理后必须保留损坏节点文件"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "拒绝清理时健康兄弟节点必须保持完整"
        assert_file_contains "$output" '请先在 sing-box 管理中停止服务'
        assert_no_forbidden "运行中的无效磁盘配置拒绝路径发生了系统修改"
    )
}

test_delete_damaged_protocol_rejects_unsafe_target_before_mutation() {
    (
        local external="$TEST_TMP/delete-unsafe-target.external"
        local output="$TEST_TMP/delete-unsafe-target.out"

        require_real_symlink file || return "$?"
        set_node_paths "$TEST_TMP/delete-unsafe-target"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        printf '%s\n' external-node-data > "$external"
        ln -s "$external" "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        forbid_init

        require_node_commands() { return 0; }
        service_stop() { forbid "不安全目标不得触发服务停止"; }
        stop_singbox_config_processes() { forbid "不安全目标不得触发进程停止"; }
        firewall_prepare_port_transition() { forbid "不安全目标不得触发防火墙事务"; }

        if delete_vless_reality_node <<< y > "$output" 2>&1; then
            fail "符号链接形式的损坏节点目标必须拒绝删除"
        fi

        [ -L "$VLESS_CONFIG_PATH" ] ||
            fail "拒绝删除后目标符号链接必须保留"
        assert_eq external-node-data "$(cat "$external")" \
            "拒绝删除时不得改写符号链接指向的外部文件"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "拒绝不安全目标时健康兄弟节点必须保持完整"
        assert_no_forbidden "拒绝不安全损坏节点前发生了系统修改"
    )
}

test_delete_damaged_protocol_requires_valid_sibling() {
    (
        local output="$TEST_TMP/delete-damaged-sibling.out"

        set_node_paths "$TEST_TMP/delete-damaged-sibling"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        printf '%s\n' '{"broken":"ss"}' > "$SS_CONFIG_PATH"
        printf '%s\n' '{"broken":"vless"}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$SS_CONFIG_PATH" "$VLESS_CONFIG_PATH"
        forbid_init

        require_node_commands() { return 0; }
        service_stop() { forbid "兄弟节点也损坏时不得停止服务"; }
        stop_singbox_config_processes() { forbid "兄弟节点也损坏时不得停止进程"; }
        firewall_prepare_port_transition() { forbid "兄弟节点也损坏时不得修改防火墙"; }

        if delete_vless_reality_node <<< y > "$output" 2>&1; then
            fail "兄弟节点也损坏时不得进入单协议 cleanup 删除"
        fi

        [ -f "$SS_CONFIG_PATH" ] && [ -f "$SS_STATE_FILE" ] &&
            [ -f "$VLESS_CONFIG_PATH" ] && [ -f "$VLESS_STATE_FILE" ] ||
            fail "拒绝含损坏兄弟节点的 cleanup 时必须保留全部节点文件"
        assert_no_forbidden "兄弟节点损坏的 cleanup 拒绝路径发生了系统修改"
    )
}

test_damaged_protocol_cleanup_rolls_back_after_late_failure() {
    (
        local event_log="$TEST_TMP/delete-damaged-rollback.events"
        local output="$TEST_TMP/delete-damaged-rollback.out"
        local ss_config_before ss_state_before vless_config_before vless_state_before

        set_node_paths "$TEST_TMP/delete-damaged-rollback"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files
        printf '%s\n' '{"broken":"restore-exactly"}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"
        ss_config_before="$(cat "$SS_CONFIG_PATH")"
        ss_state_before="$(cat "$SS_STATE_FILE")"
        vless_config_before="$(cat "$VLESS_CONFIG_PATH")"
        vless_state_before="$(cat "$VLESS_STATE_FILE")"
        : > "$event_log"

        require_node_commands() { return 0; }
        service_is_running() { return 1; }
        service_is_enabled() { return 0; }
        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { return 1; }
        firewall_prepare_port_transition() { return 0; }
        firewall_complete_port_transition() { return 0; }
        commit_node_transaction() {
            printf '%s\n' commit-reached >> "$event_log"
            return 1
        }
        firewall_refresh_if_enabled() { return 0; }
        setup_service() { return 0; }
        restart_singbox_cleanly() { return 0; }
        verify_all_node_runtime() { return 0; }
        restore_singbox_service_state() { return 0; }
        is_systemd() { return 1; }
        OS=debian

        if delete_vless_reality_node <<< y > "$output" 2>&1; then
            fail "删除后的事务提交失败时 cleanup 不得报告成功"
        fi

        assert_file_contains "$event_log" '^commit-reached$' \
            "测试必须确认失败发生在目标文件删除之后"
        assert_eq "$ss_config_before" "$(cat "$SS_CONFIG_PATH")" \
            "cleanup 回滚必须恢复健康兄弟节点配置"
        assert_eq "$ss_state_before" "$(cat "$SS_STATE_FILE")" \
            "cleanup 回滚必须恢复健康兄弟节点状态"
        assert_eq "$vless_config_before" "$(cat "$VLESS_CONFIG_PATH")" \
            "cleanup 回滚必须逐字恢复原损坏配置"
        assert_eq "$vless_state_before" "$(cat "$VLESS_STATE_FILE")" \
            "cleanup 回滚必须恢复原目标状态"
        assert_file_contains "$output" '已恢复到删除前状态' \
            "cleanup 回滚完成后必须向用户说明恢复结果"
        assert_file_not_contains "$output" '已恢复到创建前状态'
    )
}

test_cleanup_transaction_recovers_one_sided_damage_after_hard_interruption() {
    (
        local config_before output="$TEST_TMP/cleanup-hard-interruption.out"

        require_root_permission_semantics || return "$?"
        set_node_paths "$TEST_TMP/cleanup-hard-interruption"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        printf '%s\n' '{"broken":"one-sided"}' > "$VLESS_CONFIG_PATH"
        chmod 400 "$VLESS_CONFIG_PATH"
        config_before="$(cat "$VLESS_CONFIG_PATH")"

        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        restore_singbox_service_state() { return 0; }
        firewall_refresh_if_enabled() { return 0; }
        is_systemd() { return 1; }
        OS=debian

        begin_node_transaction cleanup:vless ||
            fail "应能为单边损坏节点建立 cleanup 事务"
        mark_node_transaction_mutated ||
            fail "应能持久化 cleanup 事务的首次修改标记"
        rm -f -- "$VLESS_CONFIG_PATH"

        # 模拟进程被硬中断后由下一次 vpsbox 启动恢复，只依赖落盘事务信息。
        ACTIVE_NODE_BACKUP=""
        # shellcheck disable=SC2034 # 被已 source 的生产恢复函数通过全局状态动态读取。
        ACTIVE_NODE_TRANSACTION_MUTATED=0
        recover_pending_node_transaction > "$output" 2>&1 ||
            fail "下次启动必须能按持久化 cleanup 模式恢复单边损坏节点"

        assert_eq "$config_before" "$(cat "$VLESS_CONFIG_PATH")" \
            "硬中断恢复必须逐字恢复原损坏配置"
        assert_eq 400 "$(stat -c '%a' "$VLESS_CONFIG_PATH")" \
            "cleanup 事务应保留原 0400 权限"
        [ ! -e "$VLESS_STATE_FILE" ] && [ ! -L "$VLESS_STATE_FILE" ] ||
            fail "原本缺失的状态文件在恢复后仍应缺失"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "硬中断恢复不得破坏健康兄弟节点"
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "成功恢复后应清理已完成的事务目录"
        assert_file_contains "$output" '未提交节点事务的节点配置与服务状态已恢复'
    )
}

test_cleanup_recovery_can_replace_safe_permission_damaged_target() {
    (
        local config_before output="$TEST_TMP/cleanup-permission-recovery.out"

        require_root_permission_semantics || return "$?"
        set_node_paths "$TEST_TMP/cleanup-permission-recovery"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        config_before="$(cat "$VLESS_CONFIG_PATH")"
        chmod 644 "$VLESS_CONFIG_PATH"

        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        restore_singbox_service_state() { return 0; }
        firewall_refresh_if_enabled() { return 0; }
        is_systemd() { return 1; }
        OS=debian

        begin_node_transaction cleanup:vless ||
            fail "应能为权限损坏但来源安全的节点建立 cleanup 事务"
        mark_node_transaction_mutated ||
            fail "应能持久化 cleanup 事务的首次修改标记"

        # 模拟写入 mutated 后、真正删除目标文件前被硬中断。
        ACTIVE_NODE_BACKUP=""
        # shellcheck disable=SC2034 # 被已 source 的生产恢复函数通过全局状态动态读取。
        ACTIVE_NODE_TRANSACTION_MUTATED=0
        recover_pending_node_transaction > "$output" 2>&1 ||
            fail "cleanup 恢复必须能安全覆盖原 0644 目标，不能被严格节点权限卡住"

        assert_eq "$config_before" "$(cat "$VLESS_CONFIG_PATH")" \
            "权限损坏目标恢复后内容必须保持不变"
        assert_eq 600 "$(stat -c '%a' "$VLESS_CONFIG_PATH")" \
            "cleanup 备份恢复后应收敛为安全的 0600 权限"
        validate_protocol_node_core vless "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE" ||
            fail "权限损坏目标恢复后必须重新满足节点核心完整性"
        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "权限损坏目标恢复不得破坏健康兄弟节点"
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "权限损坏目标成功恢复后应清理事务目录"
    )
}

test_delete_last_damaged_protocol_stops_and_disables_service() {
    (
        local enabled=1 event_log="$TEST_TMP/delete-last-damaged.events"
        local output="$TEST_TMP/delete-last-damaged.out"

        set_node_paths "$TEST_TMP/delete-last-damaged"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        printf '%s\n' '{"broken":"last-node"}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"
        : > "$event_log"
        forbid_init

        require_node_commands() { return 0; }
        service_is_running() { return 1; }
        service_is_enabled() { [ "$enabled" -eq 1 ]; }
        service_stop() { printf '%s\n' stop >> "$event_log"; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        port_in_use_for_protocols() { forbid "损坏节点不得执行旧端口占用检查"; }
        firewall_prepare_port_transition() { forbid "损坏节点不得删除推测的防火墙端口"; }
        firewall_complete_port_transition() { forbid "cleanup 不得提交防火墙端口事务"; }
        firewall_control_plane_present() { return 1; }
        setup_service() { forbid "删除最后节点后不得重建服务"; }
        restart_singbox_cleanly() { forbid "删除最后节点后不得重启服务"; }
        verify_all_node_runtime() { forbid "删除最后节点后不得验证已删除节点"; }
        service_disable() {
            enabled=0
            printf '%s\n' disable >> "$event_log"
        }

        delete_vless_reality_node <<< y > "$output" 2>&1 ||
            fail "最后一个损坏节点应能安全清理"

        [ ! -e "$VLESS_CONFIG_PATH" ] && [ ! -L "$VLESS_CONFIG_PATH" ] &&
            [ ! -e "$VLESS_STATE_FILE" ] && [ ! -L "$VLESS_STATE_FILE" ] ||
            fail "最后一个损坏节点的固定配置与状态路径都应删除"
        assert_eq 0 "$enabled" "删除最后一个损坏节点后必须禁用开机自启动"
        assert_eq $'stop\ndisable' "$(cat "$event_log")" \
            "删除最后一个损坏节点必须停止服务并禁用自启"
        assert_file_contains "$output" '服务已停止并禁用开机自启动'
        assert_no_forbidden "删除最后一个损坏节点调用了兄弟节点或端口流程"
    )
}

test_view_link_uses_real_files_and_skips_damaged_sibling() {
    (
        local output="$TEST_TMP/view-link-real-sibling.out"

        set_node_paths "$TEST_TMP/view-link-real-sibling"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        printf '%s\n' '{"broken":"link-sibling"}' > "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"

        view_node_link > "$output" 2>&1 ||
            fail "真实文件夹具中损坏兄弟节点不应阻止显示健康链接"

        assert_file_contains "$output" 'VLESS Reality 节点配置.*已跳过该节点链接' \
            "链接页面必须说明已跳过损坏兄弟节点"
        assert_file_contains "$output" '^ Shadowsocks$'
        assert_file_contains "$output" '^ ss://'
        assert_file_not_contains "$output" '^ vless://' \
            "损坏兄弟节点不得生成 VLESS 链接"
    )
}

test_static_node_backup_validation_does_not_execute_singbox() {
    (
        local backup="$TEST_TMP/static-backup-validation/backup"
        forbid_init
        set_node_paths "$TEST_TMP/static-backup-validation/node"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        sing-box() { forbid "静态事务备份校验不得执行 sing-box"; }

        backup_node_files "$backup"
        validate_node_transaction_backup "$backup" ||
            fail "没有 sing-box 时，哈希及配置状态一致的备份应通过静态校验"
        printf '%s\n' tampered >> "$backup/ss-state.env"
        if validate_node_transaction_backup "$backup"; then
            fail "静态校验仍必须拒绝哈希被篡改的备份"
        fi
        assert_no_forbidden "静态事务备份校验执行了 sing-box"
    )
}

test_legacy_uri_snapshot_damage_does_not_block_core_recovery() {
    (
        local backup="$TEST_TMP/legacy-uri-backup/backup"
        local manifest_tmp="$TEST_TMP/legacy-uri-backup/manifest.tmp"
        local source name digest

        set_node_paths "$TEST_TMP/legacy-uri-backup/node"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }

        backup_node_files "$backup"
        for source in "$URI_FILE" "$SS_URI_FILE"; do
            case "$source" in
                "$URI_FILE") name=node-uri.txt ;;
                "$SS_URI_FILE") name=ss-uri.txt ;;
            esac
            cp -- "$source" "$backup/$name"
            chmod 600 "$backup/$name"
            digest="$(sha256sum "$backup/$name" | awk '{print $1}')"
            awk -F'|' -v OFS='|' -v name="$name" -v digest="$digest" '
                $1 == "file" && $2 == name {
                    $3 = "present"
                    $4 = digest
                }
                { print }
            ' "$backup/manifest" > "$manifest_tmp"
            mv -- "$manifest_tmp" "$backup/manifest"
            chmod 600 "$backup/manifest"
        done

        validate_node_transaction_backup "$backup" ||
            fail "v1.0.43 的合法 URI 快照清单应继续兼容"

        printf 'tampered-derived-cache\n' > "$backup/node-uri.txt"
        rm -f "$backup/ss-uri.txt"
        validate_node_transaction_backup "$backup" ||
            fail "派生 URI 快照损坏或丢失不得阻止核心配置恢复"

        awk -F'|' -v OFS='|' '
            $1 == "file" && $2 == "node-uri.txt" { $4 = "invalid-digest" }
            { print }
        ' "$backup/manifest" > "$manifest_tmp"
        mv -- "$manifest_tmp" "$backup/manifest"
        chmod 600 "$backup/manifest"
        if validate_node_transaction_backup "$backup"; then
            fail "旧 URI 清单的结构或摘要字段非法时仍必须拒绝恢复"
        fi
    )
}

test_node_transaction_full_and_static_validation_modes() {
    (
        set_node_paths "$TEST_TMP/transaction-validation-modes"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        sing-box() {
            [ "${1:-}" != check ] || return 1
        }

        begin_node_transaction static ||
            fail "静态事务校验不应依赖 sing-box check"
        [ -f "$NODE_TRANSACTION_DIR/pending" ] ||
            fail "静态事务校验成功后应建立 pending 标记"
        cancel_unmodified_node_transaction ||
            fail "静态事务测试完成后应能清理未修改事务"

        if begin_node_transaction full > "$TEST_TMP/full-transaction-check.out" 2>&1; then
            fail "完整事务校验必须拒绝 sing-box check 失败的备份"
        fi
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "完整事务校验失败后不得保留未生效事务目录"
        assert_file_contains "$TEST_TMP/full-transaction-check.out" '未通过 sing-box 配置检查'
    )
}

test_node_transaction_restores_service_manager_state() {
    (
        local backup="$TEST_TMP/service-manager-state-backup"
        local service_active=1 service_enabled=1 restored_process_requirement=""

        set_node_paths "$TEST_TMP/service-manager-state"
        service_manager_is_active() { [ "$service_active" -eq 1 ]; }
        service_is_enabled() { [ "$service_enabled" -eq 1 ]; }
        # 模拟 active 的自定义/旧 -c 服务：服务管理器可见，但不匹配 vpsbox -C 进程。
        service_is_running() { return 1; }

        backup_node_files "$backup"
        assert_eq 1 "$(cat "$backup/service-running")" \
            "节点事务必须记录服务管理器原本的 active 状态"
        assert_eq 1 "$(cat "$backup/service-enabled")" \
            "节点事务必须记录服务管理器原本的 enabled 状态"

        service_active=0
        service_enabled=0
        service_stop() { service_active=0; }
        stop_singbox_config_processes() { return 0; }
        singbox_config_pids() { return 0; }
        service_enable() { service_enabled=1; }
        service_disable() { service_enabled=0; }
        restart_singbox_cleanly() {
            restored_process_requirement="${1:-}"
            service_active=1
            service_manager_is_active
        }
        is_systemd() { return 1; }
        OS=unknown
        : "$OS"
        repair_node_uri_cache_best_effort() { return 0; }

        restore_node_files "$backup" >/dev/null
        [ "$service_active" -eq 1 ] ||
            fail "节点事务恢复后必须重新激活原 active 服务"
        [ "$service_enabled" -eq 1 ] ||
            fail "节点事务恢复后必须恢复原 enabled 状态"
        assert_eq 0 "$restored_process_requirement" \
            "恢复自定义或旧布局服务时只验证服务管理器 active，不要求匹配 vpsbox -C 进程"
    )
}

test_dual_node_backup_restore_round_trip() {
    (
        local backup="$TEST_TMP/dual-backup"
        set_node_paths "$TEST_TMP/backup-round-trip"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_uri_files

        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        backup_node_files "$backup"

        printf 'broken\n' > "$SS_CONFIG_PATH"
        rm -f "$VLESS_CONFIG_PATH" "$SS_STATE_FILE" "$VLESS_STATE_FILE" \
            "$SS_URI_FILE" "$VLESS_URI_FILE" "$URI_FILE"

        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        is_systemd() { return 1; }
        OS=unknown
        : "$OS"
        service_disable() { return 0; }
        service_is_enabled() { return 1; }
        singbox_installed() { return 1; }

        restore_node_files "$backup" >/dev/null

        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        assert_file_contains "$VLESS_CONFIG_PATH" '"type": "vless"'
        assert_file_contains "$SS_STATE_FILE" '^PROTOCOL=shadowsocks$'
        assert_file_contains "$VLESS_STATE_FILE" '^PROTOCOL=vless-reality$'
        assert_file_contains "$URI_FILE" '^ss://'
    )
}

test_verify_runtime_checks_both_protocols() {
    (
        local checked=""
        service_is_running() { return 0; }
        configured_node_protocols() { printf 'vless,ss\n'; }
        load_protocol_state() {
            if [ "$1" = vless ]; then
                PORT=20002
                REALITY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            else
                PORT=20001
            fi
            : "$PORT" "${REALITY_PRIVATE_KEY:-}"
        }
        wait_for_port_listener() {
            checked="${checked}${1}:$2 "
        }

        verify_all_node_runtime
        assert_eq "20002:tcp 20001:both " "$checked"
    )
}

test_cancel_eof_and_input_interrupt_have_no_mutation() {
    (
        local event_log="$TEST_TMP/cancel-no-mutation.events"
        set_node_paths "$TEST_TMP/cancel-no-mutation"
        : > "$event_log"
        require_valid_node_state_if_present() { return 0; }
        protocol_visible_exists() { return 1; }
        configured_node_ports_csv() { printf '\n'; }
        prompt_node_host() { printf -v "$1" '%s' ss.example.com; }
        choose_node_port() { printf '%s\n' 20001; }
        confirm_default_yes() { return 1; }
        begin_node_transaction() { printf 'transaction\n' >> "$event_log"; }
        install_singbox_if_missing() { printf 'install\n' >> "$event_log"; }
        service_stop() { printf 'stop\n' >> "$event_log"; }
        restart_singbox_cleanly() { printf 'restart\n' >> "$event_log"; }
        firewall_prepare_port_transition() { printf 'firewall\n' >> "$event_log"; }

        create_or_rebuild_node <<< $'\n' >/dev/null
        assert_empty_file "$event_log" "最终取消不得停止服务、安装依赖或刷新防火墙"
    )
    (
        local event_log="$TEST_TMP/eof-no-mutation.events"
        set_node_paths "$TEST_TMP/eof-no-mutation"
        : > "$event_log"
        require_valid_node_state_if_present() { return 0; }
        protocol_visible_exists() { return 1; }
        configured_node_ports_csv() { printf '\n'; }
        prompt_node_host() { printf -v "$1" '%s' ss.example.com; }
        begin_node_transaction() { printf 'transaction\n' >> "$event_log"; }
        service_stop() { printf 'stop\n' >> "$event_log"; }
        firewall_refresh_if_enabled() { printf 'firewall\n' >> "$event_log"; }

        if create_or_rebuild_node </dev/null >/dev/null 2>&1; then
            fail "名称输入遇到 EOF 时应取消创建"
        fi
        assert_empty_file "$event_log" "EOF 不得建立事务、停止服务或刷新防火墙"
    )
    (
        local event_log="$TEST_TMP/interrupt-no-mutation.events"
        set_node_paths "$TEST_TMP/interrupt-no-mutation"
        : > "$event_log"
        require_valid_node_state_if_present() { return 0; }
        protocol_visible_exists() { return 1; }
        configured_node_ports_csv() { printf '\n'; }
        prompt_node_host() { return 130; }
        begin_node_transaction() { printf 'transaction\n' >> "$event_log"; }
        service_stop() { printf 'stop\n' >> "$event_log"; }
        firewall_refresh_if_enabled() { printf 'firewall\n' >> "$event_log"; }

        if create_or_rebuild_node >/dev/null 2>&1; then
            fail "输入阶段中断时应取消创建"
        fi
        assert_empty_file "$event_log" "输入阶段 Ctrl+C 不得建立事务或触发服务、防火墙操作"
    )
}

write_state_lines() {
    local file="$1"
    shift
    printf '%s\n' "$@" > "$file"
    chmod 600 "$file"
    command chown root:root "$file" 2>/dev/null || true
}

test_failed_rollback_must_not_claim_state_was_restored() {
    (
        local out="$TEST_TMP/failed-rollback-message.out"

        rollback_active_node_transaction() { return 1; }
        if fail_after_node_rollback "配置写入失败" "创建前" > "$out" 2>&1; then
            fail "回滚失败时原始操作不得报告成功"
        fi
        assert_file_not_contains "$out" '已恢复到创建前状态' \
            "回滚失败后不得宣称节点已经恢复"
        assert_file_contains "$out" '未能确认完整恢复'

        rollback_active_node_transaction() { return 0; }
        if fail_after_node_rollback "配置写入失败" "创建前" > "$out" 2>&1; then
            fail "操作失败时即使回滚成功也必须返回失败"
        fi
        assert_file_contains "$out" '已恢复到创建前状态'
    )
}

test_node_rollback_firewall_failure_is_partial_success() {
    (
        local output="$TEST_TMP/node-rollback-firewall-warning.out"
        set_node_paths "$TEST_TMP/node-rollback-firewall-warning"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        printf 'broken\n' > "$SS_CONFIG_PATH"

        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        service_disable() { return 0; }
        is_systemd() { return 1; }
        OS=unknown
        : "$OS"
        firewall_refresh_if_enabled() { return 1; }

        rollback_active_node_transaction > "$output" 2>&1 ||
            fail "节点已恢复时，单独的防火墙同步失败不得把节点回滚判成失败"
        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "节点恢复成功后必须清理节点事务目录"
        assert_file_contains "$output" '主机防火墙端口未能同步'
        assert_file_not_contains "$output" '备份已保留'
    )
}

test_node_backup_file_safety_enforces_owner_and_mode() {
    (
        local dir="$TEST_TMP/backup-file-safety" file

        if [ "$DUAL_NODES_REAL_PERMISSIONS" -ne 1 ]; then
            skip "需要真实的 root 属主与 Unix 权限语义"
            return "$SKIP_STATUS"
        fi
        mkdir -p "$dir"
        file="$dir/service-running"
        : > "$file"
        command chown root:root "$file"
        chmod 600 "$file"
        node_backup_file_is_safe "$file" ||
            fail "root 属主且 600 的事务备份文件应被接受"

        chmod 620 "$file"
        if node_backup_file_is_safe "$file"; then
            fail "组可写的事务备份文件必须被拒绝"
        fi
        chmod 602 "$file"
        if node_backup_file_is_safe "$file"; then
            fail "其他用户可写的事务备份文件必须被拒绝"
        fi
        chmod 600 "$file"
        command chown 65534:65534 "$file"
        if node_backup_file_is_safe "$file"; then
            fail "属主不是 root 的事务备份文件必须被拒绝"
        fi
    )
}

test_interrupted_restore_leaves_node_config_dir_usable() {
    (
        local snapshot="$TEST_TMP/interrupted-restore-source"
        set_node_paths "$TEST_TMP/interrupted-restore"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        write_ss_config_fixture "$snapshot" 20009

        node_config_dir_contents_valid ||
            fail "夹具本身必须是一个合法的节点配置目录"
        mv() { return 42; }
        rm() { return 0; }
        if restore_file_atomically_from_snapshot "$snapshot" "$SS_CONFIG_PATH"; then
            fail "替换失败时原子恢复不得报告成功"
        fi
        unset -f mv rm

        node_config_dir_contents_valid ||
            fail "恢复中断后，节点配置目录不得被临时文件顶死"
        assert_file_contains "$SS_CONFIG_PATH" '"listen_port": 20001' \
            "替换失败时必须保留原节点配置"
    )
}

test_atomic_staging_rejects_cross_device_node_directory() {
    (
        local target output="$TEST_TMP/cross-device-staging.out"
        set_node_paths "$TEST_TMP/cross-device-staging"
        mkdir -p "$NODE_CONFIG_DIR"
        target="$SS_CONFIG_PATH"
        stat() {
            case "${*: -1}" in
                "$CONFIG_DIR") printf '101\n' ;;
                "$NODE_CONFIG_DIR") printf '202\n' ;;
                *) command stat "$@" ;;
            esac
        }
        if atomic_staging_dir "$target" > "$output" 2>&1; then
            fail "节点目录跨文件系统时不得声称可以原子替换"
        fi
        assert_file_contains "$output" '不在同一文件系统'
    )
}

test_node_state_last_line_without_newline_is_validated() {
    (
        set_node_paths "$TEST_TMP/state-eof"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        printf '%s' "$(cat "$SS_STATE_FILE")" > "$SS_STATE_FILE"
        assert_eq normal "$(protocol_node_status ss)" '有效末行不能因缺少换行被忽略'
        printf '\nNAME=duplicate' >> "$SS_STATE_FILE"
        assert_eq damaged "$(protocol_node_status ss)" '末行重复键必须拒绝'
    )
}

test_node_config_rejects_multiple_json_documents() {
    (
        set_node_paths "$TEST_TMP/extra-json"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        sed -i '1i{}' "$SS_CONFIG_PATH" "$VLESS_CONFIG_PATH"
        assert_eq damaged "$(protocol_node_status ss)"
        assert_eq damaged "$(protocol_node_status vless)"
        if view_node_link > "$CONFIG_DIR/view.out" 2>&1; then
            fail '多份 JSON 拼接时不得导出链接'
        fi
        assert_file_not_contains "$CONFIG_DIR/view.out" '(ss|vless)://'
    )
}

test_state_file_field_validation_rejects_malformed_values() {
    (
        local dir="$TEST_TMP/state-validation" file case_name
        local -a ss_valid vless_valid line_set

        mkdir -p "$dir"
        file="$dir/state.env"
        ss_valid=(
            'PROTOCOL=shadowsocks'
            'CONFIG_ID=111111111111111111111111'
            'DOMAIN=ss.example.com'
            'NAME=ss-node'
            'PORT=20001'
            'PASSWORD=QUFBQUFBQUFBQUFBQUFBQQ=='
            "METHOD=$SS_METHOD"
        )
        vless_valid=(
            'PROTOCOL=vless-reality'
            'CONFIG_ID=222222222222222222222222'
            'DOMAIN=vless.example.com'
            'NAME=vless-node'
            'PORT=20002'
            'UUID=11111111-2222-4333-8444-555555555555'
            'FLOW=xtls-rprx-vision'
            'REALITY_SERVER_NAME=addons.mozilla.org'
            'REALITY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
            'REALITY_PUBLIC_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'
            'REALITY_SHORT_ID=0123456789abcdef'
            'FINGERPRINT=chrome'
        )

        write_state_lines "$file" "${ss_valid[@]}"
        load_state_file "$file" shadowsocks ||
            fail "合法的 Shadowsocks 状态文件必须被接受"
        assert_eq 20001 "$PORT" "接受后必须发布端口"
        write_state_lines "$file" "${vless_valid[@]}"
        load_state_file "$file" vless-reality ||
            fail "合法的 VLESS Reality 状态文件必须被接受"
        assert_eq addons.mozilla.org "$REALITY_SERVER_NAME" "接受后必须发布 Reality 域名"

        reject_ss() {
            case_name="$1"
            shift
            line_set=("${ss_valid[@]}")
            write_state_lines "$file" "${line_set[@]/$1/$2}"
            if load_state_file "$file" shadowsocks; then
                fail "Shadowsocks 状态校验必须拒绝：$case_name"
            fi
        }
        reject_vless() {
            case_name="$1"
            shift
            line_set=("${vless_valid[@]}")
            write_state_lines "$file" "${line_set[@]/$1/$2}"
            if load_state_file "$file" vless-reality; then
                fail "VLESS Reality 状态校验必须拒绝：$case_name"
            fi
        }

        reject_ss '端口超出范围' 'PORT=20001' 'PORT=999999'
        reject_ss '端口为零' 'PORT=20001' 'PORT=0'
        reject_ss '端口非数字' 'PORT=20001' 'PORT=abc'
        reject_ss '域名非法' 'DOMAIN=ss.example.com' 'DOMAIN=bad host'
        reject_ss '名称含非法字符' 'NAME=ss-node' 'NAME=ss node;rm'
        reject_ss 'CONFIG_ID 过短' 'CONFIG_ID=111111111111111111111111' 'CONFIG_ID=1111'
        reject_ss 'CONFIG_ID 非十六进制' 'CONFIG_ID=111111111111111111111111' 'CONFIG_ID=zzzzzzzzzzzzzzzzzzzzzzzz'
        reject_ss '密码含非法字符' 'PASSWORD=QUFBQUFBQUFBQUFBQUFBQQ==' 'PASSWORD=abc$(id)'
        reject_ss '加密方式不受支持' "METHOD=$SS_METHOD" 'METHOD=rc4-md5'
        reject_vless 'UUID 格式错误' 'UUID=11111111-2222-4333-8444-555555555555' 'UUID=not-a-uuid'
        reject_vless 'flow 不受支持' 'FLOW=xtls-rprx-vision' 'FLOW=none'
        reject_vless 'Reality 域名非法' 'REALITY_SERVER_NAME=addons.mozilla.org' 'REALITY_SERVER_NAME=-bad-'
        reject_vless 'Reality 私钥格式错误' \
            'REALITY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' 'REALITY_PRIVATE_KEY=short'
        reject_vless 'Reality 公钥格式错误' \
            'REALITY_PUBLIC_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB' 'REALITY_PUBLIC_KEY=short'
        reject_vless 'Reality short_id 格式错误' \
            'REALITY_SHORT_ID=0123456789abcdef' 'REALITY_SHORT_ID=xyz'
        reject_vless 'fingerprint 不受支持' 'FINGERPRINT=chrome' 'FINGERPRINT=firefox'

        write_state_lines "$file" "${ss_valid[@]}"
        if load_state_file "$file" vless-reality; then
            fail "状态校验必须拒绝：协议与期望不符"
        fi
        write_state_lines "$file" "${ss_valid[@]}" 'EXTRA=1'
        if load_state_file "$file" shadowsocks; then
            fail "状态校验必须拒绝：出现未知键"
        fi
        write_state_lines "$file" "${ss_valid[@]}" 'PORT=20002'
        if load_state_file "$file" shadowsocks; then
            fail "状态校验必须拒绝：同一个键出现两次"
        fi

        write_state_lines "$file" "${ss_valid[@]/PORT=20001/PORT=020001}"
        load_state_file "$file" shadowsocks ||
            fail "历史状态文件中的前导零端口必须继续被接受"
        assert_eq 20001 "$(normalize_port_decimal "$PORT")" \
            "前导零端口必须规范化为相同十进制值"
    )
}

test_firewall_sync_failure_does_not_block_node_transaction_completion() {
    (
        local output="$TEST_TMP/firewall-not-blocking.out"
        local order_log="$TEST_TMP/firewall-not-blocking.order"
        set_node_paths "$TEST_TMP/firewall-not-blocking"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }

        begin_node_transaction
        mark_node_transaction_mutated
        printf 'broken\n' > "$SS_CONFIG_PATH"
        rm -f "$SS_STATE_FILE" "$URI_FILE" "$SS_URI_FILE"
        ACTIVE_NODE_BACKUP=""

        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        service_disable() { return 0; }
        is_systemd() { return 1; }
        OS=unknown
        : "$OS"
        : > "$order_log"
        firewall_refresh_if_enabled() {
            [ -d "$NODE_TRANSACTION_DIR" ] || printf '%s\n' missing-transaction >> "$order_log"
            printf '%s\n' firewall-refresh >> "$order_log"
            return 1
        }

        recover_pending_node_transaction > "$output" 2>&1 ||
            fail "节点文件已恢复时，防火墙同步失败不得阻断节点事务"
        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        assert_file_contains "$SS_STATE_FILE" '^PROTOCOL=shadowsocks$'
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "节点已恢复后必须清理事务目录"
        assert_file_not_contains "$order_log" '^missing-transaction$' \
            "防火墙刷新完成前必须保留 pending 事务，以便硬中断后重试"
        assert_file_contains "$output" '主机防火墙端口未能同步'
        assert_file_not_contains "$output" '已完整恢复'
    )
}

test_unrecovered_pending_transaction_blocks_new_operation() {
    (
        local output="$TEST_TMP/pending-blocks-new.out"
        set_node_paths "$TEST_TMP/pending-blocks-new"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }

        begin_node_transaction || fail "首次节点事务应能建立"
        mark_node_transaction_mutated
        printf 'broken\n' > "$SS_CONFIG_PATH"
        ACTIVE_NODE_BACKUP=""

        if begin_node_transaction > "$output" 2>&1; then
            fail "存在未恢复的 pending 事务时不得开始新操作"
        fi
        assert_file_contains "$output" '尚未恢复的节点事务'
        [ -f "$NODE_TRANSACTION_DIR/pending" ] ||
            fail "被拒绝的新操作不得清除 pending 标记"
        assert_file_contains \
            "$NODE_TRANSACTION_BACKUP/vpsbox.d/${SS_CONFIG_PATH##*/}" \
            '"type": "shadowsocks"' \
            "被拒绝的新操作不得覆盖改动前的备份"
    )
}

test_pending_node_rollback_blocks_service_changes() {
    (
        local output="$TEST_TMP/pending-actions.out" action running=1
        local SINGBOX_UPDATE_TRANSACTION_DIR="$TEST_TMP/pending-actions/vpsbox-state/singbox-update"
        OS=unknown
        is_systemd() { return 1; }
        setup_node_commit_case pending-actions
        service_manager_is_active() { [ "$running" = 1 ]; }
        service_stop() { return 1; }
        stop_singbox_config_processes() { :; }
        singbox_config_pids() { :; }
        run_menu_action fail_after_node_rollback '测试失败' '操作前' > "$output" 2>&1
        assert_file_contains "$output" '未能确认完整恢复'
        assert_eq '' "$ACTIVE_NODE_BACKUP"

        forbid_init
        ensure_node_runtime_commands() { forbid '节点未恢复时不得准备启动依赖'; }
        prepare_singbox_update_inputs() { forbid '节点未恢复时不得准备更新'; }
        prepare_vpsbox_update_candidate() { forbid '节点未恢复时不得准备自更新'; }
        create_ssh_restore_snapshot() { forbid '节点未恢复时不得开始 SSH 事务'; }
        if begin_ssh_runtime_transaction 22 1 > "$output" 2>&1; then fail '节点未恢复时不得修改 SSH'; fi
        assert_file_contains "$output" '尚未恢复的节点事务'
        for action in start_service_action restart_service_action update_singbox update_vpsbox uninstall_all \
            firewall_settle_pending_port_transition; do
            if "$action" </dev/null > "$output" 2>&1; then fail "节点未恢复时不得执行 $action"; fi
            assert_file_contains "$output" '尚未恢复的节点事务'
        done
        assert_no_forbidden
        service_stop() { running=0; }
        stop_service_action > "$output" 2>&1
        assert_eq 0 "$running"
        assert_file_contains "$output" '节点事务.*可能重新启动'
        assert_eq 20099 "$(configured_node_ports_csv)"
        [ -f "$NODE_TRANSACTION_DIR/pending" ] || fail '紧急停服不得清理节点事务'

        service_disable() { :; }
        firewall_refresh_if_enabled() { :; }
        recover_pending_node_transaction > "$output" 2>&1
        assert_eq 20001 "$(configured_node_ports_csv)"
        firewall_settle_pending_port_transition
        prepare_vpsbox_update_candidate() { return 2; }
        update_vpsbox
        uninstall_all </dev/null > "$output" 2>&1
        assert_file_contains "$output" '已取消卸载'
    )
}

test_pending_transaction_recovers_after_hard_interruption() {
    (
        set_node_paths "$TEST_TMP/pending-recovery"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }

        begin_node_transaction
        mark_node_transaction_mutated
        printf 'broken\n' > "$SS_CONFIG_PATH"
        rm -f "$SS_STATE_FILE" "$URI_FILE" "$SS_URI_FILE"
        ACTIVE_NODE_BACKUP=""

        service_stop() { return 0; }
        stop_singbox_config_processes() { return 0; }
        service_manager_is_active() { return 1; }
        singbox_config_pids() { return 0; }
        service_disable() { return 0; }
        service_is_enabled() { return 1; }
        firewall_refresh_if_enabled() { return 0; }
        is_systemd() { return 1; }
        OS=unknown

        recover_pending_node_transaction >/dev/null

        assert_file_contains "$SS_STATE_FILE" '^CONFIG_ID=111111111111111111111111$'
        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        assert_file_contains "$URI_FILE" '^ss://'
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail "恢复完成后应清理 pending 事务"
    )
}

test_pending_port_recovery_blocks_update_and_uninstall() {
    local action pending output="$TEST_TMP/port-recovery.out"
    local SINGBOX_UPDATE_TRANSACTION_DIR="$TEST_TMP/port-recovery/update"
    set_node_paths "$TEST_TMP/port-recovery"
    forbid_init
    prepare_vpsbox_update_candidate() { forbid '端口恢复前不得切换脚本'; }
    for pending in ssh firewall; do
        ACTIVE_SSH_TRANSACTION_DIR=''
        ACTIVE_FIREWALL_TRANSITION_DIR=''
        case "$pending" in
            ssh) ACTIVE_SSH_TRANSACTION_DIR="$TEST_TMP/ssh-snapshot" ;;
            firewall) ACTIVE_FIREWALL_TRANSITION_DIR="$TEST_TMP/firewall-snapshot" ;;
        esac
        for action in update_vpsbox uninstall_all; do
            if "$action" </dev/null > "$output" 2>&1; then fail "$pending 恢复前不得执行 $action"; fi
            assert_file_contains "$output" '主机防火墙菜单恢复'
            assert_eq "$TEST_TMP/$pending-snapshot" "$ACTIVE_SSH_TRANSACTION_DIR$ACTIVE_FIREWALL_TRANSITION_DIR"
        done
    done
    assert_no_forbidden
}

test_absent_backup_entry_removes_target_and_invalid_entry_is_rejected() {
    (
        local backup_dir target

        backup_dir="$TEST_TMP/restore-entry-status/backup"
        target="$TEST_TMP/restore-entry-status/target"
        mkdir -p "$backup_dir"
        printf 'current\n' > "$target"
        node_backup_entry_is_present() { return 1; }

        restore_node_file_from_backup "$backup_dir" absent "$backup_dir/unused" "$target"
        [ ! -e "$target" ] || fail "备份清单标记 absent 时应删除当前目标文件"

        printf 'current\n' > "$target"
        node_backup_entry_is_present() { return 2; }
        if restore_node_file_from_backup "$backup_dir" invalid "$backup_dir/unused" "$target"; then
            fail "备份清单条目无效时不得继续恢复"
        fi
        assert_file_contains "$target" '^current$' "条目无效时不得删除当前目标文件"
    )
}

test_absent_node_directory_backup_removes_dangling_link() {
    (
        local base="$TEST_TMP/restore-dangling-node-dir" backup_dir missing

        require_real_symlink directory || return "$?"
        set_node_paths "$base"
        backup_dir="$base/backup"
        missing="$base/missing-vpsbox.d"
        mkdir -p "$backup_dir" "$(dirname "$NODE_CONFIG_DIR")"
        : > "$backup_dir/manifest"
        ln -s "$missing" "$NODE_CONFIG_DIR"
        node_backup_entry_is_present() { return 1; }

        restore_node_config_dir_from_backup "$backup_dir" full

        [ ! -e "$NODE_CONFIG_DIR" ] && [ ! -L "$NODE_CONFIG_DIR" ] ||
            fail "原目录不存在时，回滚必须移除事务期间出现的悬空节点目录链接"
        [ ! -e "$missing" ] || fail "回滚不得创建悬空链接原本指向的目录"
    )
}

test_unmodified_pending_transaction_is_discarded_without_service_stop() {
    (
        forbid_init
        set_node_paths "$TEST_TMP/pending-unmodified"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        ACTIVE_NODE_BACKUP=""
        service_stop() { forbid "尚未修改节点文件时不得停止 sing-box"; }

        recover_pending_node_transaction >/dev/null

        assert_file_contains "$SS_CONFIG_PATH" '"type": "shadowsocks"'
        [ ! -e "$NODE_TRANSACTION_DIR" ] ||
            fail "没有 mutated 标记的 pending 事务应直接清理"
        assert_no_forbidden "未修改的 pending 事务停止了 sing-box"
    )
}

test_corrupted_node_backup_is_rejected_before_overwrite() {
    (
        forbid_init
        set_node_paths "$TEST_TMP/pending-corrupt"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        printf '%s\n' tampered >> "$NODE_TRANSACTION_BACKUP/ss-state.env"
        printf '%s\n' current-live > "$SS_CONFIG_PATH"
        ACTIVE_NODE_BACKUP=""
        service_stop() { forbid "备份校验失败时不得停止或覆盖现有服务"; }

        if recover_pending_node_transaction >/dev/null 2>&1; then
            fail "哈希损坏的节点备份不得自动恢复"
        fi
        assert_file_contains "$SS_CONFIG_PATH" '^current-live$'
        [ -d "$NODE_TRANSACTION_BACKUP" ] ||
            fail "损坏的事务备份必须保留供人工处理"
        assert_no_forbidden "损坏备份校验失败后停止了现有服务"
    )
}

test_failed_recovery_keeps_transaction_backup() {
    (
        set_node_paths "$TEST_TMP/pending-stop-failure"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        printf 'broken\n' > "$SS_CONFIG_PATH"
        ACTIVE_NODE_BACKUP=""

        service_stop() { return 1; }
        stop_singbox_config_processes() { return 1; }
        service_manager_is_active() { return 0; }
        singbox_config_pids() { printf '%s\n' 1234; }

        if recover_pending_node_transaction > "$TEST_TMP/pending-stop-failure.out" 2>&1; then
            fail "服务或残留进程未停止时恢复不得成功"
        fi
        [ -f "$NODE_TRANSACTION_DIR/pending" ] ||
            fail "恢复失败后必须保留 pending 标记"
        [ -d "$NODE_TRANSACTION_BACKUP" ] ||
            fail "恢复失败后必须保留节点备份"
        assert_file_contains "$SS_CONFIG_PATH" '^broken$' \
            "停止失败时不得开始覆盖现有文件"
    )
}

test_committed_transaction_is_not_rolled_back() {
    (
        forbid_init
        set_node_paths "$TEST_TMP/committed-recovery"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        printf 'committed-new-state\n' > "$SS_CONFIG_PATH"
        : > "$NODE_TRANSACTION_DIR/committed"
        chmod 600 "$NODE_TRANSACTION_DIR/committed"
        # shellcheck disable=SC2034 # 被被测的事务恢复函数动态读取。
        ACTIVE_NODE_BACKUP=""
        service_stop() { forbid "committed 事务不得触发操作前状态恢复"; }

        recover_pending_node_transaction >/dev/null

        assert_file_contains "$SS_CONFIG_PATH" '^committed-new-state$'
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail "committed 残留事务应只清理目录"
        assert_no_forbidden "committed 事务触发了操作前状态恢复"
    )
}

test_node_commit_cleanup_sync_failure_keeps_committed_state() {
    (
        local sync_calls=0

        forbid_init
        set_node_paths "$TEST_TMP/committed-cleanup-sync-failure"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        printf 'committed-new-state\n' > "$SS_CONFIG_PATH"
        sync_node_transaction_store() {
            sync_calls=$((sync_calls + 1))
            [ "$sync_calls" -ne 3 ]
        }
        service_stop() { forbid "committed 后的清理同步失败不得触发节点回滚"; }

        commit_node_transaction >/dev/null ||
            fail "committed 已持久化后，清理同步失败不得把提交改判为失败"
        assert_eq "" "$ACTIVE_NODE_BACKUP" "提交点后必须立即清除活动事务句柄"
        assert_eq 0 "$ACTIVE_NODE_TRANSACTION_MUTATED" "提交点后必须清除 mutated 运行状态"
        [ -f "$NODE_TRANSACTION_DIR/committed" ] ||
            fail "清理同步失败时应保留 committed 事务供启动清理"
        [ ! -e "$NODE_TRANSACTION_DIR/pending" ] ||
            fail "清理同步失败发生前 pending 应已删除"

        recover_pending_node_transaction >/dev/null

        assert_file_contains "$SS_CONFIG_PATH" '^committed-new-state$'
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail "启动恢复应只清理 committed 残留目录"
        assert_no_forbidden "committed 后的清理同步失败触发了节点回滚"
    )
}

test_node_commit_pending_cleanup_failure_keeps_committed_state() {
    (
        forbid_init
        set_node_paths "$TEST_TMP/committed-pending-cleanup-failure"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        printf 'committed-new-state\n' > "$SS_CONFIG_PATH"
        rm() {
            if [ "$#" -eq 3 ] && [ "$1" = -f ] && [ "$2" = -- ] &&
                [ "$3" = "$NODE_TRANSACTION_DIR/pending" ]; then
                return 42
            fi
            command rm "$@"
        }
        service_stop() { forbid "committed 后 pending 清理失败不得触发节点回滚"; }

        commit_node_transaction >/dev/null ||
            fail "committed 已持久化后，pending 清理失败不得把提交改判为失败"
        assert_eq "" "$ACTIVE_NODE_BACKUP" "提交点后必须立即清除活动事务句柄"
        [ -f "$NODE_TRANSACTION_DIR/committed" ] || fail "必须保留 committed 标记"
        [ -f "$NODE_TRANSACTION_DIR/pending" ] || fail "失败的 pending 清理应保留原标记"
        uninstall_all </dev/null > "$TEST_TMP/committed-cancel.out" 2>&1
        assert_file_contains "$TEST_TMP/committed-cancel.out" '已取消卸载' '已提交的清理残留不得阻止进入卸载确认'

        recover_pending_node_transaction >/dev/null

        assert_file_contains "$SS_CONFIG_PATH" '^committed-new-state$'
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail "启动恢复应清理 committed 残留目录"
        assert_no_forbidden "committed 后 pending 清理失败触发了节点回滚"
    )
}

test_node_commit_marker_sync_failure_keeps_active_transaction() {
    (
        set_node_paths "$TEST_TMP/commit-marker-sync-failure"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        service_is_running() { return 1; }
        service_is_enabled() { return 1; }
        begin_node_transaction
        mark_node_transaction_mutated
        sync_node_transaction_store() { return 42; }

        if commit_node_transaction >/dev/null 2>&1; then
            fail "committed 标记未持久化时事务提交必须失败"
        fi
        assert_eq "$NODE_TRANSACTION_DIR" "$ACTIVE_NODE_BACKUP" \
            "越过提交点前失败必须保留活动事务供调用者回滚"
        [ -f "$NODE_TRANSACTION_DIR/pending" ] || fail "提交点前失败必须保留 pending 标记"
        [ ! -e "$NODE_TRANSACTION_DIR/committed" ] || fail "准备同步失败不得留下正式提交标记"
    )
}

setup_node_commit_case() {
    set_node_paths "$TEST_TMP/$1"
    mkdir -p "$NODE_CONFIG_DIR"
    write_ss_config_fixture "$SS_CONFIG_PATH"
    write_ss_state_fixture "$SS_STATE_FILE"
    service_manager_is_active() { return 1; }
    service_is_enabled() { return 1; }
    begin_node_transaction
    mark_node_transaction_mutated
    write_ss_config_fixture "$SS_CONFIG_PATH" 20099
    write_ss_state_fixture "$SS_STATE_FILE" 20099
}

setup_node_firewall_case() {
    setup_node_commit_case "$1"
    nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$FIREWALL_CONFIG"; }
    RUNTIME_DIR="$TEST_TMP/$1/run"
    FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
    FIREWALL_ROLLBACK_DIR="$RUNTIME_DIR/rollbacks"
    mkdir -p "$RUNTIME_DIR"
    prepare_runtime_dir() { :; }
    ssh_effective_ports_csv() { echo 22; }
    ssh_listening_ports_csv() { echo 22; }
    firewall_active_config_ready_for_sync() { :; }
    # shellcheck disable=SC2034 # 受管端口和额外端口由脚本的 firewall_sync_target_ports 读取。
    firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
    # shellcheck disable=SC2034 # 由测试指定节点恢复前后的端口。
    firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP="$managed_port"; FW_NODE_UDP="$managed_port"; }
    firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
    firewall_install_managed_file() { cp "$1" "$2"; }
    firewall_apply_config_file() { :; }
    restore_node_files() { :; }
}

test_node_firewall_snapshot_follows_commit_boundary() {
    local outcome
    for outcome in failed committed; do
        (
            local managed_port=20099
            setup_node_firewall_case "firewall-$outcome"
            FW_ALLOWED_TCP=22,8081,20001
            FW_ALLOWED_UDP=20001
            firewall_write_config "$FIREWALL_CONFIG"
            firewall_refresh_if_enabled() { fail '有端口快照时不得全量刷新'; }
            firewall_prepare_port_transition 20099 20099 20001 20001
            firewall_complete_port_transition
            assert_eq '22,8081,20099' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
            if [ "$outcome" = failed ]; then
                sync_node_transaction_store() { return 1; }
                if commit_node_transaction; then fail '提交前同步故障应阻止提交'; fi
                rollback_active_node_transaction
                assert_eq "$FW_ALLOWED_TCP" "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
                assert_eq "$FW_ALLOWED_UDP" "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
            else
                commit_node_transaction
                firewall_abort_port_transition
                assert_eq '22,8081,20099' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
            fi
            assert_eq '' "$ACTIVE_FIREWALL_TRANSITION_DIR"
        )
    done
}

test_node_finalization_leaves_ssh_snapshot_untouched() {
    local outcome
    for outcome in commit rollback; do
        (
            local snapshot
            setup_node_firewall_case "ssh-owner-$outcome"
            create_ssh_restore_snapshot() { fail '节点事务未结束时不能开始 SSH 切换'; }
            if begin_ssh_runtime_transaction 22 1 2>/dev/null; then fail 'SSH 和节点事务不应重叠'; fi
            # 直接构造旧的重叠状态，验证即使绕过入口，节点收尾也不会消费 SSH 的快照。
            snapshot="$RUNTIME_DIR/firewall-transition.ssh"
            mkdir "$snapshot"
            echo original > "$snapshot/firewall.nft"
            ACTIVE_SSH_FIREWALL_TRANSITION=1
            ACTIVE_FIREWALL_TRANSITION_DIR="$snapshot"
            firewall_refresh_if_enabled() { fail 'SSH 待恢复时不能重建防火墙'; }
            case "$outcome" in
                commit) commit_node_transaction ;;
                rollback) rollback_active_node_transaction ;;
            esac
            assert_eq 1 "$ACTIVE_SSH_FIREWALL_TRANSITION"
            assert_eq "$snapshot" "$ACTIVE_FIREWALL_TRANSITION_DIR"
            assert_eq original "$(cat "$snapshot/firewall.nft")"
            [ ! -e "$FIREWALL_CONFIG" ] || fail '节点事务不能把 SSH 快照安装到正式路径'
        )
    done
}

test_node_port_ownership_uses_recovered_rules() {
    (
        local managed_port=20001
        setup_node_firewall_case pending-add
        mkdir -p "$FIREWALL_ROLLBACK_DIR"
        FW_ALLOWED_TCP=22,20001,20099
        FW_ALLOWED_UDP=20001
        firewall_write_config "$FIREWALL_CONFIG"
        firewall_recover_pending_rollbacks() {
            FW_ALLOWED_TCP=22,20001
            firewall_write_config "$FIREWALL_CONFIG"
        }
        mark_node_transaction_mutated ports 20099 20099
        assert_eq 'ports:20099:20099' "$(cat "$NODE_TRANSACTION_DIR/mutated")" \
            '已撤销的 TCP 端口不能计入节点操作前的放行'
        firewall_prepare_port_transition 20099 20099 20001 20001
        rollback_active_node_transaction
        assert_eq '22,20001' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq '20001' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
    )
}

test_rejected_node_preparation_skips_firewall_refresh() {
    local action
    for action in create delete installed mark_failure; do
        (
            set_node_paths "$TEST_TMP/rejected-$action"
            RUNTIME_DIR="$TEST_TMP/rejected-$action/run"
            FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
            FIREWALL_ROLLBACK_DIR="$RUNTIME_DIR/rollbacks"
            mkdir -p "$RUNTIME_DIR"
            service_manager_is_active() { return 0; }
            service_is_enabled() { return 0; }
            restore_node_files() { : > "$RUNTIME_DIR/restored"; }
            firewall_prepare_port_transition() { return 1; }
            firewall_refresh_if_enabled() { : > "$RUNTIME_DIR/refreshed"; }
            if [ "$action" = delete ]; then
                if prepare_node_deletion_transaction full 0 20001 20001; then fail '删除应失败'; fi
            else
                begin_node_transaction
                if [ "$action" = installed ]; then
                    # 首次安装在端口预检之前已写入服务文件，需要恢复原状态。
                    ensure_node_dependencies() { :; }
                    singbox_installed() { return 1; }
                    install_singbox_if_missing() { :; }
                    install_singbox_for_node_transaction
                fi
                if [ "$action" = mark_failure ]; then
                    sync_node_transaction_store() { return 1; }
                fi
                if publish_and_accept_node_creation ss SS 20099 20099 20001 20001; then fail '创建应失败'; fi
            fi
            if [ "$action" = installed ]; then
                [ -f "$RUNTIME_DIR/restored" ] || fail '首次安装后必须恢复服务文件'
            else
                [ ! -e "$RUNTIME_DIR/restored" ] || fail "$action 在节点未修改时不得触发停服恢复"
            fi
            [ ! -e "$RUNTIME_DIR/refreshed" ] || fail "$action 准备失败后不应再次同步防火墙"
            [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '节点准备失败应结束本次节点事务'
        )
    done
}

test_interrupted_node_change_only_removes_new_ports() {
    (
        local managed_port=20001
        setup_node_firewall_case interrupted-ports
        FW_ALLOWED_TCP=22,8081,20001,20099
        FW_ALLOWED_UDP=20001
        firewall_write_config "$FIREWALL_CONFIG"
        mark_node_transaction_mutated ports 20099 20099
        # 同号 TCP 原先已放行，只有 UDP 是这次新增。模拟新进程仅持有磁盘事务。
        FW_ALLOWED_TCP=22,8081,20099
        FW_ALLOWED_UDP=20099
        firewall_write_config "$FIREWALL_CONFIG"
        ACTIVE_NODE_BACKUP=""
        ACTIVE_NODE_TRANSACTION_MUTATED=0
        firewall_detect_public_listeners() { fail '中断恢复不能重扫公网端口'; }
        recover_pending_node_transaction
        assert_eq '22,8081,20001,20099' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq '20001' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
        # 旧版空标记没有端口归属信息，不猜测删除。
        mkdir -p "$NODE_TRANSACTION_DIR"
        : > "$NODE_TRANSACTION_DIR/mutated"
        restore_node_firewall_ports
        assert_eq '22,8081,20001,20099' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
    )
}

test_node_commit_preparation_failures_do_not_publish_marker() {
    local fault
    for fault in mktemp chown chmod sync publish cleanup; do
        (
            setup_node_commit_case "commit-prepare-$fault"
            mktemp() {
                if [ "$fault" = mktemp ] && [[ "${1:-}" == "$NODE_TRANSACTION_DIR"/.committed.* ]]; then return 42; fi
                command mktemp "$@"
            }
            chown() {
                if [[ "${*: -1}" == "$NODE_TRANSACTION_DIR"/.committed.* ]] &&
                    { [ "$fault" = chown ] || [ "$fault" = cleanup ]; }; then return 42; fi
                command chown "$@"
            }
            chmod() {
                if [ "$fault" = chmod ] && [[ "${*: -1}" == "$NODE_TRANSACTION_DIR"/.committed.* ]]; then return 42; fi
                command chmod "$@"
            }
            sync_node_transaction_store() { [ "$fault" != sync ]; }
            mv() {
                if [ "$fault" = publish ] && [ "${*: -1}" = "$NODE_TRANSACTION_DIR/committed" ]; then return 42; fi
                command mv "$@"
            }
            rm() {
                if [ "$fault" = cleanup ] && [[ "${*: -1}" == "$NODE_TRANSACTION_DIR"/.committed.* ]]; then return 42; fi
                command rm "$@"
            }
            if commit_node_transaction > "$CONFIG_DIR/commit-output" 2>&1; then fail "提交准备 $fault 失败不得成功"; fi
            [ ! -e "$NODE_TRANSACTION_DIR/committed" ] && [ ! -L "$NODE_TRANSACTION_DIR/committed" ] ||
                fail "提交准备 $fault 失败留下了正式提交标记"
            assert_eq "$NODE_TRANSACTION_DIR" "$ACTIVE_NODE_BACKUP"
            [ -f "$NODE_TRANSACTION_DIR/pending" ] && [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '必须保留恢复材料'
            if [ "$fault" = cleanup ]; then
                [ -n "$(find "$NODE_TRANSACTION_DIR" -maxdepth 1 -name '.committed.*' -print)" ] || fail '本例必须留下未发布准备文件'
            fi
        )
    done
}

test_node_commit_uses_publication_postcondition() {
    local result
    for result in error-after-publish success-without-publish; do
        (
            setup_node_commit_case "commit-result-$result"
            mv() {
                if [ "${*: -1}" = "$NODE_TRANSACTION_DIR/committed" ]; then
                    [ "$result" != success-without-publish ] || return 0
                    command mv "$@" || return "$?"
                    return 42
                fi
                command mv "$@"
            }
            local status=0
            commit_node_transaction > "$CONFIG_DIR/commit-output" 2>&1 || status=$?
            if [ "$result" = error-after-publish ]; then
                assert_eq 0 "$status" '正式标记已发布时不得误触发回滚'
                assert_eq '' "$ACTIVE_NODE_BACKUP"
                [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '已提交事务应完成清理'
            else
                [ "$status" -ne 0 ] || fail '没有发布标记时不得把命令成功当成提交成功'
                assert_eq "$NODE_TRANSACTION_DIR" "$ACTIVE_NODE_BACKUP"
                [ -f "$NODE_TRANSACTION_DIR/pending" ] && [ ! -e "$NODE_TRANSACTION_DIR/committed" ] || fail '未发布时应保持待恢复'
            fi
        )
    done
}

test_node_commit_marker_flush_failure_retains_committed_material() {
    (
        setup_node_commit_case commit-published-sync-failure
        forbid_init
        local sync_calls=0
        sync_node_transaction_store() {
            sync_calls=$((sync_calls + 1))
            [ "$sync_calls" -eq 1 ]
        }
        restore_node_files() { forbid '已发布标记后的同步失败不得回滚'; }
        commit_node_transaction > "$CONFIG_DIR/commit-output" 2>&1 || fail '提交点后同步失败不能反转提交'
        assert_eq '' "$ACTIVE_NODE_BACKUP"
        [ -f "$NODE_TRANSACTION_DIR/committed" ] && [ -f "$NODE_TRANSACTION_DIR/pending" ] &&
            [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '标记同步未确认时必须保留全部事务材料'
        recover_pending_node_transaction
        load_protocol_state ss
        assert_eq 20099 "$PORT"
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '后续恢复只应清理已提交材料'
        assert_no_forbidden
    )
}

test_node_commit_directory_cleanup_failure_is_retryable() {
    (
        setup_node_commit_case commit-directory-cleanup
        rm() {
            if [ "$*" = "-rf -- $NODE_TRANSACTION_DIR" ]; then return 42; fi
            command rm "$@"
        }
        commit_node_transaction > "$CONFIG_DIR/commit-output" 2>&1 || fail '目录清理失败不能反转提交'
        assert_eq '' "$ACTIVE_NODE_BACKUP"
        [ -f "$NODE_TRANSACTION_DIR/committed" ] && [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '清理失败应留下材料'
        if recover_pending_node_transaction; then fail '仍无法清理时不得谎报恢复完成'; fi
        [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '清理失败不得丢失备份'
        unset -f rm
        recover_pending_node_transaction
        load_protocol_state ss
        assert_eq 20099 "$PORT"
        [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '恢复清理应可重试'
    )
}

test_node_rollback_entrypoints_preserve_published_state() {
    local entry
    for entry in rollback_active_node_transaction rollback_node_files_transaction cleanup_vpsbox_runtime_host_transactions fail_after_node_rollback; do
        (
            setup_node_commit_case "commit-rollback-guard-$entry"
            forbid_init
            : > "$NODE_TRANSACTION_DIR/committed"
            chmod 600 "$NODE_TRANSACTION_DIR/committed"
            restore_node_files() { forbid '已发布事务不得恢复旧文件'; }
            service_stop() { forbid '已发布事务不得停止服务'; }
            cleanup_active_bounded_command() { :; }
            rollback_active_singbox_update() { :; }
            firewall_abort_port_transition() { :; }
            if [ "$entry" = fail_after_node_rollback ]; then
                if fail_after_node_rollback '测试异常' '操作前' > "$CONFIG_DIR/output" 2>&1; then fail '失败处理必须返回非零'; fi
                assert_file_contains "$CONFIG_DIR/output" '已提交'
                assert_file_not_contains "$CONFIG_DIR/output" '已恢复到'
            else
                "$entry" "$NODE_TRANSACTION_DIR"
            fi
            assert_eq '' "$ACTIVE_NODE_BACKUP"
            load_protocol_state ss
            assert_eq 20099 "$PORT"
            assert_no_forbidden
        )
    done
}

test_node_commit_unsafe_marker_preserves_backup() {
    require_root_permission_semantics || return "$?"
    local kind entry
    for kind in directory symlink dangling writable; do
        (
            setup_node_commit_case "commit-unsafe-$kind"
            forbid_init
            case "$kind" in
                directory) mkdir "$NODE_TRANSACTION_DIR/committed" ;;
                symlink|dangling)
                    require_real_symlink file || return "$?"
                    [ "$kind" != symlink ] || : > "$CONFIG_DIR/marker-target"
                    ln -s "$CONFIG_DIR/marker-target" "$NODE_TRANSACTION_DIR/committed"
                    ;;
                writable) : > "$NODE_TRANSACTION_DIR/committed"; chmod 666 "$NODE_TRANSACTION_DIR/committed" ;;
            esac
            restore_node_files() { forbid '标记不安全时不得覆盖节点'; }
            for entry in commit_node_transaction rollback_active_node_transaction rollback_node_files_transaction recover_pending_node_transaction; do
                if "$entry" > "$CONFIG_DIR/output" 2>&1; then fail "$kind 标记不得被 $entry 当作安全事务"; fi
                [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '异常标记必须保留备份'
            done
            load_protocol_state ss
            assert_eq 20099 "$PORT"
            assert_no_forbidden
        )
    done
}

test_node_commit_interruptions_respect_publication_boundary() {
    require_linux_proc || return "$?"
    local boundary signal case_root status
    local child="$TEST_TMP/commit-boundary-child.sh"
    cat > "$child" <<'CHILD'
set -euo pipefail
repo="$1" case_root="$2" phase="$3" boundary="$4" signal="$5"
export TMPDIR="$case_root/child-tmp"
source "$repo/tests/test_dual_nodes.sh"
set_node_paths "$case_root/config"
OS=unknown
is_systemd() { return 1; }
service_manager_is_active() { return 1; }
service_is_enabled() { return 1; }
service_disable() { :; }
service_stop() { :; }
stop_singbox_config_processes() { :; }
singbox_config_pids() { :; }
repair_node_uri_cache_best_effort() { :; }
firewall_refresh_if_enabled() { :; }
if [ "$phase" = recover ]; then
    recover_pending_node_transaction
    cleanup
    exit 0
fi
mkdir -p "$NODE_CONFIG_DIR"
write_ss_config_fixture "$SS_CONFIG_PATH"
write_ss_state_fixture "$SS_STATE_FILE"
begin_node_transaction
mark_node_transaction_mutated
write_ss_config_fixture "$SS_CONFIG_PATH" 20099
write_ss_state_fixture "$SS_STATE_FILE" 20099
trap 'cleanup_vpsbox_runtime; cleanup' EXIT
trap 'exit 143' TERM
mv() {
    if [ "${*: -1}" = "$NODE_TRANSACTION_DIR/committed" ]; then
        [ "$boundary" != before ] || kill -s "$signal" "$BASHPID"
        command mv "$@" || return "$?"
        kill -s "$signal" "$BASHPID"
    else
        command mv "$@"
    fi
}
commit_node_transaction
exit 99
CHILD
    for boundary in before after; do
        for signal in TERM KILL; do
            case_root="$TEST_TMP/commit-boundary-$boundary-$signal"
            mkdir -p "$case_root/child-tmp"
            status=0
            bash "$child" "$REPO_DIR" "$case_root" publish "$boundary" "$signal" > "$case_root/output" 2>&1 || status=$?
            if [ "$signal" = TERM ]; then assert_eq 143 "$status"; else assert_eq 137 "$status"; fi
            set_node_paths "$case_root/config"
            if [ "$signal" = KILL ]; then
                [ -d "$NODE_TRANSACTION_BACKUP" ] || fail '硬中断应留下事务材料'
                bash "$child" "$REPO_DIR" "$case_root" recover "$boundary" "$signal" > "$case_root/recovery-output" 2>&1
            fi
            validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE"
            load_protocol_state ss
            if [ "$boundary" = before ]; then assert_eq 20001 "$PORT"; else assert_eq 20099 "$PORT"; fi
            [ ! -e "$NODE_TRANSACTION_DIR" ] || fail '恢复或退出清理后应完成事务处理'
        done
    done
}

test_node_status_keeps_credentials_out_of_jq_arguments() {
    (
        set_node_paths "$TEST_TMP/jq-arguments"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        forbid_init
        jq() {
            local arg secret
            for arg in "$@"; do
                for secret in "$PASSWORD" "$UUID" "$REALITY_PRIVATE_KEY" "$REALITY_SHORT_ID"; do
                    if [ -n "$secret" ] && [[ "$arg" == *"$secret"* ]]; then
                        forbid '节点校验不得将凭据放进 jq 参数'
                    fi
                done
            done
            command jq "$@"
        }
        assert_eq normal "$(protocol_node_status ss)"
        assert_eq normal "$(protocol_node_status vless)"
        assert_no_forbidden
    )
}

test_config_state_identity_and_credentials_must_match() {
    (
        set_node_paths "$TEST_TMP/mismatch-ss-id"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE" 20001 999999999999999999999999
        if validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE"; then
            fail "配置标识不一致时 Shadowsocks 完整性校验不得通过"
        fi
    )
    (
        set_node_paths "$TEST_TMP/mismatch-ss-password"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        sed -i 's/^PASSWORD=.*/PASSWORD=TkVXTkVXTkVXTkVXTkVXQQ==/' "$SS_STATE_FILE"
        if validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE"; then
            fail "Shadowsocks 密码不一致时完整性校验不得通过"
        fi
    )
    (
        set_node_paths "$TEST_TMP/mismatch-vless-port"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE" 29999
        if validate_protocol_node_core vless "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE"; then
            fail "VLESS 端口不一致时完整性校验不得通过"
        fi
    )
    (
        set_node_paths "$TEST_TMP/mismatch-vless-credentials"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        sed -i \
            -e 's/^UUID=.*/UUID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee/' \
            -e 's/^REALITY_PRIVATE_KEY=.*/REALITY_PRIVATE_KEY=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC/' \
            "$VLESS_STATE_FILE"
        if validate_protocol_node_core vless "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE"; then
            fail "VLESS UUID 或 Reality 私钥不一致时完整性校验不得通过"
        fi
    )
}

test_protocol_status_distinguishes_template_drift_from_damage() {
    (
        set_node_paths "$TEST_TMP/status-normal"
        listen_mode() { printf '%s\n' ipv4; }
        write_config \
            20001 QUFBQUFBQUFBQUFBQUFBQQ== 111111111111111111111111 \
            "$SS_CONFIG_PATH" >/dev/null
        write_ss_state_fixture "$SS_STATE_FILE"

        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "vpsbox 当前生成模板必须通过核心完整性校验"
        node_config_matches_vpsbox_template ss "$SS_CONFIG_PATH" ||
            fail "vpsbox 当前生成模板必须被识别为标准模板"
        assert_eq normal "$(protocol_node_status ss)" \
            "vpsbox 当前生成模板的节点状态应为 normal"
    )
    (
        local output="$TEST_TMP/status-vless-template.out"

        set_node_paths "$TEST_TMP/status-vless-template"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"

        assert_eq normal "$(protocol_node_status vless)" \
            "VLESS 当前生成模板的节点状态应为 normal"
        sed -i 's/"listen": "0.0.0.0"/"listen": "::1"/' "$VLESS_CONFIG_PATH"
        assert_eq deviated "$(protocol_node_status vless)" \
            "VLESS 自定义监听地址应标记为 deviated，而不是损坏"
        node_summary > "$output"
        assert_file_contains "$output" \
            '配置已偏离 vpsbox 管理模板' \
            "主界面必须把合法自定义 VLESS 配置显示为偏离模板"

        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        jq '.outbounds[0].type = "block"' \
            "$VLESS_CONFIG_PATH" > "$VLESS_CONFIG_PATH.tmp"
        mv "$VLESS_CONFIG_PATH.tmp" "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"
        assert_eq deviated "$(protocol_node_status vless)" \
            "VLESS 自定义出站应标记为 deviated，而不是损坏"
    )
    (
        set_node_paths "$TEST_TMP/status-vless-extra-credentials"
        mkdir -p "$NODE_CONFIG_DIR"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        jq '
            .inbounds[].users += [{
                "name": "extra",
                "uuid": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                "flow": "xtls-rprx-vision"
            }] |
            .inbounds[].tls.reality.short_id += ["fedcba9876543210"]
        ' "$VLESS_CONFIG_PATH" > "$VLESS_CONFIG_PATH.tmp"
        mv "$VLESS_CONFIG_PATH.tmp" "$VLESS_CONFIG_PATH"
        chmod 600 "$VLESS_CONFIG_PATH"

        validate_protocol_node_core vless "$VLESS_CONFIG_PATH" "$VLESS_STATE_FILE" ||
            fail "额外 VLESS user 或 short_id 不应破坏配置与状态的核心一致性"
        check_node_config_set ||
            fail "合法的额外 VLESS 凭据不应阻止 sing-box 配置检查"
        if node_config_matches_vpsbox_template vless "$VLESS_CONFIG_PATH"; then
            fail "额外 VLESS user 或 short_id 不应继续被识别为 vpsbox 管理模板"
        fi
        assert_eq deviated "$(protocol_node_status vless)" \
            "额外 VLESS user 或 short_id 应标记为 deviated，而不是 damaged"
    )
    (
        set_node_paths "$TEST_TMP/status-custom-listen"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        sed -i 's/"listen": "0.0.0.0"/"listen": "127.0.0.1"/' "$SS_CONFIG_PATH"

        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "自定义监听地址不应破坏配置与状态的一致性"
        if node_config_matches_vpsbox_template ss "$SS_CONFIG_PATH"; then
            fail "自定义监听地址不应继续被识别为 vpsbox 管理模板"
        fi
        assert_eq deviated "$(protocol_node_status ss)" \
            "自定义监听地址应标记为 deviated，而不是损坏"
    )
    (
        set_node_paths "$TEST_TMP/status-custom-outbound"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        jq '
            .outbounds[0] = {
                "type": "socks",
                "tag": "custom-proxy",
                "server": "127.0.0.1",
                "server_port": 1080
            }
        ' "$SS_CONFIG_PATH" > "$SS_CONFIG_PATH.tmp"
        mv "$SS_CONFIG_PATH.tmp" "$SS_CONFIG_PATH"
        chmod 600 "$SS_CONFIG_PATH"

        validate_protocol_node_core ss "$SS_CONFIG_PATH" "$SS_STATE_FILE" ||
            fail "自定义出站不应破坏配置与状态的一致性"
        if node_config_matches_vpsbox_template ss "$SS_CONFIG_PATH"; then
            fail "自定义出站不应继续被识别为 vpsbox 管理模板"
        fi
        assert_eq deviated "$(protocol_node_status ss)" \
            "自定义出站应标记为 deviated，而不是损坏"
    )
    (
        set_node_paths "$TEST_TMP/status-damaged-credentials"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        sed -i 's/^PASSWORD=.*/PASSWORD=TkVXTkVXTkVXTkVXTkVXQQ==/' "$SS_STATE_FILE"

        assert_eq damaged "$(protocol_node_status ss)" \
            "配置与状态的凭据错配必须标记为 damaged"
    )
}

test_self_check_warns_for_template_drift_without_integrity_failure() {
    (
        local output="$TEST_TMP/self-check-template-drift.out"

        set_node_paths "$TEST_TMP/self-check-template-drift"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        sed -i 's/"listen": "0.0.0.0"/"listen": "127.0.0.1"/' "$SS_CONFIG_PATH"
        singbox_installed() { return 0; }
        singbox_version() { printf '%s\n' 1.13.14; }
        port_listener_ready() { return 0; }
        resolve_host_ips() { printf '%s\n' 192.0.2.1; }
        check_active_node_config() { return 0; }
        service_status_short() { printf '%s\n' 运行中; }
        node_uri_cache_status() { printf '%s\n' stale; }
        public_ipv4() { return 1; }
        firewall_control_plane_present() { return 1; }

        run_self_check > "$output" 2>&1

        assert_file_contains "$output" \
            'WARN[[:space:]]+Shadowsocks 模板[[:space:]]+已偏离 vpsbox 管理模板' \
            "偏离管理模板应明确显示 WARN"
        assert_file_contains "$output" \
            'OK[[:space:]]+Shadowsocks 节点[[:space:]]+ss[.]example[.]com:20001 / TCP、UDP 监听正常' \
            "节点地址与双协议监听状态应合并显示"
        assert_file_contains "$output" \
            'OK[[:space:]]+sing-box 状态[[:space:]]+配置正常 / 运行中' \
            "sing-box 配置与服务状态应合并显示"
        assert_file_not_contains "$output" \
            'Shadowsocks 监听|Shadowsocks 地址|配置语法|服务状态' \
            "一键检测不得保留已合并的重复状态行"
        assert_file_not_contains "$output" \
            'FAIL[[:space:]]+Shadowsocks 模板' \
            "偏离管理模板不得被标记为 FAIL"
        assert_file_not_contains "$output" \
            'FAIL[[:space:]]+配置完整性[[:space:]]+未通过' \
            "仅偏离管理模板时核心配置完整性仍应通过"
    )
}

test_staged_core_validation_does_not_require_uri_files() {
    (
        local staged_ss_state

        set_node_paths "$TEST_TMP/staged-core-only"
        mkdir -p "$NODE_CONFIG_DIR" \
            "$NODE_TRANSACTION_STAGE/configs" \
            "$NODE_TRANSACTION_STAGE/states"
        chmod 700 "$NODE_TRANSACTION_STAGE" \
            "$NODE_TRANSACTION_STAGE/configs" \
            "$NODE_TRANSACTION_STAGE/states"
        write_vless_config_fixture "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE"
        cp -- "$VLESS_CONFIG_PATH" \
            "$NODE_TRANSACTION_STAGE/configs/${VLESS_CONFIG_PATH##*/}"
        staged_ss_state="$NODE_TRANSACTION_STAGE/states/${SS_STATE_FILE##*/}"
        write_ss_config_fixture \
            "$NODE_TRANSACTION_STAGE/configs/${SS_CONFIG_PATH##*/}"
        write_ss_state_fixture "$staged_ss_state"

        validate_staged_node ss ||
            fail "配置与状态一致的暂存节点不应依赖 URI 文件"
        [ ! -e "$NODE_TRANSACTION_STAGE/uris" ] ||
            fail "核心节点暂存区不应创建 URI 缓存目录"

        sed -i 's/^PORT=20001$/PORT=29999/' "$staged_ss_state"
        if validate_staged_node ss; then
            fail "URI 解耦后仍必须拒绝配置与状态端口不一致的暂存节点"
        fi
    )
}

test_aggregate_uri_drift_does_not_invalidate_core_node() {
    (
        set_node_paths "$TEST_TMP/mismatch-aggregate-uri"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        printf 'stale-aggregate\n' > "$URI_FILE"

        require_valid_node_state_if_present ||
            fail "汇总 URI 陈旧不得使核心节点完整性失败"
        assert_eq stale "$(node_uri_cache_status)" \
            "汇总 URI 陈旧必须被识别为缓存漂移"
        repair_node_uri_cache ||
            fail "汇总 URI 陈旧时应能从核心状态重建"
        assert_eq current "$(node_uri_cache_status)"
    )
}

test_singbox_update_does_not_skip_damaged_or_removed_nodes() {
    local damage
    require_root_permission_semantics || return "$?"
    for damage in state permissions pair; do
        (
            local active=1 dir="$TEST_TMP/update-$damage"
            set_node_paths "$dir/config"
            mkdir -p "$NODE_CONFIG_DIR" "$dir/bin"
            write_ss_config_fixture "$SS_CONFIG_PATH"
            write_ss_state_fixture "$SS_STATE_FILE"
            write_vless_config_fixture "$VLESS_CONFIG_PATH"
            write_vless_state_fixture "$VLESS_STATE_FILE"
            cp "$TEST_TMP/bin/sing-box" "$dir/bin/"
            PATH="$dir/bin:$PATH"
            SINGBOX_UPDATE_TRANSACTION_DIR="$VPSBOX_STATE_DIR/singbox-update"
            # shellcheck disable=SC2034 # 生产事务读取此路径。
            SINGBOX_UPDATE_TRANSACTION_STATE="$SINGBOX_UPDATE_TRANSACTION_DIR/state"
            mock_singbox_update_service_files "$dir/units"
            is_systemd() { return 0; }
            singbox_binary_is_package_managed() { return 0; }
            prepare_singbox_rollback_package() { return 1; }
            service_is_enabled() { return 1; }
            service_disable() { :; }
            service_manager_is_active() { [ "$active" = 1 ]; }
            service_stop() { active=0; }
            service_start() { active=1; }
            singbox_config_pids() { [ "$active" = 0 ] || printf '424242\n'; }
            stop_singbox_config_processes() { :; }
            setup_service() { :; }
            wait_for_port_listener() { printf '%s:%s\n' "$1" "$2" >> "$dir/ports"; }
            run_singbox_installer() {
                sed -i "s/1\.13\.14/$SINGBOX_RELEASE_VERSION/g" "$dir/bin/sing-box" || return 1
                case "$damage" in
                    state) mv "$SS_STATE_FILE" "$dir/state-away" ;;
                    permissions) chmod 640 "$SS_STATE_FILE" ;;
                    pair) mv "$SS_STATE_FILE" "$dir/state-away" && mv "$SS_CONFIG_PATH" "$dir/config-away" ;;
                esac
            }
            if update_singbox > "$dir/output" 2>&1; then fail "节点损坏时不得提交更新：$damage"; fi
            assert_eq 1.13.14 "$(singbox_version)"
            assert_file_not_contains "$dir/output" '更新完成'
            assert_file_contains "$dir/output" '受管节点完整性或监听验收失败'
            singbox_update_transaction_valid || fail '节点尚未恢复时必须保留可用备份'
            if [ "$damage" = permissions ]; then
                # 旧 v2 记录没有协议清单，也不得跳过状态异常的现存节点。
                sed -i 's/^version=.*/version=2/; /^node_protocols=/d' "$SINGBOX_UPDATE_TRANSACTION_STATE"
                if recover_pending_singbox_update > "$dir/output" 2>&1; then fail '旧记录恢复不得忽略损坏状态'; fi
                chmod 600 "$SS_STATE_FILE"
            else
                mv "$dir/state-away" "$SS_STATE_FILE"
                if [ "$damage" = pair ]; then mv "$dir/config-away" "$SS_CONFIG_PATH"; fi
            fi
            if [ "$damage" = pair ]; then
                # 即使节点已补回，同一次菜单会话仍须先完成旧版本的恢复验收。
                firewall_prepare_port_transition() { touch "$dir/firewall-started"; }
                firewall_complete_port_transition() { :; }
                port_in_use_for_protocols() { return 1; }
                run_menu_action delete_node <<< y > "$dir/delete" 2>&1
                assert_file_contains "$dir/delete" '尚未恢复的 sing-box 更新'
                assert_file_not_contains "$dir/delete" '节点已删除'
                assert_eq '20001,20002' "$(configured_node_ports_csv)"
                [ ! -e "$dir/firewall-started" ] && [ ! -e "$NODE_TRANSACTION_DIR" ] ||
                    fail '更新未恢复时不得启动节点事务或联动防火墙'
                singbox_update_transaction_valid || fail '拒绝删除后应仍可恢复更新'
            fi
            : > "$dir/ports"
            recover_pending_singbox_update > "$dir/output" 2>&1
            assert_file_contains "$dir/ports" '^20001:both$'
            assert_file_contains "$dir/ports" '^20002:tcp$'
            [ ! -e "$SINGBOX_UPDATE_TRANSACTION_DIR" ] || fail '完整恢复后应清理记录'
            if [ "$damage" = pair ]; then
                delete_node <<< y > "$dir/delete" 2>&1
                assert_eq vless "$(configured_node_protocols)"
            fi
        )
    done
}

test_singbox_update_rejects_mismatched_layout_before_download() {
    (
        local event_log="$TEST_TMP/update-mismatch.events"
        set_node_paths "$TEST_TMP/update-mismatch"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE" 29999
        : > "$event_log"
        singbox_installed() { return 0; }
        singbox_version() { printf '%s\n' 1.13.13; }
        singbox_binary_is_package_managed() { return 0; }
        install_deps() { printf 'deps\n' >> "$event_log"; }
        run_singbox_installer() { printf 'installer\n' >> "$event_log"; }

        if update_singbox > "$TEST_TMP/update-mismatch.out" 2>&1; then
            fail "节点配置错配时 sing-box 更新不得继续"
        fi
        assert_empty_file "$event_log" "完整性失败必须发生在依赖下载和二进制替换前"
        assert_file_contains "$TEST_TMP/update-mismatch.out" '节点配置完整性未通过'
    )
}

test_uri_group_failure_restores_old_files() {
    local fail_at

    for fail_at in 2 3; do
        (
            local move_count=0 before_aggregate before_ss before_vless build_dir
            set_node_paths "$TEST_TMP/uri-failure-$fail_at"
            mkdir -p "$NODE_CONFIG_DIR"
            write_ss_config_fixture "$SS_CONFIG_PATH"
            write_vless_config_fixture "$VLESS_CONFIG_PATH"
            write_ss_state_fixture "$SS_STATE_FILE"
            write_vless_state_fixture "$VLESS_STATE_FILE"
            write_uri_files
            before_aggregate="$(cat "$URI_FILE")"
            before_ss="$(cat "$SS_URI_FILE")"
            before_vless="$(cat "$VLESS_URI_FILE")"
            build_dir="$TEST_TMP/uri-failure-$fail_at-build"
            mkdir -p "$build_dir"
            printf 'new-aggregate\n' > "$build_dir/${URI_FILE##*/}"
            printf 'new-ss\n' > "$build_dir/${SS_URI_FILE##*/}"
            printf 'new-vless\n' > "$build_dir/${VLESS_URI_FILE##*/}"
            chmod 600 "$build_dir"/*.txt
            mv() {
                move_count=$((move_count + 1))
                if [ "$move_count" -eq "$fail_at" ]; then
                    return 42
                fi
                command mv "$@"
            }

            if publish_uri_file_group "$build_dir" >/dev/null 2>&1; then
                unset -f mv
                fail "第 $fail_at 次链接替换失败时不应报告成功"
            fi
            unset -f mv
            assert_eq "$before_aggregate" "$(cat "$URI_FILE")" "汇总链接必须恢复"
            assert_eq "$before_ss" "$(cat "$SS_URI_FILE")" "Shadowsocks 链接必须恢复"
            assert_eq "$before_vless" "$(cat "$VLESS_URI_FILE")" "VLESS 链接必须恢复"
        )
    done
}

test_last_uri_delete_failure_is_not_masked() {
    (
        local failed_once=0
        set_node_paths "$TEST_TMP/uri-delete-failure"
        mkdir -p "$CONFIG_DIR"
        printf 'old-link\n' > "$URI_FILE"
        chmod 600 "$URI_FILE"
        rm() {
            if [ "$failed_once" -eq 0 ] && [ "${1:-}" = "-f" ] &&
                [[ " $* " == *" $URI_FILE "* ]]; then
                failed_once=1
                return 42
            fi
            command rm "$@"
        }

        if write_uri_files >/dev/null 2>&1; then
            unset -f rm
            fail "删除最后一个汇总链接失败时不得报告成功"
        fi
        unset -f rm
        assert_file_contains "$URI_FILE" '^old-link$'
    )
}

test_insecure_node_permissions_are_rejected() {
    (
        if [ "$DUAL_NODES_REAL_PERMISSIONS" -ne 1 ]; then
            skip "需要真实的 root 属主与 Unix 权限语义"
            return "$SKIP_STATUS"
        fi
        set_node_paths "$TEST_TMP/insecure-permissions"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        command chown root:root "$CONFIG_DIR" "$NODE_CONFIG_DIR" \
            "$SS_CONFIG_PATH" "$SS_STATE_FILE" "$URI_FILE" "$SS_URI_FILE"
        chmod 700 "$CONFIG_DIR" "$NODE_CONFIG_DIR"
        chmod 600 "$SS_CONFIG_PATH" "$SS_STATE_FILE" "$URI_FILE" "$SS_URI_FILE"

        require_valid_node_state_if_present >/dev/null 2>&1 ||
            fail "root:root 且 0600 的节点配置与状态必须被接受"
        chmod 400 "$SS_CONFIG_PATH" "$SS_STATE_FILE"
        require_valid_node_state_if_present >/dev/null 2>&1 ||
            fail "root:root 且 0400 的只读节点配置与状态必须被接受"
        assert_eq normal "$(protocol_node_status ss)" \
            "0400 节点仍应被识别为正常节点"

        chmod 440 "$SS_CONFIG_PATH"
        if require_valid_node_state_if_present >/dev/null 2>&1; then
            fail "组可读的 0440 节点配置必须被拒绝"
        fi
        chmod 600 "$SS_CONFIG_PATH" "$SS_STATE_FILE"
        chmod 666 "$SS_CONFIG_PATH"
        if require_valid_node_state_if_present >/dev/null 2>&1; then
            fail "0666 节点配置必须被拒绝"
        fi
        chmod 600 "$SS_CONFIG_PATH"
        chmod 755 "$NODE_CONFIG_DIR"
        if require_valid_node_state_if_present >/dev/null 2>&1; then
            fail "权限不是 700 的节点目录必须被拒绝"
        fi
        chmod 700 "$NODE_CONFIG_DIR"
        command chown 65534:65534 "$SS_STATE_FILE"
        if require_valid_node_state_if_present >/dev/null 2>&1; then
            fail "所有者不是 root 的节点状态必须被拒绝"
        fi
    )
}

test_node_security_predicates_reject_symlinks() {
    (
        local file_target file_link dir_target dir_link

        if [ "$DUAL_NODES_REAL_PERMISSIONS" -ne 1 ]; then
            skip "需要真实的 root 属主与 Unix 权限语义"
            return "$SKIP_STATUS"
        fi
        require_real_symlink file || return "$?"
        require_real_symlink directory || return "$?"
        set_node_paths "$TEST_TMP/node-security-symlinks"
        mkdir -p "$NODE_CONFIG_DIR"
        file_target="$CONFIG_DIR/secure-file"
        file_link="$CONFIG_DIR/file-link"
        dir_target="$CONFIG_DIR/secure-dir"
        dir_link="$CONFIG_DIR/dir-link"
        : > "$file_target"
        mkdir "$dir_target"
        command chown root:root "$file_target" "$dir_target"
        chmod 600 "$file_target"
        chmod 700 "$dir_target"
        ln -s "$file_target" "$file_link"
        ln -s "$dir_target" "$dir_link"

        if node_file_is_secure "$file_link"; then
            fail "节点安全判定不得接受文件符号链接"
        fi
        if node_dir_is_secure "$dir_link"; then
            fail "节点安全判定不得接受目录符号链接"
        fi
    )
}

test_missing_jq_does_not_offer_node_cleanup() {
    (
        local out="$TEST_TMP/no-jq.out"
        set_node_paths "$TEST_TMP/no-jq"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        write_uri_files
        assert_eq normal "$(protocol_node_status ss)"
        printf '%s\n' '{"version":2,"enabled":false,"sha256":"","updated_at":0,"ip_strategy":"default"}' > "$CONFIG_DIR/vpsbox-egress.json"
        chmod 600 "$CONFIG_DIR/vpsbox-egress.json"
        singbox_installed() { return 1; }
        command() { [ "$*" != '-v jq' ] && builtin command "$@"; }
        jq() { return 127; }

        node_menu <<< 0 > "$out"
        assert_file_contains "$out" 'Shadowsocks +无法读取（缺少 jq）'
        assert_file_not_contains "$out" '损坏|清理|重建|删除|创建'
        self_check_node_stack > "$out"
        assert_file_contains "$out" '配置完整性.*无法检测（缺少 jq）'
        assert_file_contains "$out" '回国流量限制.*无法检测（缺少 jq）'
        assert_file_contains "$out" 'IP 出站策略.*无法检测（缺少 jq）'
        assert_file_not_contains "$out" '已过期|配置损坏|未创建'

        set_node_paths "$TEST_TMP/no-jq-empty"
        node_menu <<< 0 > "$out"
        assert_file_contains "$out" '创建 VLESS Reality'
        assert_file_contains "$out" '创建 Shadowsocks'
        assert_file_not_contains "$out" '缺少 jq|损坏|无法读取'
    )
}

test_self_check_keeps_valid_sibling_visible() {
    (
        local summary_output="$TEST_TMP/node-summary-sibling.out"

        set_node_paths "$TEST_TMP/self-check-sibling"
        mkdir -p "$NODE_CONFIG_DIR"
        write_ss_config_fixture "$SS_CONFIG_PATH"
        write_ss_state_fixture "$SS_STATE_FILE"
        mkdir "$VLESS_CONFIG_PATH"
        write_vless_state_fixture "$VLESS_STATE_FILE" 29999
        singbox_installed() { return 1; }
        port_listener_ready() { return 1; }
        resolve_host_ips() { printf '%s\n' 192.0.2.1; }
        public_ipv4() { return 1; }
        firewall_control_plane_present() { return 1; }

        run_self_check > "$TEST_TMP/self-check-sibling.out" 2>&1

        assert_eq 1 "$(grep -Ec 'FAIL[[:space:]]+配置完整性[[:space:]]+未通过' "$TEST_TMP/self-check-sibling.out")" \
            "残缺节点只能产生一条配置完整性失败"
        assert_file_contains "$TEST_TMP/self-check-sibling.out" \
            'FAIL[[:space:]]+Shadowsocks 节点[[:space:]]+ss[.]example[.]com:20001 / TCP、UDP 未完整监听' \
            "健康兄弟节点应保留独立的监听结果"
        assert_file_not_contains "$TEST_TMP/self-check-sibling.out" \
            'Shadowsocks 监听|Shadowsocks 地址' \
            "健康兄弟节点不得恢复已合并的重复行"
        assert_file_not_contains "$TEST_TMP/self-check-sibling.out" 'VLESS Reality 模板.*已偏离' \
            "损坏节点不得再被误报为仅偏离管理模板"
        assert_file_not_contains "$TEST_TMP/self-check-sibling.out" '配置文件.*不存在'
        assert_file_not_contains "$TEST_TMP/self-check-sibling.out" '配置语法.*配置完整性未通过' \
            "已有完整性失败时不得重复报告配置语法失败"

        node_summary > "$summary_output"
        assert_file_contains "$summary_output" 'VLESS Reality +配置损坏'
        assert_file_contains "$summary_output" 'Shadowsocks +ss-node'
        assert_file_contains "$summary_output" 'ss.example.com:20001'
        assert_file_not_contains "$summary_output" '^ 节点状态：异常' \
            "一个受管协议损坏时不得遮住另一个有效协议"

        : > "$NODE_CONFIG_DIR/unknown.json"
        chmod 600 "$NODE_CONFIG_DIR/unknown.json"
        node_summary > "$summary_output"
        assert_file_contains "$summary_output" '^ 节点状态：异常' \
            "未知配置会参与 sing-box 目录加载，主界面必须整体告警"
        assert_file_not_contains "$summary_output" 'Shadowsocks|VLESS Reality' \
            "存在未知配置时不得把局部状态误报为完整视图"
    )
}

main() {
    local name
    local -a required=(
        atomic_staging_dir
        fail_after_node_rollback
        node_file_is_secure
        node_uri_file_is_safe
        node_dir_is_secure
        node_backup_file_is_safe
        validate_protocol_node_core
        validate_derived_uri_manifest_entry
        validate_staged_node
        node_config_matches_loaded_state
        node_config_matches_vpsbox_template
        protocol_node_status
        node_config_dir_contents_valid
        node_config_dir_layout_valid
        node_uri_cache_status
        repair_node_uri_cache
        require_valid_node_state_if_present
        normalize_cleanup_backup_file
        node_config_dir_restore_target_safe
        begin_node_transaction
        mark_node_transaction_mutated
        rollback_active_node_transaction
        recover_pending_node_transaction
        restore_file_atomically_from_snapshot
        load_state_file
        normalize_port_decimal
        delete_node
        write_uri_files
        run_self_check
        node_summary
    )
    local -a tests=(
        test_ipv6_detection_reads_zero_size_stream_and_rejects_unavailable
        test_ipv6_host_state_and_uri_round_trip
        test_node_templates_use_one_listener_for_each_ipv6_mode
        test_vless_ipv6_unavailable_rejected_before_transaction
        test_ss_ipv6_unavailable_rejected_before_and_during_transaction
        test_ss_ipv6_rebuild_requires_ipv6_tcp_and_udp
        test_vless_ipv6_creation_preserves_sibling_and_requires_ipv6_tcp
        test_vless_ipv6_creation_failure_restores_original_nodes
        test_vless_ipv6_disabled_during_preparation_cancels_transaction
        test_ipv6_tcp_listener_collection_failure_is_not_success
        test_fake_singbox_rejects_invalid_config_schema
        test_service_actions_validate_config_before_mutation
        test_service_config_check_uses_service_working_directory
        test_complete_configs_merge_with_unique_tags
        test_create_shadowsocks_preserves_vless_and_tolerates_uri_cache_failure
        test_create_vless_preserves_shadowsocks_and_tolerates_uri_cache_failure
        test_independent_states_and_links_are_aggregated
        test_service_definition_uses_independent_config_directory
        test_uri_cache_is_derived_from_core_state
        test_uri_cache_repair_refuses_unsafe_paths
        test_unsafe_uri_cache_does_not_block_node_transaction
        test_stopped_sibling_port_is_rejected
        test_ssh_port_changes_respect_stopped_node_ports
        test_stopped_target_port_is_rechecked_against_system_listeners
        test_delete_one_protocol_keeps_sibling_running
        test_delete_one_protocol_keeps_stopped_service_stopped
        test_delete_last_protocol_disables_service
        test_delete_residual_node_without_singbox_keeps_sibling_static
        test_delete_last_residual_node_without_singbox_skips_missing_service
        test_residual_node_deletion_preserves_reused_firewall_ports
        test_delete_damaged_protocol_keeps_valid_sibling_running
        test_delete_partial_damaged_protocol_does_not_guess_firewall_port
        test_running_service_with_invalid_disk_config_blocks_damaged_cleanup
        test_damaged_cleanup_checks_config_in_service_working_directory
        test_delete_damaged_protocol_rejects_unsafe_target_before_mutation
        test_delete_damaged_protocol_requires_valid_sibling
        test_damaged_protocol_cleanup_rolls_back_after_late_failure
        test_cleanup_transaction_recovers_one_sided_damage_after_hard_interruption
        test_cleanup_recovery_can_replace_safe_permission_damaged_target
        test_delete_last_damaged_protocol_stops_and_disables_service
        test_view_link_uses_real_files_and_skips_damaged_sibling
        test_static_node_backup_validation_does_not_execute_singbox
        test_legacy_uri_snapshot_damage_does_not_block_core_recovery
        test_node_transaction_full_and_static_validation_modes
        test_node_transaction_restores_service_manager_state
        test_dual_node_backup_restore_round_trip
        test_verify_runtime_checks_both_protocols
        test_cancel_eof_and_input_interrupt_have_no_mutation
        test_failed_rollback_must_not_claim_state_was_restored
        test_node_rollback_firewall_failure_is_partial_success
        test_node_backup_file_safety_enforces_owner_and_mode
        test_interrupted_restore_leaves_node_config_dir_usable
        test_atomic_staging_rejects_cross_device_node_directory
        test_state_file_field_validation_rejects_malformed_values
        test_node_state_last_line_without_newline_is_validated
        test_node_config_rejects_multiple_json_documents
        test_firewall_sync_failure_does_not_block_node_transaction_completion
        test_unrecovered_pending_transaction_blocks_new_operation
        test_pending_node_rollback_blocks_service_changes
        test_pending_port_recovery_blocks_update_and_uninstall
        test_absent_backup_entry_removes_target_and_invalid_entry_is_rejected
        test_absent_node_directory_backup_removes_dangling_link
        test_pending_transaction_recovers_after_hard_interruption
        test_unmodified_pending_transaction_is_discarded_without_service_stop
        test_corrupted_node_backup_is_rejected_before_overwrite
        test_failed_recovery_keeps_transaction_backup
        test_committed_transaction_is_not_rolled_back
        test_node_commit_cleanup_sync_failure_keeps_committed_state
        test_node_commit_pending_cleanup_failure_keeps_committed_state
        test_node_commit_marker_sync_failure_keeps_active_transaction
        test_node_commit_preparation_failures_do_not_publish_marker
        test_node_firewall_snapshot_follows_commit_boundary
        test_node_finalization_leaves_ssh_snapshot_untouched
        test_node_port_ownership_uses_recovered_rules
        test_rejected_node_preparation_skips_firewall_refresh
        test_interrupted_node_change_only_removes_new_ports
        test_node_commit_uses_publication_postcondition
        test_node_commit_marker_flush_failure_retains_committed_material
        test_node_commit_directory_cleanup_failure_is_retryable
        test_node_rollback_entrypoints_preserve_published_state
        test_node_commit_unsafe_marker_preserves_backup
        test_node_commit_interruptions_respect_publication_boundary
        test_config_state_identity_and_credentials_must_match
        test_node_status_keeps_credentials_out_of_jq_arguments
        test_protocol_status_distinguishes_template_drift_from_damage
        test_self_check_warns_for_template_drift_without_integrity_failure
        test_staged_core_validation_does_not_require_uri_files
        test_aggregate_uri_drift_does_not_invalidate_core_node
        test_singbox_update_rejects_mismatched_layout_before_download
        test_singbox_update_does_not_skip_damaged_or_removed_nodes
        test_uri_group_failure_restores_old_files
        test_last_uri_delete_failure_is_not_masked
        test_insecure_node_permissions_are_rejected
        test_node_security_predicates_reject_symlinks
        test_missing_jq_does_not_offer_node_cleanup
        test_self_check_keeps_valid_sibling_visible
    )

    if ! command -v jq >/dev/null 2>&1; then
        skip_test_suite "dual node tests" "需要命令：jq" || return "$?"
        return 0
    fi
    for name in "${required[@]}"; do
        require_function "$name"
    done
    run_registered_test_suite \
        "${BASH_SOURCE[0]}" "dual node tests" "${tests[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
