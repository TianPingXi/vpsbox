#!/usr/bin/env bash

set -euo pipefail

# shellcheck source=tests/test_helper.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

# shellcheck source=../vpsbox.sh
source "$REPO_DIR/vpsbox.sh"

CASE_PIDS=""
CASE_PID_FILE="$TEST_TMP/firewall-case-pids"
: > "$CASE_PID_FILE"

record_case_pid() {
    local pid="$1" start_ticks

    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    start_ticks="$(process_start_ticks "$pid" 2>/dev/null)" || return 1
    [[ "$start_ticks" =~ ^[0-9]+$ ]] || return 1
    CASE_PIDS="$CASE_PIDS $pid"
    printf '%s %s\n' "$pid" "$start_ticks" >> "$CASE_PID_FILE"
}

case_pid_list() {
    [ -f "$CASE_PID_FILE" ] && [ ! -L "$CASE_PID_FILE" ] || return 1
    awk '
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && NF == 2 {
            key = $1 ":" $2
            if (!seen[key]++) print $1, $2
        }
    ' "$CASE_PID_FILE"
}

cleanup_case_pids() {
    local pid recorded_ticks current_ticks entries killed=""

    entries="$(case_pid_list 2>/dev/null || true)"
    while read -r pid recorded_ticks; do
        [ -n "$pid" ] || continue
        current_ticks="$(process_start_ticks "$pid" 2>/dev/null || true)"
        [ -n "$current_ticks" ] && [ "$current_ticks" = "$recorded_ticks" ] || continue
        if kill -KILL "$pid" 2>/dev/null; then
            killed="$killed $pid"
        fi
    done <<< "$entries"
    for pid in $killed; do
        wait "$pid" 2>/dev/null || true
    done
    CASE_PIDS=""
    if [ -f "$CASE_PID_FILE" ] && [ ! -L "$CASE_PID_FILE" ]; then
        : > "$CASE_PID_FILE"
    fi
}

test_cleanup() {
    cleanup_case_pids
    if [ "${KEEP_TEST_TMP:-0}" = "1" ]; then
        printf '保留测试临时目录：%s\n' "$TEST_TMP" >&2
    else
        rm -rf -- "$TEST_TMP"
    fi
}
trap test_cleanup EXIT

require_root_permission_semantics() {
    local probe="$TEST_TMP/firewall-root-permission-probe" owner group mode

    mkdir -p "$probe" || return 1
    : > "$probe/file" || return 1
    if command chown root:root "$probe" "$probe/file" 2>/dev/null &&
        command chmod 700 "$probe" && command chmod 600 "$probe/file"; then
        owner="$(stat -c '%u' "$probe/file" 2>/dev/null || true)"
        group="$(stat -c '%g' "$probe/file" 2>/dev/null || true)"
        mode="$(stat -c '%a' "$probe/file" 2>/dev/null || true)"
        rm -rf -- "$probe"
        [ "$owner" = 0 ] && [ "$group" = 0 ] && [ "$mode" = 600 ] && return 0
    else
        rm -rf -- "$probe"
    fi
    skip "需要真实的 root 属主与 Unix 权限语义"
}

wait_for_file() {
    local path="$1"

    for _ in {1..50}; do
        [ -s "$path" ] && return 0
        sleep 0.1
    done
    fail "等待文件超时：$path"
}

process_children() {
    local pid="$1"

    cat "/proc/$pid/task/$pid/children" 2>/dev/null || true
}

remember_process_tree() {
    local pid="$1" child

    for child in $(process_children "$pid"); do
        record_case_pid "$child"
        remember_process_tree "$child"
    done
}

assert_fd_closed() {
    local pid="$1" fd="$2" message="$3"

    [ ! -e "/proc/$pid/fd/$fd" ] || fail "$message（PID $pid 仍持有 FD $fd）"
}

assert_lock_available() {
    local path="$1" message="$2"

    exec 201<>"$path"
    if ! flock -n 201; then
        exec 201>&-
        fail "$message"
        return 1
    fi
    flock -u 201
    exec 201>&-
}

emit_public_listener_sample() {
    printf '%s\n' \
        'udp UNCONN 0 0 0.0.0.0:30000 0.0.0.0:* users:(("sing-box",pid=759,fd=8))' \
        'udp UNCONN 0 0 1.1.1.1:68 0.0.0.0:* users:(("dhcpcd",pid=623,fd=3))' \
        'udp UNCONN 0 0 *:443 *:* users:(("caddy",pid=754,fd=7))' \
        'udp UNCONN 0 0 [2606:4700:4700::1111]:546 [::]:* users:(("dhcpcd",pid=730,fd=3))' \
        'udp UNCONN 0 0 [fe80::1234]%ens3:546 [::]:* users:(("dhcpcd",pid=604,fd=3))' \
        'tcp LISTEN 0 128 0.0.0.0:22222 0.0.0.0:* users:(("sshd",pid=779,fd=6))' \
        'tcp LISTEN 0 4096 0.0.0.0:30000 0.0.0.0:* users:(("sing-box",pid=759,fd=7))' \
        'tcp LISTEN 0 128 [::]:22222 [::]:* users:(("sshd",pid=779,fd=7))' \
        'tcp LISTEN 0 4096 *:443 *:* users:(("caddy",pid=754,fd=6))' \
        'tcp LISTEN 0 4096 *:80 *:* users:(("caddy",pid=754,fd=8))' \
        'tcp LISTEN 0 4096 127.0.0.1:2019 0.0.0.0:* users:(("caddy",pid=754,fd=9))' \
        'tcp LISTEN 0 4096 10.0.0.2:3001 0.0.0.0:* users:(("private-api",pid=900,fd=3))' \
        'tcp LISTEN 0 4096 100.64.1.2:41641 0.0.0.0:* users:(("tailscaled",pid=901,fd=3))'
}

test_port_decimal_normalization() {
    local normalized

    normalized="$(normalize_port_csv "00080,80,00443,443,65535")"
    assert_eq "80,443,65535" "$normalized" "端口 CSV 应统一为十进制并去重"
    normalize_port_decimal "00080" | grep -qx 80 ||
        fail "旧状态中的前导零端口应可规范为十进制"
    is_valid_port 80 || fail "规范十进制端口应通过交互校验"
    if is_valid_port 00080; then
        fail "交互端口不应接受带前导零的非规范表示"
    fi
    if normalize_port_decimal 00000 >/dev/null; then
        fail "端口 0 不应通过规范化"
    fi
}

test_public_listener_address_classification() {
    local addr

    for addr in 0.0.0.0 '*' :: '[::]' 1.1.1.1 192.0.0.9 192.0.0.10 192.0.1.1 \
        2606:4700:4700::1111 64:ff9b::808:808 2001:3::1 \
        2001:20::1 2001:2f::1 \
        3fff:1000::1 ::ffff:0808:0808; do
        is_public_listen_addr "$addr" || fail "应识别为公网监听地址：$addr"
    done
    for addr in 127.0.0.1 ::1 10.0.0.1 100.64.1.2 169.254.1.1 172.16.0.1 \
        192.0.0.1 192.0.2.1 192.168.1.1 198.18.0.1 203.0.113.1 \
        fe80::1%ens3 '[fe80::1]%ens3' fd00::1 ff02::1 fe00::1 \
        100::1 100:0:0:1::1 100:1::1 64:ff9b:1::1 \
        2001:2::1 2001:10::1 2001:1f::1 \
        2001:db8::1 3fff:0fff::1 4000::1 8000::1 ::ffff:c0a8:101; do
        if is_public_listen_addr "$addr"; then
            fail "不应识别为公网监听地址：$addr"
        fi
    done
}

test_listener_sample_collects_expected_public_ports() {
    (
        ss() { emit_public_listener_sample; }

        firewall_detect_public_listeners
        assert_eq '80,443,22222,30000' "$FW_PUBLIC_TCP" "公网 TCP 应包含 Caddy、SSH 与节点"
        assert_eq '443,30000' "$FW_PUBLIC_UDP" "公网 UDP 应包含 Caddy HTTP/3 与节点"
    )
}

test_security_group_suggestions_exclude_dhcp_clients() {
    local output

    output="$({
        ss() { emit_public_listener_sample; }
        show_ports_security_group
    })"
    grep -Eq '^ TCP: 80,443,22222,30000$' <<< "$output" || fail "公网 TCP 候选端口错误"
    grep -Eq '^ UDP: 443,30000$' <<< "$output" || fail "公网 UDP 候选端口不得包含 DHCP"
    printf '%s\n' "$output" | grep -Eq '^UDP[[:space:]]+68[[:space:]]+dhcpcd$' ||
        fail "DHCP 客户端监听仍应显示在非公网列表"
}

test_security_group_report_handles_each_mktemp_failure() {
    local failure

    for failure in 1 2 3; do
        (
            local case_dir="$TEST_TMP/security-group-mktemp-$failure"
            local output="$case_dir/output" status count path prior

            mkdir -p "$case_dir"
            printf '0\n' >"$case_dir/count"
            : >"$case_dir/listener-scan"
            mktemp() {
                count="$(cat "$case_dir/count")"
                count=$((count + 1))
                printf '%s\n' "$count" >"$case_dir/count"
                [ "$count" -ne "$failure" ] || return 1
                path="$case_dir/tmp.$count"
                : >"$path"
                printf '%s\n' "$path"
            }
            collect_listening_sockets() {
                printf 'called\n' >>"$case_dir/listener-scan"
                return 0
            }

            set +e
            show_ports_security_group >"$output" 2>&1
            status=$?
            set -e

            assert_eq 1 "$status" "第 $failure 次 mktemp 失败时端口报告必须返回失败"
            assert_file_contains "$output" '无法创建端口检测临时文件'
            assert_empty_file "$case_dir/listener-scan" \
                "临时文件未全部就绪时不得扫描监听端口"
            for ((prior = 1; prior < failure; prior++)); do
                [ ! -e "$case_dir/tmp.$prior" ] ||
                    fail "第 $failure 次 mktemp 失败后未清理先前的临时文件：tmp.$prior"
            done
        )
    done
}

test_allowed_ports_merge_known_public_docker_and_extra_sources() {
    (
        FW_EXTRA_TCP='8443'
        FW_EXTRA_UDP='5353'
        ssh_effective_ports_csv() { printf '%s\n' 23333; }
        ssh_listening_ports_csv() { printf '%s\n' 23333; }
        require_valid_node_state_if_present() { :; }
        protocol_visible_exists() { return 0; }
        load_protocol_state() {
            if [ "$1" = vless ]; then
                PORT=43333
                PROTOCOL=vless-reality
            else
                PORT=31423
                PROTOCOL=shadowsocks
            fi
            : "$PORT" "$PROTOCOL"
        }
        firewall_detect_docker_ports() {
            FW_DOCKER_PUBLIC_TCP='8080'
            FW_DOCKER_PUBLIC_UDP=''
        }
        firewall_detect_public_listeners() {
            FW_PUBLIC_TCP='80,443,8080,8443,23333,31423,43333'
            FW_PUBLIC_UDP='443,5353,31423'
        }

        firewall_detect_allowed_ports
        assert_eq '80,443,8080,8443,23333,31423,43333' "$FW_ALLOWED_TCP" "TCP 应合并两种节点及其他放行来源"
        assert_eq '443,5353,31423' "$FW_ALLOWED_UDP" "UDP 应合并所有放行来源"
        assert_eq '' "$FW_OTHER_PUBLIC_TCP" "其他公网 TCP 应扣除默认端口及已分类来源"
        assert_eq '443' "$FW_OTHER_PUBLIC_UDP" "其他公网 UDP 应扣除节点与额外端口"
    )
}

test_stopped_public_service_is_removed_unless_extra() {
    (
        local detected_tcp='80,8081' detected_udp='443'
        FW_EXTRA_TCP='8443'
        FW_EXTRA_UDP='5353'
        ssh_effective_ports_csv() { printf '%s\n' 23333; }
        ssh_listening_ports_csv() { printf '%s\n' 23333; }
        require_valid_node_state_if_present() { :; }
        protocol_visible_exists() { return 1; }
        firewall_detect_docker_ports() {
            FW_DOCKER_PUBLIC_TCP=''
            FW_DOCKER_PUBLIC_UDP=''
            : "$FW_DOCKER_PUBLIC_TCP" "$FW_DOCKER_PUBLIC_UDP"
        }
        firewall_detect_public_listeners() {
            FW_PUBLIC_TCP="$detected_tcp"
            FW_PUBLIC_UDP="$detected_udp"
        }

        firewall_detect_allowed_ports
        assert_eq '80,443,8081,8443,23333' "$FW_ALLOWED_TCP" "运行中的公网服务应自动放行"
        assert_eq '8081' "$FW_OTHER_PUBLIC_TCP"
        assert_eq '443,5353' "$FW_ALLOWED_UDP" "运行中的公网 UDP 服务应自动放行"

        detected_tcp=''
        detected_udp=''
        firewall_detect_allowed_ports
        assert_eq '80,443,8443,23333' "$FW_ALLOWED_TCP" "只应移除已停止的普通服务，保留默认端口"
        assert_eq '5353' "$FW_ALLOWED_UDP" "自定义 UDP 应在服务停止后继续保留"
    )
}

test_default_tcp_only_applies_to_host_input() {
    (
        local dir="$TEST_TMP/default-tcp"
        mkdir -p "$dir"
        FIREWALL_CONFIG="$dir/firewall.nft"
        firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
        firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''; }
        firewall_detect_docker_ports() { :; }
        firewall_detect_public_listeners() { FW_PUBLIC_TCP=''; FW_PUBLIC_UDP=''; }

        refresh_firewall_apply_desired_state initial 0 '' ''
        assert_eq '22,80,443,8443' "$FW_ALLOWED_TCP"
        assert_eq '' "$FW_ALLOWED_UDP"
        firewall_show_port_summary > "$dir/summary"
        assert_file_contains "$dir/summary" '默认 TCP：80,443,8443'
        firewall_write_state_file "$dir/firewall.env"
        assert_file_contains "$dir/firewall.env" '^EXTRA_TCP_PORTS=$'
        refresh_firewall_apply_desired_state confirmed 0 '' ''
        firewall_write_config "$FIREWALL_CONFIG"
        assert_file_contains "$FIREWALL_CONFIG" '^        tcp dport \{ 22, 80, 443, 8443 \} accept$'
        assert_file_not_contains "$FIREWALL_CONFIG" 'extra_tcp_dnat_ports|docker[46]_tcp_ports|^ +udp dport '

        # 手动放行重叠端口仍具有原来的 DNAT 语义，清空后只保留主机默认规则。
        refresh_firewall_apply_desired_state confirmed 1 '443,9000' ''
        firewall_write_config "$dir/extra.nft"
        assert_eq '22,80,443,8443,9000' "$FW_ALLOWED_TCP"
        firewall_config_port_set_matches "$dir/extra.nft" extra_tcp_dnat_ports '443,9000'
        refresh_firewall_apply_desired_state confirmed 1 '' ''
        firewall_write_config "$dir/clear.nft"
        cmp -s "$FIREWALL_CONFIG" "$dir/clear.nft" || fail '清空额外端口后必须恢复默认规则'

        firewall_detect_managed_ports() { FW_SSH_PORTS=443; FW_NODE_TCP='80,8443'; FW_NODE_UDP=8443; }
        firewall_detect_allowed_ports
        assert_eq '80,443,8443' "$FW_ALLOWED_TCP" 'SSH 和节点与默认端口重叠时只放行一次'
        assert_eq '8443' "$FW_ALLOWED_UDP" '保留节点自己的 UDP 放行'
    )
}

test_default_tcp_migration_and_port_transitions() {
    (
        local dir="$TEST_TMP/default-transition"
        RUNTIME_DIR="$dir/run"
        mkdir -p "$RUNTIME_DIR"
        FIREWALL_CONFIG="$dir/firewall.nft"
        prepare_runtime_dir() { :; }
        firewall_active_config_ready_for_sync() { :; }
        firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
        firewall_detect_managed_ports() { FW_SSH_PORTS=23333; FW_NODE_TCP=''; FW_NODE_UDP=''; }
        firewall_detect_docker_ports() { :; }
        firewall_detect_public_listeners() { FW_PUBLIC_TCP=''; FW_PUBLIC_UDP=''; }
        firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
        firewall_install_managed_file() { cp "$1" "$2"; }
        firewall_apply_config_file() { cmp -s "$1" "$dir/before.nft"; }
        nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$FIREWALL_CONFIG"; }
        ssh_effective_ports_csv() { printf '23333\n'; }
        ssh_listening_ports_csv() { printf '23333\n'; }

        # 旧规则即使恰好放行相同端口，也不能据此推断已启用默认策略。
        FW_ALLOWED_TCP='80,443,8443,23333'
        FW_ALLOWED_UDP=''
        firewall_write_config "$FIREWALL_CONFIG"
        firewall_sync_target_ports '' '' '80,443,8443' '' 1
        assert_eq '23333' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        firewall_sync_active_config '' '' 1
        assert_eq '23333' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        refresh_firewall_apply_desired_state confirmed 1 '' ''
        assert_eq '23333' "$FW_ALLOWED_TCP" '旧配置清空额外端口不得隐式启用新默认值'

        refresh_firewall_apply_desired_state confirmed 0 '' ''
        firewall_write_config "$FIREWALL_CONFIG"
        assert_eq '80,443,8443,23333' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        cp "$FIREWALL_CONFIG" "$dir/before.nft"
        firewall_prepare_port_transition 4444 '' 443 ''
        firewall_abort_port_transition
        cmp -s "$FIREWALL_CONFIG" "$dir/before.nft" || fail '端口过渡回滚必须保留默认规则'
        firewall_sync_active_config '' '' 1
        firewall_prepare_port_transition 4444 '' '80,443,8443' ''
        firewall_complete_port_transition
        assert_eq '80,443,4444,8443,23333' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq '' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
    )
}

emit_live_firewall_table_sample() {
    cat <<'EOF'
table inet vpsbox {
    set docker4_tcp_ports {
        type inet_service
        elements = { 18080 }
    }
    set docker6_udp_ports {
        type inet_service
        elements = { 18443 }
    }
    set extra_tcp_dnat_ports {
        type inet_service
        elements = { 20000 }
    }
    chain input {
        type filter hook input priority filter; policy drop;
        meta nfproto ipv4 udp sport 67 udp dport 68 accept
        meta nfproto ipv6 udp sport 547 udp dport 546 accept
        tcp dport { 23333, 31423 } accept
        udp dport 31423 accept
    }
    chain docker_port_guard {
        meta l4proto tcp ct original proto-dst @extra_tcp_dnat_ports accept
        meta nfproto ipv4 meta l4proto tcp oifname @docker_bridge_ifaces ct original proto-dst @docker4_tcp_ports accept
        meta l4proto tcp drop
        meta nfproto ipv6 meta l4proto udp oifname @docker_bridge_ifaces ct original proto-dst @docker6_udp_ports accept
        meta l4proto udp drop
        drop
    }
    chain docker_forward {
        type filter hook forward priority -1; policy accept;
        ct direction original ct status dnat jump docker_port_guard
    }
}
EOF
}

set_minimal_live_match_expectations() {
    FW_ALLOWED_TCP='22,80,443,8443'
    FW_ALLOWED_UDP='443'
    FW_DOCKER_PUBLIC4_TCP=''
    FW_DOCKER_PUBLIC4_UDP=''
    FW_DOCKER_PUBLIC6_TCP=''
    FW_DOCKER_PUBLIC6_UDP=''
    FW_DOCKER_PROXY4_TCP=''
    FW_DOCKER_PROXY4_UDP=''
    FW_DOCKER_PROXY6_TCP=''
    FW_DOCKER_PROXY6_UDP=''
    FW_DOCKER_BRIDGES=''
    FW_EXTRA_TCP=''
    FW_EXTRA_UDP=''
}

emit_numeric_live_table_fixture() {
    cat <<EOF
table inet vpsbox {
$([ "${LIVE_MATCH_DRIFT:-}" != unexpected-set ] || printf '%s\n' \
'    set unexpected_ports {' \
'        type inet_service' \
'        elements = { 9999 }' \
'    }')
    chain input {
        type filter hook input priority filter; policy drop;
        ct state 0x1 drop
        ct state 0x2,0x4 accept
        iifname "lo" accept
        ip protocol 1 accept
        meta l4proto 58 accept
        meta nfproto 2 udp sport 67 udp dport 68 accept
        meta nfproto 10 udp sport 547 udp dport 546 accept
        tcp dport { 22, 80, 443, 8443 } accept
        udp dport 443 accept
    }
    chain docker_port_guard {
        meta l4proto 6 drop
        meta l4proto 17 drop
        drop
    }
    chain docker_forward {
        type filter hook forward priority -1; policy accept;
        ct state 0x2,0x4 accept
        ct direction 0 ct status 0x20 jump docker_port_guard
    }
}
EOF
}

emit_numeric_live_input_fixture() {
    local priority=filter tcp='22, 80, 443, 8443'
    [ "${LIVE_MATCH_DRIFT:-}" != input-priority ] || priority=10
    [ "${LIVE_MATCH_DRIFT:-}" != missing-default ] || tcp='22, 80, 443'
    cat <<EOF
table inet vpsbox {
    chain input {
        type filter hook input priority $priority; policy drop;
        ct state 0x1 drop
        ct state 0x2,0x4 accept
        iifname "lo" accept
        ip protocol 1 accept
        meta l4proto 58 accept
        meta nfproto 2 udp sport 67 udp dport 68 accept
        meta nfproto 10 udp sport 547 udp dport 546 accept
        tcp dport { $tcp } accept
        udp dport 443 accept
    }
}
EOF
}

emit_numeric_live_guard_fixture() {
    cat <<'EOF'
table inet vpsbox {
    chain docker_port_guard {
        meta l4proto 6 drop
        meta l4proto 17 drop
        drop
    }
}
EOF
}

emit_numeric_live_forward_fixture() {
    cat <<EOF
table inet vpsbox {
    chain docker_forward {
        type filter hook forward priority -1; policy accept;
$([ "${LIVE_MATCH_DRIFT:-}" = forward-rule ] || printf '%s\n' '        ct state 0x2,0x4 accept')
        ct direction 0 ct status 0x20 jump docker_port_guard
    }
}
EOF
}

mock_numeric_live_nft() {
    case "$*" in
        '-nn list table inet vpsbox') emit_numeric_live_table_fixture ;;
        '-nn list chain inet vpsbox input') emit_numeric_live_input_fixture ;;
        '-nn list chain inet vpsbox docker_port_guard') emit_numeric_live_guard_fixture ;;
        '-nn list chain inet vpsbox docker_forward') emit_numeric_live_forward_fixture ;;
        'list chain inet vpsbox output'|'list set inet vpsbox '*) return 1 ;;
        *) return 1 ;;
    esac
}

test_live_config_match_accepts_numeric_nft_snapshot() {
    (
        set_minimal_live_match_expectations
        LIVE_MATCH_DRIFT=''
        firewall_runtime_enabled() { return 0; }
        nft() { mock_numeric_live_nft "$@"; }

        firewall_live_config_matches_expected ||
            fail "与期望一致的 nft -nn 规则快照应通过 live 配置校验"
    )
}

test_live_config_match_rejects_critical_drift() {
    (
        local drift
        set_minimal_live_match_expectations
        firewall_runtime_enabled() { return 0; }
        nft() { mock_numeric_live_nft "$@"; }

        for drift in input-priority forward-rule unexpected-set missing-default; do
            LIVE_MATCH_DRIFT="$drift"
            if firewall_live_config_matches_expected; then
                fail "live 配置校验必须拒绝漂移：$drift"
            fi
        done
    )
}

test_view_rules_reads_live_nft_instead_of_current_listeners() {
    (
        local output="$TEST_TMP/firewall-live-view.out"
        forbid_init
        firewall_runtime_enabled() { return 0; }
        firewall_persistence_state() { printf '已启用\n'; }
        firewall_detect_allowed_ports() { forbid "查看实际规则不得重新扫描当前监听"; }
        nft() {
            [ "$*" = '-nn list table inet vpsbox' ] || return 1
            emit_live_firewall_table_sample
        }

        firewall_view_rules > "$output"

        grep -A2 '^ 主机入站$' "$output" | grep -q '^ TCP: 23333,31423$' || fail '主机入站 TCP 端口不符'
        grep -A2 '^ 主机入站$' "$output" | grep -q '^ UDP: 31423$' || fail '主机入站 UDP 端口不符'
        grep -A2 '^ Docker 转发$' "$output" | grep -q '^ TCP: 18080$' || fail 'Docker 转发 TCP 端口不符'
        grep -A2 '^ Docker 转发$' "$output" | grep -q '^ UDP: 18443$' || fail 'Docker 转发 UDP 端口不符'
        grep -A2 '^ 自定义 DNAT$' "$output" | grep -q '^ TCP: 20000$' || fail '额外 DNAT TCP 端口不符'
        assert_file_not_contains "$output" '(^|[^0-9])(68|546|80|443|8443)([^0-9]|$)' \
            "未实际放行的新监听和 DHCP 客户端端口不得显示"
        assert_no_forbidden "查看实际规则时重新扫描了当前监听"
    )
}

test_view_rules_inactive_reports_no_live_ports_without_scanning() {
    (
        local output="$TEST_TMP/firewall-inactive-view.out"
        forbid_init
        firewall_runtime_enabled() { return 1; }
        firewall_runtime_state() { printf '配置存在但未运行\n'; }
        firewall_persistence_state() { printf '已启用\n'; }
        firewall_detect_allowed_ports() { forbid "停用防火墙的查看操作不得扫描期望端口"; }
        nft() { forbid "停用防火墙时不得读取不存在的 live 表"; }

        firewall_view_rules > "$output"

        grep -A2 '^ 主机入站$' "$output" | grep -q '^ TCP: -$' || fail '主机入站 TCP 端口不符'
        assert_file_contains "$output" '配置存在但未运行'
        assert_file_contains "$output" '当前没有正在生效的 vpsbox 防火墙规则'
        assert_no_forbidden "停用防火墙的查看操作读取了 live 表或扫描了期望端口"
    )
}

test_view_rules_distinguishes_missing_and_unknown_table() {
    (
        local probe out="$TEST_TMP/unknown-table"
        FIREWALL_CONFIG="$TEST_TMP/configured.nft"
        : > "$FIREWALL_CONFIG"
        firewall_snapshot_persistence_state() { return 1; }
        nft() {
            [ "$*" = 'list tables' ] || return 1
            case "$probe" in
                failed) return 1 ;;
                partial) echo 'table inet vpsbox' ;;
                absent) echo 'table inet other' ;;
            esac
        }
        for probe in failed partial; do
            if firewall_view_rules > "$out" 2>&1; then fail "无法判明状态时不应显示空列表 $probe"; fi
            assert_file_contains "$out" '无法确认'
            assert_file_not_contains "$out" '当前没有正在生效|主机入站'
        done
        probe=absent
        firewall_view_rules > "$out"
        assert_file_contains "$out" '配置存在但未运行'
        assert_file_contains "$out" '开机自启动 +无法确认'
    )
}

test_firewall_port_columns_wrap_without_splitting_ports() {
    assert_eq $' 自定义      10001,10002     30001,30002\n             10003           30003,30004\n                             30005' \
        "$(ui_port_row 自定义 10001,10002,10003 30001,30002,30003,30004,30005)"
    assert_eq $' Docker      3000,8080       -\n             8081,9000' \
        "$(ui_port_row Docker 3000,8080,8081,9000 '')"
}

test_firewall_menu_distinguishes_scan_failure_from_empty() {
    (
        local out="$TEST_TMP/menu-scan" scan_status
        forbid_init
        FIREWALL_CONFIG="$TEST_TMP/unused.nft"
        firewall_load_menu_state() { :; }
        firewall_runtime_state() { echo 未启用; }
        firewall_persistence_state() { echo 未启用; }
        ssh_effective_ports_csv() { echo 22; }
        ssh_listening_ports_csv() { echo 22; }
        load_protocol_state() { return 1; }
        protocol_node_status() { echo absent; }
        clear() { :; }
        docker() { forbid '不应访问未经确认的 Docker 端点'; }
        docker_with_timeout() { forbid '不应访问未经确认的 Docker 端点'; }
        collect_listening_sockets() { return "$scan_status"; }
        scan_status=1
        DOCKER_HOST=tcp://example.invalid:2375 firewall_menu <<< 0 > "$out"
        assert_no_forbidden '菜单在检查连接之前探测了 Docker'
        assert_file_contains "$out" 'Docker +无法确认'
        assert_file_contains "$out" '其他公网 +.* +无法确认$'
        scan_status=0
        firewall_detect_docker_ports() { return 2; }
        firewall_menu <<< 0 > "$out"
        assert_file_contains "$out" 'Docker +daemon 不可用'
        assert_file_contains "$out" '其他公网 +.* +-$'
        assert_file_contains "$out" '^ 节点 +- +-$'
        protocol_node_status() { echo damaged; }
        firewall_menu <<< 0 > "$out"
        assert_file_contains "$out" '^ 节点 +无法确认 +无法确认$'
        assert_file_contains "$out" '^ 其他公网 +无法确认 +无法确认$'
    )
}

test_firewall_ssh_sources_match_menu_and_reject_partial_results() {
    local out="$TEST_TMP/ssh-sources.out" fault
    FIREWALL_CONFIG="$TEST_TMP/no-firewall.nft"
    firewall_load_menu_state() { :; }
    firewall_runtime_state() { echo 未启用; }
    firewall_persistence_state() { echo 未启用; }
    require_valid_node_state_if_present() { :; }
    protocol_visible_exists() { return 1; }
    load_protocol_state() { return 1; }
    protocol_node_status() { echo absent; }
    clear() { :; }
    firewall_detect_docker_ports() { return 2; }
    firewall_detect_public_listeners() { FW_PUBLIC_TCP=22,23333,4567; FW_PUBLIC_UDP=''; }
    sshd_effective_config() {
        echo 'port 23333'
        if [ "$fault" = invalid ]; then echo 'port 70000'; fi
        [ "$fault" != config ]
    }
    ssh_listening_ports_csv() { echo 22; [ "$fault" != listeners ]; }
    forbid_init
    firewall_sync_target_ports() { forbid 'SSH 来源不完整不得收窄临时放行'; }
    for fault in config invalid listeners; do
        if firewall_detect_managed_ports 2>/dev/null; then fail "读取失败仍采信 SSH 端口：$fault"; fi
        if ssh_firewall_sync_current_safe_ports; then fail "读取失败仍允许对账：$fault"; fi
        if [ "$fault" != listeners ]; then
            assert_eq 未知 "$(ssh_port_state)"
            if port_is_effective_ssh_port 22; then fail '不完整配置不得判定端口归属'; else assert_eq 2 "$?"; fi
        fi
        firewall_menu <<< 0 > "$out"
        assert_file_contains "$out" 'SSH +无法确认'
        assert_file_contains "$out" '其他公网 +无法确认'
    done
    assert_no_forbidden
    fault=none
    firewall_detect_managed_ports
    assert_eq 22,23333 "$FW_SSH_PORTS"
    firewall_menu <<< 0 > "$out"
    assert_file_contains "$out" "SSH +$FW_SSH_PORTS +-$"
    assert_file_contains "$out" '其他公网 +4567 +-$'
}

test_view_rules_accepts_normalized_forward_priority_expression() {
    (
        local output="$TEST_TMP/firewall-normalized-forward-priority.out"
        firewall_runtime_enabled() { return 0; }
        firewall_persistence_state() { printf '已启用\n'; }
        nft() {
            [ "$*" = '-nn list table inet vpsbox' ] || return 1
            emit_live_firewall_table_sample | sed 's/hook forward priority -1; policy accept;/hook forward priority filter - 1; policy accept;/'
        }

        firewall_view_rules > "$output"
        grep -A2 '^ Docker 转发$' "$output" | grep -q '^ TCP: 18080$' || fail 'Docker 转发 TCP 端口不符'
        assert_file_contains "$output" '^ ● 运行中 [|] nftables '
    )
}

test_view_rules_rejects_unhooked_or_permissive_base_chains() {
    (
        local output="$TEST_TMP/firewall-invalid-input-base.out"
        firewall_runtime_enabled() { return 0; }
        firewall_persistence_state() { printf '已启用\n'; }
        nft() {
            [ "$*" = '-nn list table inet vpsbox' ] || return 1
            emit_live_firewall_table_sample | sed 's/hook input priority filter; policy drop;/hook input priority filter; policy accept;/'
        }

        if firewall_view_rules > "$output" 2>&1; then
            fail "policy accept 的 input 链不得被报告为正在生效的放行规则"
        fi
        assert_file_contains "$output" '无法可靠读取当前 nftables 放行规则'
    )
    (
        local output="$TEST_TMP/firewall-invalid-forward-base.out"
        firewall_runtime_enabled() { return 0; }
        firewall_persistence_state() { printf '已启用\n'; }
        nft() {
            [ "$*" = '-nn list table inet vpsbox' ] || return 1
            emit_live_firewall_table_sample | sed 's/hook forward priority -1; policy accept;/hook forward priority 0; policy accept;/'
        }

        if firewall_view_rules > "$output" 2>&1; then
            fail "未使用受管优先级的 forward 链不得被报告为有效 Docker 转发规则"
        fi
        assert_file_contains "$output" '无法可靠读取当前 nftables 放行规则'
    )
}

test_firewall_table_parsers_consume_large_trailing_input() {
    local table body rules i

    table="$(
        emit_live_firewall_table_sample
        for ((i = 0; i < 12000; i++)); do
            printf '# trailing filler for pipefail regression %05d\n' "$i"
        done
    )"
    body="$(printf '%s\n' "$table" | firewall_set_body_lines docker4_tcp_ports)" ||
        fail "set 解析器不得因提前关闭大型输入管道而触发 pipefail"
    rules="$(printf '%s\n' "$table" | firewall_chain_rule_lines input)" ||
        fail "chain 解析器不得因提前关闭大型输入管道而触发 pipefail"
    [[ "$body" == *'elements = { 18080 }'* ]] ||
        fail "大型表中的端口 set 未正确解析"
    [[ "$rules" == *'tcp dport { 23333, 31423 } accept'* ]] ||
        fail "大型表中的 input 规则未正确解析"
}

test_systemd_enabled_inactive_firewalld_conflict() {
    (
        # Consumed by firewall_firewalld_enabled_or_active from the sourced script.
        # shellcheck disable=SC2034
        OS=debian
        is_systemd() { return 0; }
        systemctl() {
            case "${1:-}" in
                is-active) return 1 ;;
                is-enabled) return 0 ;;
                *) return 1 ;;
            esac
        }

        if firewall_check_conflicts >/dev/null 2>&1; then
            fail "systemd 中已启用但未运行的 firewalld 应被识别为冲突"
        fi
    )
}

test_openrc_enabled_inactive_firewalld_conflict() {
    local runlevels="$TEST_TMP/openrc-runlevels"

    require_real_symlink directory || return "$?"
    mkdir -p "$runlevels/default"
    ln -s /etc/init.d/firewalld "$runlevels/default/firewalld"
    firewall_openrc_service_enabled firewalld "$runlevels" ||
        fail "OpenRC runlevel 中的 firewalld 启用链接应被识别"

    (
        # Consumed by firewall_firewalld_enabled_or_active from the sourced script.
        # shellcheck disable=SC2034
        OS=alpine
        is_systemd() { return 1; }
        rc-service() { return 1; }
        firewall_openrc_service_enabled() { return 0; }

        if firewall_check_conflicts >/dev/null 2>&1; then
            fail "OpenRC 中已启用但未运行的 firewalld 应被识别为冲突"
        fi
    )
}

test_case_pid_registry_survives_nested_subshell() {
    local pid start_ticks

    cleanup_case_pids
    sleep 30 &
    pid=$!
    (
        record_case_pid "$pid"
    )

    [ -z "$CASE_PIDS" ] ||
        fail "嵌套子 Shell 的变量不应被误认为已回传父 Shell"
    kill -0 "$pid" 2>/dev/null || fail "清理验证前测试进程应仍在运行"
    cleanup_case_pids
    if kill -0 "$pid" 2>/dev/null; then
        fail "共享 PID 文件必须允许父 Shell 清理子 Shell 登记的进程"
    fi

    sleep 30 &
    pid=$!
    start_ticks="$(process_start_ticks "$pid")"
    printf '%s %s\n' "$pid" "$((start_ticks + 1))" >> "$CASE_PID_FILE"
    cleanup_case_pids
    kill -0 "$pid" 2>/dev/null ||
        fail "清理器不得终止启动时间不匹配的复用 PID"
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

test_bounded_background_processes_release_lock() {
    local case_dir="$TEST_TMP/bounded-lock" driver ready lock child_count=0
    local driver_pid descendants pid

    require_command flock || return "$?"
    require_linux_proc || return "$?"
    mkdir -p "$case_dir"
    driver="$case_dir/driver.sh"
    ready="$case_dir/ready"
    lock="$case_dir/menu.lock"
    cat > "$driver" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$REPO_DIR/vpsbox.sh"
PACKAGE_KILL_GRACE=1
exec 200<>"$LOCK_TARGET"
flock 200
run_bounded_in_new_session 20 sh -c 'printf ready > "$1"; sleep 30' sh "$READY_FILE"
EOF
    chmod 700 "$driver"

    REPO_DIR="$REPO_DIR" LOCK_TARGET="$lock" READY_FILE="$ready" bash "$driver" &
    driver_pid=$!
    record_case_pid "$driver_pid"
    wait_for_file "$ready"
    for _ in {1..50}; do
        descendants="$(process_children "$driver_pid")"
        child_count="$(wc -w <<< "$descendants")"
        [ "$child_count" -ge 2 ] && break
        sleep 0.1
    done
    [ "$child_count" -ge 2 ] || fail "未观察到受限命令及其超时计时器"
    remember_process_tree "$driver_pid"
    for pid in $(process_children "$driver_pid"); do
        assert_fd_closed "$pid" 200 "受限命令或超时计时器继承了菜单锁"
    done

    kill -KILL "$driver_pid"
    wait "$driver_pid" 2>/dev/null || true
    assert_lock_available "$lock" "父菜单被 SIGKILL 后，后台受限命令仍占用 flock"
    cleanup_case_pids
}

run_provisional_bounded_cleanup_case() (
    local marker pid parent

    trap '[ -z "${marker:-}" ] || rm -f -- "$marker"' EXIT

    require_command setsid || return "$?"
    require_linux_proc || return "$?"
    marker="$(mktemp /tmp/vpsbox-command-timeout.test.XXXXXX)"
    printf '%s\n' pending > "$marker"
    parent="${BASHPID:-$$}"
    setsid sh -c 'sleep 30' &
    pid=$!
    record_case_pid "$pid"
    for _ in {1..50}; do
        bounded_process_group_is_direct_child "$pid" "$parent" && break
        sleep 0.02
    done
    bounded_process_group_is_direct_child "$pid" "$parent" ||
        fail "测试未观察到 bounded 直属独立会话"

    ACTIVE_BOUNDED_PID="$pid"
    # shellcheck disable=SC2034 # 被测清理函数通过动态作用域读取。
    ACTIVE_BOUNDED_START=""
    # shellcheck disable=SC2034 # 被测清理函数通过动态作用域读取。
    ACTIVE_BOUNDED_TIMER_PID=""
    # shellcheck disable=SC2034 # 被测清理函数通过动态作用域读取。
    ACTIVE_BOUNDED_MARKER="$marker"
    ACTIVE_BOUNDED_PARENT_PID="$parent"
    cleanup_active_bounded_command

    if bounded_session_has_processes "$pid"; then
        fail "身份登记完成前的退出清理必须终止 bounded 会话"
    fi
    [ ! -e "$marker" ] || fail "身份登记完成前的退出清理必须删除超时标记"
    assert_eq "" "$ACTIVE_BOUNDED_PID"
    assert_eq "" "$ACTIVE_BOUNDED_PARENT_PID"
    cleanup_case_pids
)

test_provisional_bounded_cleanup_terminates_direct_child_session() {
    run_provisional_bounded_cleanup_case
}

run_timeout_lock_case() {
    local name="$1" mode="$2"
    local case_dir="$TEST_TMP/$name" driver ready lock driver_pid pid
    local real_timeout test_path="$PATH"

    mkdir -p "$case_dir"
    driver="$case_dir/driver.sh"
    ready="$case_dir/ready"
    lock="$case_dir/menu.lock"
    if [ "$mode" = "busybox-fallback" ]; then
        real_timeout="$(command -v timeout)"
        mkdir -p "$case_dir/bin"
        cat > "$case_dir/bin/timeout" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-k" ]; then
    exit 125
fi
exec "$REAL_TIMEOUT" "$@"
EOF
        chmod 700 "$case_dir/bin/timeout"
        test_path="$case_dir/bin:$PATH"
    fi
    cat > "$driver" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$REPO_DIR/vpsbox.sh"
PACKAGE_KILL_GRACE=1
exec 200<>"$LOCK_TARGET"
flock 200
run_bounded_with_timeout 20 sh -c 'printf ready > "$1"; sleep 30' sh "$READY_FILE"
EOF
    chmod 700 "$driver"

    REPO_DIR="$REPO_DIR" LOCK_TARGET="$lock" READY_FILE="$ready" \
        REAL_TIMEOUT="${real_timeout:-}" PATH="$test_path" bash "$driver" &
    driver_pid=$!
    record_case_pid "$driver_pid"
    wait_for_file "$ready"
    remember_process_tree "$driver_pid"
    [ "$(wc -w <<< "$CASE_PIDS")" -ge 3 ] ||
        fail "未观察到 timeout 及其受限命令"
    for pid in $CASE_PIDS; do
        [ "$pid" = "$driver_pid" ] ||
            assert_fd_closed "$pid" 200 "timeout 兼容路径继承了菜单锁"
    done

    kill -KILL "$driver_pid"
    wait "$driver_pid" 2>/dev/null || true
    assert_lock_available "$lock" "父菜单被 SIGKILL 后，timeout 兼容路径仍占用 flock"
    cleanup_case_pids
}

test_timeout_processes_release_lock() {
    require_command flock || return "$?"
    require_linux_proc || return "$?"
    run_timeout_lock_case timeout-lock supported
}

test_busybox_timeout_fallback_releases_lock() {
    require_command flock || return "$?"
    require_linux_proc || return "$?"
    run_timeout_lock_case timeout-fallback busybox-fallback
}

test_watchdog_survives_parent_without_holding_lock() {
    local case_dir="$TEST_TMP/watchdog-lock" driver ready lock rollback_root snapshot
    local driver_pid watchdog child=""

    require_command flock || return "$?"
    require_linux_proc || return "$?"
    mkdir -p "$case_dir"
    driver="$case_dir/driver.sh"
    ready="$case_dir/ready"
    lock="$case_dir/menu.lock"
    rollback_root="$case_dir/state/firewall-rollbacks"
    snapshot="$rollback_root/firewall-rollback.test"
    cat > "$driver" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$REPO_DIR/vpsbox.sh"
FIREWALL_ROLLBACK_DIR="$FIREWALL_ROLLBACK_TARGET"
snapshot="$FIREWALL_ROLLBACK_DIR/firewall-rollback.test"
mkdir -p "$snapshot"
printf '%s\n' '#!/bin/sh' 'sleep 30' > "$snapshot/rollback.sh"
chmod 700 "$snapshot/rollback.sh"
exec 200<>"$LOCK_TARGET"
flock 200
firewall_start_rollback_watchdog "$snapshot"
cat "$snapshot/watchdog.pid" > "$WATCHDOG_FILE"
printf ready > "$READY_FILE"
wait "$(cat "$snapshot/watchdog.pid")"
EOF
    chmod 700 "$driver"

    REPO_DIR="$REPO_DIR" FIREWALL_ROLLBACK_TARGET="$rollback_root" LOCK_TARGET="$lock" \
        WATCHDOG_FILE="$case_dir/watchdog.pid" READY_FILE="$ready" bash "$driver" &
    driver_pid=$!
    record_case_pid "$driver_pid"
    wait_for_file "$ready"
    watchdog="$(cat "$case_dir/watchdog.pid")"
    record_case_pid "$watchdog"
    for _ in {1..50}; do
        child="$(process_children "$watchdog" | awk '{print $1}')"
        [ -n "$child" ] && break
        sleep 0.1
    done
    [ -n "$child" ] || fail "watchdog 未创建等待子进程"
    record_case_pid "$child"
    assert_fd_closed "$watchdog" 200 "防火墙 watchdog 继承了菜单锁"
    assert_fd_closed "$child" 200 "watchdog 的等待子进程继承了菜单锁"

    kill -KILL "$driver_pid"
    wait "$driver_pid" 2>/dev/null || true
    kill -0 "$watchdog" 2>/dev/null || fail "父菜单异常退出不应破坏防火墙 watchdog"
    assert_lock_available "$lock" "父菜单被 SIGKILL 后，防火墙 watchdog 仍占用 flock"
    cleanup_case_pids
    rm -rf -- "$snapshot"
}

test_stopped_docker_fixed_binding_is_public() {
    (
        docker() { :; }
        firewall_docker_available() { return 0; }
        firewall_validate_docker_daemon_mode() { return 0; }
        firewall_detect_docker_proxy_ports() { return 0; }
        firewall_docker_daemon_identity_unchanged() { return 0; }
        docker_with_timeout() {
            case "$*" in
                "context show") printf '%s\n' default ;;
                "context inspect --format {{.Endpoints.docker.Host}} default") printf '%s\n' unix:///var/run/docker.sock ;;
                "info --format {{json .SecurityOptions}}") printf '%s\n' '[]' ;;
                "info --format {{.Swarm.LocalNodeState}}") printf '%s\n' inactive ;;
                "ps -aq") printf '%s\n' stopped-container ;;
                "inspect --format {{.HostConfig.NetworkMode}} stopped-container") printf '%s\n' bridge ;;
                "inspect --format {{.HostConfig.PublishAllPorts}} stopped-container") printf '%s\n' false ;;
                "inspect --format {{range \$port, \$bindings := .HostConfig.PortBindings}}{{range \$bindings}}{{printf \"%s|%s|%s\\n\" \$port .HostIp .HostPort}}{{end}}{{end}} stopped-container")
                    printf '%s\n' '80/tcp|0.0.0.0|8080'
                    ;;
                "inspect --format {{.State.Running}} stopped-container") printf '%s\n' false ;;
                "network ls --format {{.ID}}|{{.Name}}|{{.Driver}}") : ;;
                *)
                    printf 'unexpected docker call: %s\n' "$*" >&2
                    return 1
                    ;;
            esac
        }

        firewall_detect_docker_ports || fail "停止容器的固定映射应能完成检测"
        assert_eq 8080 "$FW_DOCKER_TCP" "固定映射应进入 Docker TCP 端口集合"
        assert_eq 8080 "$FW_DOCKER_PUBLIC4_TCP" "0.0.0.0 固定映射应进入 IPv4 公网端口集合"
        assert_eq 8080 "$FW_DOCKER_PUBLIC_TCP" "停止容器的公网固定映射不得被遗漏"
    )
}

test_stopped_docker_fixed_binding_without_host_ip_is_rejected() {
    (
        local output="$TEST_TMP/docker-stopped-empty-host-ip.out"
        local snapshot_var

        docker() { :; }
        firewall_docker_available() { return 0; }
        firewall_validate_docker_daemon_mode() { return 0; }
        firewall_detect_docker_proxy_ports() { return 0; }
        firewall_docker_daemon_identity_unchanged() { return 0; }
        docker_with_timeout() {
            case "$*" in
                "context show") printf '%s\n' default ;;
                "context inspect --format {{.Endpoints.docker.Host}} default") printf '%s\n' unix:///var/run/docker.sock ;;
                "info --format {{json .SecurityOptions}}") printf '%s\n' '[]' ;;
                "info --format {{.Swarm.LocalNodeState}}") printf '%s\n' inactive ;;
                "ps -aq") printf '%s\n' stopped-container ;;
                "inspect --format {{.HostConfig.NetworkMode}} stopped-container") printf '%s\n' bridge ;;
                "inspect --format {{.HostConfig.PublishAllPorts}} stopped-container") printf '%s\n' false ;;
                "inspect --format {{range \$port, \$bindings := .HostConfig.PortBindings}}{{range \$bindings}}{{printf \"%s|%s|%s\\n\" \$port .HostIp .HostPort}}{{end}}{{end}} stopped-container")
                    printf '%s\n' '80/tcp||8080'
                    ;;
                "inspect --format {{.State.Running}} stopped-container") printf '%s\n' false ;;
                *)
                    printf 'unexpected docker call: %s\n' "$*" >&2
                    return 1
                    ;;
            esac
        }

        for snapshot_var in \
            FW_DOCKER_TCP FW_DOCKER_UDP FW_DOCKER_PUBLIC_TCP FW_DOCKER_PUBLIC_UDP \
            FW_DOCKER_PUBLIC4_TCP FW_DOCKER_PUBLIC4_UDP \
            FW_DOCKER_PUBLIC6_TCP FW_DOCKER_PUBLIC6_UDP \
            FW_DOCKER_PROXY4_TCP FW_DOCKER_PROXY4_UDP \
            FW_DOCKER_PROXY6_TCP FW_DOCKER_PROXY6_UDP \
            FW_DOCKER_BRIDGES FW_DOCKER_DAEMON_PID FW_DOCKER_DAEMON_START_TICKS; do
            printf -v "$snapshot_var" '%s' stale
        done
        FW_DOCKER_HOST_NETWORK=1
        FW_DOCKER_DYNAMIC_PORT=1
        FW_DOCKER_DIRECT_NETWORK=1
        FW_DOCKER_CUSTOM_BRIDGE=1

        if firewall_detect_docker_ports >"$output" 2>&1; then
            fail "停止容器的固定 HostPort 缺少 HostIp 时不得猜测公网绑定范围"
        fi
        assert_file_contains "$output" '固定宿主机端口但未指定绑定地址'
        assert_file_contains "$output" '请启动该容器后重试'
        for snapshot_var in \
            FW_DOCKER_TCP FW_DOCKER_UDP FW_DOCKER_PUBLIC_TCP FW_DOCKER_PUBLIC_UDP \
            FW_DOCKER_PUBLIC4_TCP FW_DOCKER_PUBLIC4_UDP \
            FW_DOCKER_PUBLIC6_TCP FW_DOCKER_PUBLIC6_UDP \
            FW_DOCKER_PROXY4_TCP FW_DOCKER_PROXY4_UDP \
            FW_DOCKER_PROXY6_TCP FW_DOCKER_PROXY6_UDP \
            FW_DOCKER_BRIDGES FW_DOCKER_DAEMON_PID FW_DOCKER_DAEMON_START_TICKS; do
            assert_eq "" "${!snapshot_var}" "失败的 Docker 探测不得提交 $snapshot_var"
        done
        assert_eq 0 "$FW_DOCKER_HOST_NETWORK"
        assert_eq 0 "$FW_DOCKER_DYNAMIC_PORT"
        assert_eq 0 "$FW_DOCKER_DIRECT_NETWORK"
        assert_eq 0 "$FW_DOCKER_CUSTOM_BRIDGE"
    )
}

test_stopped_docker_requires_explicit_ignore_for_full_update() {
    (
        local output="$TEST_TMP/docker-stopped-ignore.out"
        local calls=0

        firewall_detect_docker_ports() {
            calls=$((calls + 1))
            return 2
        }
        FW_DOCKER_STOPPED_IGNORED=0

        set +e
        firewall_detect_docker_ports_for_update initial <<< "" >"$output" 2>&1
        local status=$?
        set -e
        assert_eq 3 "$status" "默认回车不得忽略已停止的 Docker daemon"
        assert_eq 0 "$FW_DOCKER_STOPPED_IGNORED"

        : >"$output"
        firewall_detect_docker_ports_for_update initial <<< "y" >"$output" 2>&1 ||
            fail "用户明确输入 y 后应允许本次忽略已停止的 Docker daemon"
        assert_eq 1 "$FW_DOCKER_STOPPED_IGNORED"
        assert_file_contains "$output" '启动 Docker 后必须再次执行 \[1\]'

        firewall_detect_docker_ports_for_update confirmed </dev/null >>"$output" 2>&1 ||
            fail "确认后的二次扫描应复用同一次明确忽略决定"
        assert_eq 3 "$calls" "默认拒绝、首次允许和二次扫描都应重新确认 daemon 仍未运行"
    )
    (
        local output="$TEST_TMP/docker-active-unreadable.out"

        firewall_detect_docker_ports() { return 1; }
        FW_DOCKER_STOPPED_IGNORED=0
        if firewall_detect_docker_ports_for_update initial <<< "y" >"$output" 2>&1; then
            fail "活跃但不可读取的 Docker daemon 不得通过交互降级忽略"
        fi
        assert_eq 0 "$FW_DOCKER_STOPPED_IGNORED"
    )
}

test_additive_config_builder_adds_tcp_without_rebuilding_other_rules() {
    local source="$TEST_TMP/additive-tcp-old.nft"
    local dest="$TEST_TMP/additive-tcp-new.nft"

    FW_ALLOWED_TCP="443,6384,8080"
    FW_ALLOWED_UDP=""
    FW_EXTRA_TCP="8080"
    FW_EXTRA_UDP=""
    FW_DOCKER_PUBLIC4_TCP=""
    FW_DOCKER_PUBLIC4_UDP=""
    FW_DOCKER_PUBLIC6_TCP=""
    FW_DOCKER_PUBLIC6_UDP=""
    FW_DOCKER_PROXY4_TCP=""
    FW_DOCKER_PROXY4_UDP=""
    FW_DOCKER_PROXY6_TCP=""
    FW_DOCKER_PROXY6_UDP=""
    FW_DOCKER_BRIDGES=""
    : "$FW_ALLOWED_TCP" "$FW_ALLOWED_UDP" "$FW_DOCKER_PUBLIC4_UDP" \
        "$FW_DOCKER_PUBLIC6_TCP" "$FW_DOCKER_PUBLIC6_UDP" \
        "$FW_DOCKER_PROXY4_TCP" "$FW_DOCKER_PROXY4_UDP" \
        "$FW_DOCKER_PROXY6_TCP" "$FW_DOCKER_PROXY6_UDP" "$FW_DOCKER_BRIDGES"
    firewall_write_config "$source"
    firewall_config_additive_shape_valid "$source" 8080 "" ||
        fail "受管防火墙配置应满足 TCP 轻量新增前置结构"

    FW_EXTRA_TCP="8080,8443"
    firewall_build_config_with_added_ports "$source" "$dest" tcp

    assert_file_contains "$dest" '^[[:space:]]*tcp dport \{ 443, 6384, 8080, 8443 \} accept$'
    assert_file_contains "$dest" '^[[:space:]]*set extra_tcp_dnat_ports \{$'
    assert_file_contains "$dest" '^[[:space:]]*elements = \{ 8080, 8443 \}$'
    assert_eq 1 "$(grep -Fxc '        meta l4proto tcp ct original proto-dst @extra_tcp_dnat_ports accept' "$dest")" \
        "TCP Docker DNAT 放行规则应恰好一条"
    assert_file_contains "$dest" '^# Managed by vpsbox\.' "轻量更新不得替换其他受管规则"
}

test_additive_config_builder_creates_first_udp_rule_and_set() {
    local source="$TEST_TMP/additive-udp-old.nft"
    local dest="$TEST_TMP/additive-udp-new.nft"

    FW_ALLOWED_TCP="6384"
    FW_ALLOWED_UDP=""
    FW_EXTRA_TCP=""
    FW_EXTRA_UDP=""
    FW_DOCKER_PUBLIC4_TCP=""
    FW_DOCKER_PUBLIC4_UDP=""
    FW_DOCKER_PUBLIC6_TCP=""
    FW_DOCKER_PUBLIC6_UDP=""
    FW_DOCKER_PROXY4_TCP=""
    FW_DOCKER_PROXY4_UDP=""
    FW_DOCKER_PROXY6_TCP=""
    FW_DOCKER_PROXY6_UDP=""
    FW_DOCKER_BRIDGES=""
    : "$FW_ALLOWED_TCP" "$FW_ALLOWED_UDP" "$FW_DOCKER_PUBLIC4_UDP" \
        "$FW_DOCKER_PUBLIC6_TCP" "$FW_DOCKER_PUBLIC6_UDP" \
        "$FW_DOCKER_PROXY4_TCP" "$FW_DOCKER_PROXY4_UDP" \
        "$FW_DOCKER_PROXY6_TCP" "$FW_DOCKER_PROXY6_UDP" "$FW_DOCKER_BRIDGES"
    firewall_write_config "$source"
    firewall_config_additive_shape_valid "$source" "" "" ||
        fail "受管防火墙配置应满足首次 UDP 轻量新增前置结构"

    FW_EXTRA_UDP="5353"
    firewall_build_config_with_added_ports "$source" "$dest" udp

    assert_file_contains "$dest" '^[[:space:]]*udp dport \{ 5353 \} accept$'
    assert_file_contains "$dest" '^[[:space:]]*set extra_udp_dnat_ports \{$'
    assert_file_contains "$dest" '^[[:space:]]*elements = \{ 5353 \}$'
    assert_eq 1 "$(grep -Fxc '        meta l4proto udp ct original proto-dst @extra_udp_dnat_ports accept' "$dest")" \
        "UDP Docker DNAT 放行规则应恰好一条"
}

test_extra_port_actions_use_recovered_state() {
    (
        local log="$TEST_TMP/extra-recovered.log" pending=1
        : > "$log"
        FIREWALL_ROLLBACK_DIR="$TEST_TMP/extra-recovered"
        mkdir -p "$FIREWALL_ROLLBACK_DIR"
        firewall_recover_pending_rollbacks() { pending=0; }
        firewall_load_state() {
            FW_EXTRA_TCP=9100
            FW_EXTRA_UDP=9200
            if [ "$pending" = 1 ]; then FW_EXTRA_TCP=9100,9101; fi
        }
        firewall_control_plane_present() { :; }
        firewall_apply_added_ports() {
            printf '%s|%s|%s|%s\n' "$3" "$4" "$FW_EXTRA_TCP" "$FW_EXTRA_UDP" > "$log"
        }
        firewall_commit_port_state() { printf '%s|%s\n' "$FW_EXTRA_TCP" "$FW_EXTRA_UDP" > "$log"; }

        # 上次写入的 9101 未提交。重试时必须重新添加，不能提前判为重复。
        firewall_add_extra_port tcp <<< 9101
        assert_eq '9100|9200|9100,9101|9200' "$(cat "$log")" '同端口重试应重新发布'
        pending=1
        firewall_add_extra_port udp <<< 9201
        assert_eq '9100|9200|9100|9200,9201' "$(cat "$log")" '新增其他端口时不得带入 9101'
        pending=1
        firewall_remove_extra_port tcp <<< 9100
        assert_eq '|9200' "$(cat "$log")" '删除已提交端口时不得重新放行 9101'
        pending=1
        firewall_clear_extra_ports <<< YES
        assert_eq 0 "$pending"
        assert_eq '|' "$(cat "$log")"
        pending=1
        firewall_extra_ports_menu <<< 0 > "$log"
        assert_file_contains "$log" 'TCP: 9100 +UDP: 9200$'
        assert_file_not_contains "$log" '9101'
    )
}

test_extra_port_recovery_failure_stops_before_state_read() {
    (
        FIREWALL_ROLLBACK_DIR="$TEST_TMP/extra-recovery-failed"
        mkdir -p "$FIREWALL_ROLLBACK_DIR"
        forbid_init
        firewall_recover_pending_rollbacks() { return 1; }
        firewall_load_state() { forbid '恢复失败后不应读取未提交的端口'; return 1; }
        if firewall_menu <<< 0; then fail '主菜单应拒绝展示未恢复的端口'; fi
        if firewall_extra_ports_menu <<< 0; then fail '额外端口菜单应拒绝展示未恢复的端口'; fi
        if firewall_add_extra_port tcp <<< 9101; then fail '恢复失败时不得添加'; fi
        if firewall_remove_extra_port tcp <<< 9100; then fail '恢复失败时不得删除'; fi
        if firewall_clear_extra_ports <<< YES; then fail '恢复失败时不得清空'; fi
        assert_no_forbidden
    )
}

test_adding_port_uses_lightweight_commit_path() {
    (
        local log="$TEST_TMP/additive-route.log"
        forbid_init
        firewall_settle_pending_port_transition() { :; }
        firewall_load_state() { FW_EXTRA_TCP="8080"; FW_EXTRA_UDP=""; }
        firewall_prompt_port() { printf '%s\n' 8443; }
        firewall_control_plane_present() { return 0; }
        firewall_apply_added_ports() {
            printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$FW_EXTRA_TCP" "$FW_EXTRA_UDP" > "$log"
        }
        firewall_apply_desired_state() { forbid "新增端口不得调用完整防火墙更新"; }

        firewall_add_extra_port tcp
        assert_file_contains "$log" '^tcp\|8443\|8080\|8080,8443\|$'
        assert_no_forbidden "新增端口调用了完整防火墙更新"
    )
}

test_duplicate_extra_ports_are_noop_with_clear_message() {
    local protocol expected

    for protocol in tcp udp both; do
        (
            local output="$TEST_TMP/firewall-extra-duplicate-$protocol.out"
            local old_tcp="80,443" old_udp="53,443"

            forbid_init
            FW_EXTRA_TCP="$old_tcp"
            FW_EXTRA_UDP="$old_udp"
            firewall_settle_pending_port_transition() { :; }
            firewall_load_state() { :; }
            firewall_prompt_port() { printf '%s\n' 443; }
            firewall_control_plane_present() { forbid "重复端口不得检查或修改实时防火墙"; }
            firewall_apply_added_ports() { forbid "重复端口不得应用实时规则"; }
            firewall_save_inactive_state() { forbid "重复端口不得写入状态文件"; }

            firewall_add_extra_port "$protocol" >"$output" 2>&1 ||
                fail "重复 $protocol 端口应作为无变化成功返回"
            case "$protocol" in
                tcp) expected='自定义 TCP 列表已包含端口：443' ;;
                udp) expected='自定义 UDP 列表已包含端口：443' ;;
                both) expected='自定义 TCP/UDP 列表已包含端口：443' ;;
            esac
            assert_file_contains "$output" "$expected"
            assert_eq "$old_tcp" "$FW_EXTRA_TCP" "重复 $protocol 端口不得改动 TCP 状态"
            assert_eq "$old_udp" "$FW_EXTRA_UDP" "重复 $protocol 端口不得改动 UDP 状态"
            assert_no_forbidden "重复 $protocol 端口触发了状态或实时规则修改"
        )
    done
}

test_apply_without_rollback_watchdog_must_not_touch_firewall() {
    (
        local case_dir="$TEST_TMP/apply-watchdog-guard"
        local log="$TEST_TMP/apply-watchdog-guard.log"

        forbid_init
        mkdir -p "$case_dir"
        RUNTIME_DIR="$case_dir/run"
        VPSBOX_STATE_DIR="$case_dir"
        mkdir -p "$RUNTIME_DIR"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        # shellcheck disable=SC2034 # 被测的完整更新流程动态读取。
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        # shellcheck disable=SC2034 # 被测的完整更新流程动态读取。
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        : > "$log"

        detect_os() { OS=debian; : "$OS"; }
        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_check_conflicts() { :; }
        ensure_nftables() { :; }
        firewall_detect_allowed_ports() { FW_SSH_PORTS=22; }
        firewall_show_port_summary() { :; }
        ensure_change_store() { :; }
        firewall_write_state_file() { printf '%s\n' state > "$1"; }
        firewall_write_config() { printf '%s\n' config > "$1"; }
        firewall_write_service_definition() { printf '%s\n' service > "$1"; }
        firewall_create_rollback_snapshot() {
            mkdir -p "$case_dir/snapshot"
            printf -v "$1" '%s' "$case_dir/snapshot"
        }
        firewall_start_rollback_watchdog() {
            printf '%s\n' watchdog-failed >> "$log"
            return 1
        }
        firewall_restore_snapshot_now() {
            assert_eq "$case_dir/snapshot" "$1" "必须恢复刚创建的快照" || return "$?"
            printf '%s\n' restored >> "$log"
        }
        firewall_apply_config_file() { forbid "未获得自动回滚保护时应用了防火墙规则"; }
        firewall_install_managed_file() { forbid "未获得自动回滚保护时写入了受管配置"; }
        firewall_begin_commit() { forbid "未获得自动回滚保护时进入了提交阶段"; }

        if firewall_apply_desired_state <<< "YES" >/dev/null 2>&1; then
            fail "自动回滚保护启动失败时防火墙更新不得报告成功"
        fi
        assert_file_contains "$log" '^watchdog-failed$' \
            "应用规则前必须先启动自动回滚保护"
        assert_file_contains "$log" '^restored$' \
            "保护启动失败后必须恢复应用前状态"
        assert_no_forbidden "在没有自动回滚保护的情况下改动了防火墙"
    )
}

test_unchanged_firewall_skips_confirmation_and_mutation() {
    (
        local output="$TEST_TMP/firewall-no-change.out"

        forbid_init
        detect_os() { OS=debian; : "$OS"; }
        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_check_conflicts() { :; }
        ensure_nftables() { :; }
        firewall_load_state() { :; }
        firewall_detect_allowed_ports() { :; }
        firewall_desired_state_is_current() { return 0; }
        firewall_show_port_summary() { forbid "无变化时不应显示应用确认摘要"; }
        firewall_create_rollback_snapshot() { forbid "无变化时不应创建回滚快照"; }
        firewall_start_rollback_watchdog() { forbid "无变化时不应启动 watchdog"; }
        firewall_apply_config_file() { forbid "无变化时不应应用 nftables 规则"; }
        firewall_install_managed_file() { forbid "无变化时不应重写受管文件"; }

        firewall_apply_desired_state </dev/null > "$output" 2>&1 ||
            fail "完全健康且无变化的防火墙应直接返回成功"
        assert_file_contains "$output" '当前防火墙规则与端口状态一致，无需更新。'
        assert_no_forbidden "无变化防火墙仍进入了确认或修改流程"
    )
}

test_second_firewall_scan_can_become_noop_before_mutation() {
    (
        local output="$TEST_TMP/firewall-second-scan-noop.out"
        local current_checks=0 detect_calls=0

        forbid_init
        detect_os() { OS=debian; : "$OS"; }
        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_check_conflicts() { :; }
        ensure_nftables() { :; }
        firewall_load_state() { :; }
        firewall_detect_allowed_ports() { detect_calls=$((detect_calls + 1)); }
        firewall_desired_state_is_current() {
            current_checks=$((current_checks + 1))
            [ "$current_checks" -eq 2 ]
        }
        firewall_show_port_summary() { :; }
        firewall_create_rollback_snapshot() { forbid "二次扫描已一致时不应创建回滚快照"; }
        firewall_start_rollback_watchdog() { forbid "二次扫描已一致时不应启动 watchdog"; }
        firewall_apply_config_file() { forbid "二次扫描已一致时不应应用规则"; }

        firewall_apply_desired_state <<< "YES" > "$output" 2>&1 ||
            fail "确认后二次扫描已一致时应安全短路"
        assert_eq 2 "$detect_calls" "确认前后必须分别获取一次实时端口状态"
        assert_eq 2 "$current_checks" "两次实时状态都必须执行完整一致性判断"
        assert_file_contains "$output" '当前防火墙规则与端口状态一致，无需更新。'
        assert_no_forbidden "二次扫描已一致后仍进入了防火墙事务"
    )
}

test_confirmation_rejects_changed_firewall_rules() {
    (
        local change scan
        forbid_init
        RUNTIME_DIR="$TEST_TMP/confirm-drift"
        mkdir -p "$RUNTIME_DIR"
        prepare_firewall_apply_environment() { :; }
        firewall_load_state() { FW_EXTRA_TCP=""; FW_EXTRA_UDP=""; }
        firewall_detect_managed_ports() { FW_SSH_PORTS=22; scan=$((scan + 1)); }
        firewall_detect_docker_ports() {
            FW_DOCKER_BRIDGES=docker0
            FW_DOCKER_PUBLIC_TCP=8080
            FW_DOCKER_PUBLIC4_TCP=8080
            FW_DOCKER_PUBLIC6_TCP=""
            if [ "$change:$scan" = docker:2 ]; then
                FW_DOCKER_PUBLIC4_TCP=""
                FW_DOCKER_PUBLIC6_TCP=8080
            fi
        }
        firewall_detect_public_listeners() {
            FW_PUBLIC_TCP=8000
            if [ "$change:$scan" = listener:2 ]; then FW_PUBLIC_TCP=8000,9000; fi
        }
        firewall_desired_state_is_current() { return 1; }
        ensure_change_store() { :; }
        is_systemd() { return 0; }
        firewall_write_service_definition() { echo service > "$1"; }
        arm_firewall_apply_rollback() { forbid '规则变化后不得启动防火墙事务'; }
        for change in listener docker; do
            scan=0
            if firewall_apply_desired_state <<< YES > "$TEST_TMP/drift.out" 2>&1; then
                fail "不得应用未经确认的规则变化 $change"
            fi
            assert_file_contains "$TEST_TMP/drift.out" '确认前后防火墙规则不一致'
            assert_eq '' "$(ls -A "$RUNTIME_DIR")" '应清理取消的候选配置'
        done
        assert_no_forbidden '确认后仍应用了变化的规则'
    )
}

test_firewall_noop_requires_complete_managed_state() {
    (
        local case_dir="$TEST_TMP/firewall-current-state"
        local runtime_ok=1 service_ok=1 live_ok=1
        local mock_enabled_state=enabled mock_fragment_path mock_reload_state=no

        [ "$(id -u)" = "0" ] || { skip "需要 root 文件属主语义"; return "$?"; }
        mkdir -p "$case_dir/run"
        chmod 700 "$case_dir"
        RUNTIME_DIR="$case_dir/run"
        VPSBOX_STATE_DIR="$case_dir"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        OS=debian
        mock_fragment_path="$FIREWALL_SYSTEMD_UNIT"
        printf '%s\n' config > "$FIREWALL_CONFIG"
        printf '%s\n' state > "$FIREWALL_STATE_FILE"
        printf '%s\n' service > "$FIREWALL_SYSTEMD_UNIT"
        chown root:root "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE" "$FIREWALL_SYSTEMD_UNIT"
        chmod 600 "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE"
        chmod 644 "$FIREWALL_SYSTEMD_UNIT"

        is_systemd() { return 0; }
        firewall_runtime_enabled() { [ "$runtime_ok" -eq 1 ]; }
        firewall_service_active() { [ "$service_ok" -eq 1 ]; }
        firewall_live_config_matches_expected() { [ "$live_ok" -eq 1 ]; }
        firewall_write_state_file() { printf '%s\n' state > "$1"; }
        firewall_write_config() { printf '%s\n' config > "$1"; }
        firewall_write_service_definition() { printf '%s\n' service > "$1"; }
        nft() { return 0; }
        systemctl() {
            case "$1" in
                is-enabled) printf '%s\n' "$mock_enabled_state" ;;
                show)
                    case "$*" in
                        *FragmentPath*) printf '%s\n' "$mock_fragment_path" ;;
                        *NeedDaemonReload*) printf '%s\n' "$mock_reload_state" ;;
                        *) return 1 ;;
                    esac
                    ;;
                *) return 1 ;;
            esac
        }

        firewall_desired_state_is_current || fail "完整健康状态应允许无变化短路"

        chmod 755 "$VPSBOX_STATE_DIR"
        if firewall_desired_state_is_current; then fail "状态目录权限漂移时不得短路"; fi
        chmod 700 "$VPSBOX_STATE_DIR"
        chmod 640 "$FIREWALL_CONFIG"
        if firewall_desired_state_is_current; then fail "配置权限漂移时不得短路"; fi
        chmod 600 "$FIREWALL_CONFIG"
        printf '%s\n' drift > "$FIREWALL_STATE_FILE"
        if firewall_desired_state_is_current; then fail "状态文件内容漂移时不得短路"; fi
        printf '%s\n' state > "$FIREWALL_STATE_FILE"
        printf '%s\n' drift > "$FIREWALL_SYSTEMD_UNIT"
        if firewall_desired_state_is_current; then fail "服务定义漂移时不得短路"; fi
        printf '%s\n' service > "$FIREWALL_SYSTEMD_UNIT"
        live_ok=0
        if firewall_desired_state_is_current; then fail "内核规则漂移时不得短路"; fi
        live_ok=1
        service_ok=0
        if firewall_desired_state_is_current; then fail "服务未运行时不得短路"; fi
        service_ok=1
        mock_enabled_state=enabled-runtime
        if firewall_desired_state_is_current; then fail "仅运行时启用的 systemd 服务不得短路"; fi
        mock_enabled_state=enabled
        mock_reload_state=yes
        if firewall_desired_state_is_current; then fail "systemd 尚需 daemon-reload 时不得短路"; fi
        mock_reload_state=no
        mock_fragment_path="$case_dir/wrong.service"
        if firewall_desired_state_is_current; then fail "systemd 加载了错误 unit 时不得短路"; fi
        mock_fragment_path="$FIREWALL_SYSTEMD_UNIT"
        runtime_ok=0
        if firewall_desired_state_is_current; then fail "防火墙运行规则不存在时不得短路"; fi
    )
    (
        local case_dir="$TEST_TMP/firewall-current-openrc"
        local service_ok=1 live_ok=1

        [ "$(id -u)" = "0" ] || { skip "需要 root 文件属主语义"; return "$?"; }
        mkdir -p "$case_dir/run" "$case_dir/init.d" "$case_dir/runlevels/default"
        chmod 700 "$case_dir"
        RUNTIME_DIR="$case_dir/run"
        VPSBOX_STATE_DIR="$case_dir"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        FIREWALL_OPENRC_SERVICE="$case_dir/init.d/vpsbox-firewall"
        FIREWALL_OPENRC_RUNLEVELS_DIR="$case_dir/runlevels"
        OS=alpine
        printf '%s\n' config > "$FIREWALL_CONFIG"
        printf '%s\n' state > "$FIREWALL_STATE_FILE"
        printf '%s\n' service > "$FIREWALL_OPENRC_SERVICE"
        chown root:root "$case_dir" "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE" "$FIREWALL_OPENRC_SERVICE"
        chmod 700 "$case_dir"
        chmod 600 "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE"
        chmod 755 "$FIREWALL_OPENRC_SERVICE"
        ln -s "$FIREWALL_OPENRC_SERVICE" "$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"

        is_systemd() { return 1; }
        firewall_runtime_enabled() { return 0; }
        firewall_service_active() { [ "$service_ok" -eq 1 ]; }
        firewall_live_config_matches_expected() { [ "$live_ok" -eq 1 ]; }
        firewall_write_state_file() { printf '%s\n' state > "$1"; }
        firewall_write_config() { printf '%s\n' config > "$1"; }
        firewall_write_service_definition() { printf '%s\n' service > "$1"; }
        nft() { return 0; }

        firewall_desired_state_is_current || fail "完整健康的 OpenRC 状态应允许无变化短路"

        chmod 744 "$FIREWALL_OPENRC_SERVICE"
        if firewall_desired_state_is_current; then fail "OpenRC 服务脚本权限漂移时不得短路"; fi
        chmod 755 "$FIREWALL_OPENRC_SERVICE"
        rm "$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"
        if firewall_desired_state_is_current; then fail "OpenRC default 自启链接缺失时不得短路"; fi
        printf '%s\n' wrong > "$case_dir/wrong-service"
        ln -s "$case_dir/wrong-service" "$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"
        if firewall_desired_state_is_current; then fail "OpenRC default 自启链接指错目标时不得短路"; fi
        rm "$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"
        ln -s "$FIREWALL_OPENRC_SERVICE" "$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"
        service_ok=0
        if firewall_desired_state_is_current; then fail "OpenRC 服务未运行时不得短路"; fi
    )
}

test_firewall_disable_internal_verifies_service_and_live_table() {
    (
        local case_dir="$TEST_TMP/firewall-disable-systemd" log="$TEST_TMP/firewall-disable-systemd.log"
        mkdir -p "$case_dir"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        printf '%s\n' managed > "$FIREWALL_CONFIG"
        printf '%s\n' managed > "$FIREWALL_STATE_FILE"
        printf '%s\n' managed > "$FIREWALL_SYSTEMD_UNIT"
        : > "$log"

        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_control_plane_present() { return 0; }
        is_systemd() { return 0; }
        systemctl() {
            printf 'systemctl:%s\n' "$*" >> "$log"
            case "$1" in
                is-active) printf 'inactive\n'; return 3 ;;
                is-enabled) printf 'disabled\n'; return 1 ;;
                *) return 0 ;;
            esac
        }
        nft() {
            printf 'nft:%s\n' "$*" >> "$log"
            [ "$*" != "list table inet vpsbox" ]
        }

        firewall_disable_internal
        assert_file_contains "$log" '^systemctl:disable --now '
        assert_file_contains "$log" "^systemctl:is-active $FIREWALL_SERVICE_NAME$"
        assert_file_contains "$log" "^systemctl:is-enabled $FIREWALL_SERVICE_NAME$"
        assert_file_contains "$log" '^nft:delete table inet vpsbox$'
        assert_file_contains "$log" '^nft:list table inet vpsbox$'
        assert_file_contains "$log" '^nft:list tables$'
        [ ! -e "$FIREWALL_CONFIG" ] && [ ! -e "$FIREWALL_STATE_FILE" ] &&
            [ ! -e "$FIREWALL_SYSTEMD_UNIT" ] ||
            fail "systemd 防火墙确认停用后应删除受管文件"
    )
    (
        local case_dir="$TEST_TMP/firewall-disable-verification-failure"
        mkdir -p "$case_dir"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        printf '%s\n' managed > "$FIREWALL_CONFIG"
        printf '%s\n' managed > "$FIREWALL_STATE_FILE"
        printf '%s\n' managed > "$FIREWALL_SYSTEMD_UNIT"

        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_control_plane_present() { return 0; }
        is_systemd() { return 0; }
        systemctl() {
            case "$1" in
                is-active) printf 'active\n' ;;
                is-enabled) printf 'disabled\n'; return 1 ;;
                *) return 0 ;;
            esac
        }
        nft() { [ "$*" != "list table inet vpsbox" ]; }

        if firewall_disable_internal >/dev/null 2>&1; then
            fail "服务仍 active 时防火墙关闭不得报告成功"
        fi
        [ -e "$FIREWALL_CONFIG" ] && [ -e "$FIREWALL_STATE_FILE" ] &&
            [ -e "$FIREWALL_SYSTEMD_UNIT" ] ||
            fail "停用验收失败时必须保留受管文件供重试"
    )
    (
        local case_dir="$TEST_TMP/firewall-disable-openrc" link
        local log="$TEST_TMP/firewall-disable-openrc.log"
        local service_active=1 service_enabled=1
        mkdir -p "$case_dir/runlevels/default"
        : > "$log"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        FIREWALL_OPENRC_RUNLEVELS_DIR="$case_dir/runlevels"
        OS=alpine
        link="$FIREWALL_OPENRC_RUNLEVELS_DIR/default/$FIREWALL_SERVICE_NAME"
        printf '%s\n' managed > "$FIREWALL_CONFIG"
        printf '%s\n' managed > "$FIREWALL_STATE_FILE"
        printf '%s\n' managed > "$FIREWALL_OPENRC_SERVICE"
        ln -s "$FIREWALL_OPENRC_SERVICE" "$link"

        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_control_plane_present() { return 0; }
        is_systemd() { return 1; }
        rc-service() {
            printf 'rc-service:%s\n' "$*" >> "$log"
            case "$*" in
                "$FIREWALL_SERVICE_NAME stop")
                    service_active=0
                    ;;
                "$FIREWALL_SERVICE_NAME status")
                    [ "$service_active" -eq 1 ] || return 3
                    ;;
                *) return 2 ;;
            esac
        }
        rc-update() {
            printf 'rc-update:%s\n' "$*" >> "$log"
            [ "$*" = "del $FIREWALL_SERVICE_NAME default" ] || return 2
            service_enabled=0
            rm -f -- "$link"
        }
        nft() { [ "$*" = "list tables" ]; }

        firewall_disable_internal
        assert_file_contains "$log" \
            "^rc-service:${FIREWALL_SERVICE_NAME} stop$"
        assert_file_contains "$log" \
            "^rc-update:del ${FIREWALL_SERVICE_NAME} default$"
        assert_file_contains "$log" \
            "^rc-service:${FIREWALL_SERVICE_NAME} status$"
        assert_eq 0 "$service_active" "OpenRC 防火墙服务必须先停止"
        assert_eq 0 "$service_enabled" "OpenRC 防火墙服务必须移出 default runlevel"
        [ ! -e "$link" ] && [ ! -L "$link" ] ||
            fail "OpenRC 防火墙关闭后不得残留 default 自启链接"
        [ ! -e "$FIREWALL_OPENRC_SERVICE" ] ||
            fail "OpenRC 防火墙确认停用后应删除受管服务脚本"
    )
}

test_firewall_disable_requires_confirmed_service_state() {
    local scenario
    for scenario in systemd-query systemd-unknown systemd-persistence systemd-enabled openrc-query openrc-runlevel; do
        (
            local dir="$TEST_TMP/disable-$scenario" unit retry=0
            mkdir -p "$dir/runlevels/default"
            FIREWALL_CONFIG="$dir/config"
            FIREWALL_STATE_FILE="$dir/state"
            FIREWALL_SYSTEMD_UNIT="$dir/unit"
            FIREWALL_OPENRC_SERVICE="$dir/init"
            FIREWALL_OPENRC_RUNLEVELS_DIR="$dir/runlevels"
            OS=alpine
            is_systemd() { [[ "$scenario" == systemd-* ]]; }
            if is_systemd; then unit="$FIREWALL_SYSTEMD_UNIT"; else unit="$FIREWALL_OPENRC_SERVICE"; fi
            touch "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE" "$unit"
            if [ "$scenario" = openrc-runlevel ]; then rmdir "$dir/runlevels/default"; fi
            firewall_settle_pending_port_transition() { :; }
            firewall_recover_pending_rollbacks() { :; }
            systemctl() {
                case "$1" in
                    is-active)
                        if [ "$retry" = 0 ]; then
                            case "$scenario" in
                                systemd-query) return 1 ;;
                                systemd-unknown) printf 'unknown\n'; return 4 ;;
                            esac
                        fi
                        printf 'inactive\n'; return 3 ;;
                    is-enabled)
                        if [ "$retry" = 0 ]; then
                            case "$scenario" in
                                systemd-persistence) return 1 ;;
                                systemd-enabled) printf 'enabled\n'; return 0 ;;
                            esac
                        fi
                        printf 'disabled\n'; return 1 ;;
                    *) return 0 ;;
                esac
            }
            rc-service() {
                [ "$2" = status ] || return 0
                if [ "$retry" = 0 ] && [ "$scenario" = openrc-query ]; then return 1; fi
                return 3
            }
            rc-update() { :; }
            nft() {
                case "$*" in
                    'delete table inet vpsbox') touch "$dir/deleted" ;;
                    'list tables') return 0 ;;
                    *) return 1 ;;
                esac
            }
            if firewall_disable_internal > "$dir/output" 2>&1; then fail "未确认服务状态时不得关闭成功：$scenario"; fi
            assert_file_contains "$dir/output" '无法确认防火墙服务'
            [ -f "$FIREWALL_CONFIG" ] && [ -f "$FIREWALL_STATE_FILE" ] && [ -f "$unit" ] &&
                [ ! -e "$dir/deleted" ] || fail '服务状态未确认时必须保留管理文件且不主动删表'
            retry=1
            mkdir -p "$dir/runlevels/default"
            firewall_disable_internal > "$dir/output" 2>&1
            [ ! -e "$FIREWALL_CONFIG" ] && [ ! -e "$FIREWALL_STATE_FILE" ] && [ ! -e "$unit" ] &&
                [ -e "$dir/deleted" ] || fail '确认停用后应可正常重试'
        )
    done
}

test_firewall_disable_preserves_files_until_absence_confirmed() {
    (
        local dir="$TEST_TMP/firewall-unknown" result
        mkdir "$dir"
        FIREWALL_CONFIG="$dir/firewall.nft"
        FIREWALL_STATE_FILE="$dir/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$dir/unit"
        FIREWALL_OPENRC_SERVICE="$dir/openrc"
        touch "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE" "$FIREWALL_SYSTEMD_UNIT"
        firewall_settle_pending_port_transition() { :; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_control_plane_present() { return 0; }
        is_systemd() { return 0; }
        systemctl() {
            case "$1" in
                is-active) printf 'inactive\n'; return 3 ;;
                is-enabled) printf 'not-found\n'; return 4 ;;
                *) return 0 ;;
            esac
        }
        nft() {
            case "$*" in
                'list table inet vpsbox') [ "$result" = present ] ;;
                'list tables')
                    [ "$result" != unknown ] || return 1
                    printf 'table inet other\n'
                    [ "$result" != listed ] || printf 'table inet vpsbox\n' ;;
                *) return 1 ;;
            esac
        }
        for result in unknown listed present; do
            if firewall_disable_internal > "$dir/output" 2>&1; then fail "规则表未确认移除：$result"; fi
            [ -f "$FIREWALL_CONFIG" ] && [ -f "$FIREWALL_STATE_FILE" ] &&
                [ -f "$FIREWALL_SYSTEMD_UNIT" ] || fail '未确认规则表移除时必须保留管理文件'
            assert_file_not_contains "$dir/output" '主机防火墙已关闭'
        done
        result=absent
        firewall_disable_internal >/dev/null
        [ ! -e "$FIREWALL_CONFIG" ] || fail '确认表已不存在后应可重试关闭'
    )
}

test_inactive_extra_ports_report_save_failure() {
    (
        local output="$TEST_TMP/inactive-save.out"
        firewall_settle_pending_port_transition() { :; }
        firewall_load_state() { FW_EXTRA_TCP=443 FW_EXTRA_UDP=53; }
        firewall_prompt_port() { printf '443\n'; }
        firewall_control_plane_present() { return 1; }
        firewall_save_inactive_state() { return 1; }
        if firewall_remove_extra_port tcp > "$output" 2>&1; then fail '移除自定义端口保存失败时应返回失败'; fi
        assert_file_contains "$output" '自定义端口保存失败'
        assert_file_not_contains "$output" '自定义端口已保存'
        if firewall_clear_extra_ports <<< YES > "$output" 2>&1; then fail '清空自定义端口保存失败时应返回失败'; fi
        assert_file_contains "$output" '自定义端口保存失败'
        assert_file_not_contains "$output" '自定义端口已保存'
    )
}

test_extra_port_remove_and_clear_commit_expected_state() {
    (
        local log="$TEST_TMP/firewall-extra-remove.log" prompt_port=443
        : > "$log"
        FW_EXTRA_TCP="80,443"
        FW_EXTRA_UDP="53,443"

        firewall_settle_pending_port_transition() { :; }
        firewall_load_state() { :; }
        firewall_prompt_port() { printf '%s\n' "$prompt_port"; }
        firewall_commit_port_state() {
            printf '%s|%s\n' "$FW_EXTRA_TCP" "$FW_EXTRA_UDP" >> "$log"
        }

        firewall_remove_extra_port tcp
        assert_eq "80" "$FW_EXTRA_TCP" "删除 TCP 端口必须只更新 TCP 额外列表"
        assert_eq "53,443" "$FW_EXTRA_UDP" "删除 TCP 端口不得改动 UDP 列表"
        assert_file_contains "$log" '^80[|]53,443$'

        prompt_port=53
        firewall_remove_extra_port udp
        assert_eq "443" "$FW_EXTRA_UDP" "删除 UDP 端口必须更新 UDP 额外列表"
        assert_file_contains "$log" '^80[|]443$'

        : > "$log"
        prompt_port=9999
        firewall_remove_extra_port tcp >/dev/null
        assert_empty_file "$log" "删除不存在的额外端口不得提交状态"

        firewall_clear_extra_ports <<< "YES"
        assert_eq "" "$FW_EXTRA_TCP" "确认清空后 TCP 额外列表应为空"
        assert_eq "" "$FW_EXTRA_UDP" "确认清空后 UDP 额外列表应为空"
        assert_file_contains "$log" '^[|]$'
    )
    (
        local commit_calls=0
        FW_EXTRA_TCP="80"
        FW_EXTRA_UDP="53"
        firewall_settle_pending_port_transition() { :; }
        firewall_load_state() { :; }
        firewall_commit_port_state() { commit_calls=$((commit_calls + 1)); }

        firewall_clear_extra_ports <<< "no" >/dev/null
        assert_eq "80" "$FW_EXTRA_TCP" "取消清空必须保留 TCP 额外端口"
        assert_eq "53" "$FW_EXTRA_UDP" "取消清空必须保留 UDP 额外端口"
        assert_eq 0 "$commit_calls" "取消清空不得提交防火墙状态"
    )
    (
        local load_calls=0 desired_checks=0
        FW_EXTRA_TCP=""
        FW_EXTRA_UDP=""
        firewall_settle_pending_port_transition() { :; }
        detect_os() { OS=debian; }
        firewall_recover_pending_rollbacks() { :; }
        firewall_check_conflicts() { :; }
        ensure_nftables() { :; }
        firewall_load_state() {
            load_calls=$((load_calls + 1))
            FW_EXTRA_TCP="80,443"
            FW_EXTRA_UDP="53"
        }
        firewall_detect_allowed_ports() { :; }
        firewall_desired_state_is_current() {
            desired_checks=$((desired_checks + 1))
            assert_eq "80" "$FW_EXTRA_TCP" "应用阶段不得用磁盘旧值覆盖待删除的 TCP 端口"
            assert_eq "53" "$FW_EXTRA_UDP"
            [ "$desired_checks" -eq 2 ]
        }
        firewall_show_port_summary() { :; }
        firewall_apply_desired_state 80 53 <<< YES >/dev/null
        assert_eq 2 "$load_calls" "确认前后都应重新读取防火墙状态"
        assert_eq 2 "$desired_checks" "两次实时采集后都必须重新应用用户请求的额外端口"
    )
}

test_firewall_preflight_never_modifies_kernel_table() {
    (
        local config="$TEST_TMP/preflight.nft" log="$TEST_TMP/preflight.log" reject=0
        FW_ALLOWED_TCP=22
        firewall_write_config "$config"
        nft() {
            printf '%s\n' "$*" >> "$log"
            case "$*" in
                '-c -f -') cat > "$TEST_TMP/checked"; [ "$reject" = 0 ] ;;
                '-f -') cat > "$TEST_TMP/applied" ;;
                *) return 1 ;;
            esac
        }
        firewall_check_config_file "$config"
        assert_eq '-c -f -' "$(cat "$log")" '预检只允许校验批次'
        { echo 'add table inet vpsbox'; cat "$config"; } > "$TEST_TMP/expected"
        cmp "$TEST_TMP/expected" "$TEST_TMP/checked"
        reject=1
        if firewall_apply_config_file "$config"; then fail '预检失败时必须拒绝应用'; fi
        assert_eq $'-c -f -\n-c -f -' "$(cat "$log")" '预检失败不得增删表'
        reject=0
        firewall_apply_config_file "$config"
        cmp "$TEST_TMP/checked" "$TEST_TMP/applied"
    )
}

test_lightweight_add_rejects_live_port_drift() {
    (
        local fault
        forbid_init
        RUNTIME_DIR="$TEST_TMP/add-drift"
        mkdir -p "$RUNTIME_DIR"
        FIREWALL_CONFIG="$RUNTIME_DIR/fw.nft"
        FIREWALL_STATE_FILE="$RUNTIME_DIR/fw.env"
        FW_ALLOWED_TCP=22
        FW_ALLOWED_UDP=5353
        firewall_write_config "$FIREWALL_CONFIG"
        firewall_write_state_file "$FIREWALL_STATE_FILE"
        FW_EXTRA_TCP=9000
        firewall_recover_pending_rollbacks() { :; }
        firewall_managed_file_is_secure() { :; }
        firewall_state_file_is_secure() { :; }
        prepare_runtime_dir() { :; }
        firewall_begin_additive_transaction() { forbid '运行态不明或端口不符时不能开始事务'; }
        nft() {
            case "$*" in
                'list table inet vpsbox') [ "$fault" != unknown ] ;;
                'list chain inet vpsbox input'|'-c -f -') return 0 ;;
                'list tables') echo 'table inet vpsbox' ;;
                '-nn list chain inet vpsbox input')
                    case "$fault" in
                        tcp) sed '/chain input {/a\        tcp dport 2222 accept' "$FIREWALL_CONFIG" ;;
                        udp) sed 's/5353/5354/' "$FIREWALL_CONFIG" ;;
                        read) return 1 ;;
                    esac ;;
                *) forbid "意外修改运行防火墙 $*" ;;
            esac
        }
        for fault in tcp udp read unknown; do
            if firewall_apply_added_ports tcp 9000 '' '' > "$TEST_TMP/add-error" 2>&1; then
                fail "新增端口应拒绝 $fault"
            fi
            assert_file_contains "$TEST_TMP/add-error" '无法确认.*(运行状态|入站端口)'
        done
        assert_no_forbidden '轻量更新覆盖了已有运行规则'
        assert_file_not_contains "$FIREWALL_CONFIG" '9000'
        assert_file_not_contains "$FIREWALL_STATE_FILE" '9000'
    )
}

test_lightweight_add_does_not_rescan_docker_or_ssh() {
    (
        local case_dir="$TEST_TMP/additive-apply" log="$TEST_TMP/additive-apply.log"
        forbid_init
        mkdir -p "$case_dir"
        RUNTIME_DIR="$case_dir/run"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        FIREWALL_STATE_FILE="$case_dir/firewall.env"
        : > "$FIREWALL_CONFIG"
        : > "$FIREWALL_STATE_FILE"
        : > "$log"
        FW_EXTRA_TCP="8080,8443"
        FW_EXTRA_UDP=""

        firewall_recover_pending_rollbacks() { :; }
        firewall_runtime_enabled() { return 0; }
        firewall_managed_file_is_secure() { return 0; }
        firewall_state_file_is_secure() { return 0; }
        firewall_config_additive_shape_valid() { return 0; }
        prepare_runtime_dir() { mkdir -p "$RUNTIME_DIR"; }
        firewall_build_config_with_added_ports() { printf '%s\n' config > "$2"; }
        firewall_write_state_file() { printf '%s\n' state > "$1"; }
        firewall_check_config_file() { return 0; }
        nft() { [ "$*" = '-nn list chain inet vpsbox input' ]; }
        firewall_config_direct_ports() { printf '%s\n' 6384; }
        firewall_config_keeps_tcp_ports() { return 0; }
        firewall_begin_additive_transaction() {
            printf 'additive:%s:%s\n' "$1" "$2" >> "$log"
            ACTIVE_FIREWALL_ADDITIVE_DIR="$case_dir/additive"
            mkdir -p "$ACTIVE_FIREWALL_ADDITIVE_DIR"
        }
        firewall_apply_config_file() { printf '%s\n' apply >> "$log"; }
        firewall_live_added_ports_match() { printf '%s\n' verify >> "$log"; }
        firewall_install_managed_file() {
            printf '%s\n' install >> "$log"
            cp "$1" "$2"
        }
        firewall_commit_additive_transaction() { printf '%s\n' finish >> "$log"; }
        firewall_restore_additive_transaction() { printf '%s\n' restore >> "$log"; }
        firewall_create_rollback_snapshot() { forbid "轻量新增不得创建完整服务级快照"; }
        firewall_start_rollback_watchdog() { forbid "轻量新增不得启动 watchdog"; }
        firewall_snapshot_service_state() { forbid "轻量新增不得读取服务状态"; }
        firewall_snapshot_persistence_state() { forbid "轻量新增不得读取开机状态"; }
        firewall_detect_allowed_ports() { forbid "轻量新增不得重新扫描 SSH、节点或 Docker"; }

        firewall_apply_added_ports tcp 8443 8080 ""
        assert_file_contains "$log" '^additive:6384:1$'
        assert_file_contains "$log" '^apply$'
        assert_eq 2 "$(grep -Fxc verify "$log")" "运行规则与持久化后都应验证新增端口"
        assert_eq 2 "$(grep -Fxc install "$log")" "配置与状态应分别原子落盘"
        assert_file_contains "$log" '^finish$'
        assert_no_forbidden "轻量新增触发了完整快照、watchdog、服务状态或全量端口扫描"
    )
}

test_additive_transaction_restores_only_config_state_and_live_rules() {
    (
        local case_dir="$TEST_TMP/additive-transaction"
        local apply_log="$case_dir/apply.log"

        require_root_permission_semantics || return "$?"
        mkdir -p "$case_dir/state/firewall-rollbacks"
        chmod 700 "$case_dir/state" "$case_dir/state/firewall-rollbacks"
        VPSBOX_STATE_DIR="$case_dir/state"
        FIREWALL_ROLLBACK_DIR="$VPSBOX_STATE_DIR/firewall-rollbacks"
        FIREWALL_CONFIG="$VPSBOX_STATE_DIR/firewall.nft"
        FIREWALL_STATE_FILE="$VPSBOX_STATE_DIR/firewall.env"
        ACTIVE_FIREWALL_ADDITIVE_DIR=""
        printf '%s\n' old-config >"$FIREWALL_CONFIG"
        printf '%s\n' old-state >"$FIREWALL_STATE_FILE"
        chmod 600 "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE"
        : >"$apply_log"

        firewall_apply_config_file() {
            printf '%s\n' "$(cat "$1")" >>"$apply_log"
        }
        firewall_config_direct_ports() { printf '%s\n' 6384; }
        firewall_live_tcp_ports() { printf '%s\n' 6384; }

        firewall_begin_additive_transaction 6384 1 ||
            fail "应能创建只含配置与状态的轻量事务"
        printf '%s\n' new-config >"$FIREWALL_CONFIG"
        printf '%s\n' new-state >"$FIREWALL_STATE_FILE"

        firewall_restore_additive_transaction "$ACTIVE_FIREWALL_ADDITIVE_DIR" ||
            fail "轻量事务失败后应恢复旧配置、状态和运行规则"
        assert_file_contains "$FIREWALL_CONFIG" '^old-config$'
        assert_file_contains "$FIREWALL_STATE_FILE" '^old-state$'
        assert_file_contains "$apply_log" '^old-config$'
        [ ! -e "$FIREWALL_ROLLBACK_DIR/firewall-additive" ] ||
            fail "恢复完成后应清理轻量事务"
    )
}

test_additive_transaction_recovery_keeps_committed_files() {
    (
        local case_dir="$TEST_TMP/additive-committed"

        require_root_permission_semantics || return "$?"
        mkdir -p "$case_dir/state/firewall-rollbacks"
        chmod 700 "$case_dir/state" "$case_dir/state/firewall-rollbacks"
        VPSBOX_STATE_DIR="$case_dir/state"
        FIREWALL_ROLLBACK_DIR="$VPSBOX_STATE_DIR/firewall-rollbacks"
        FIREWALL_CONFIG="$VPSBOX_STATE_DIR/firewall.nft"
        FIREWALL_STATE_FILE="$VPSBOX_STATE_DIR/firewall.env"
        ACTIVE_FIREWALL_ADDITIVE_DIR=""
        printf '%s\n' old-config >"$FIREWALL_CONFIG"
        printf '%s\n' old-state >"$FIREWALL_STATE_FILE"
        chmod 600 "$FIREWALL_CONFIG" "$FIREWALL_STATE_FILE"
        firewall_config_direct_ports() { printf '%s\n' 6384; }

        firewall_begin_additive_transaction 6384 0 ||
            fail "应能创建轻量事务"
        printf '%s\n' new-config >"$FIREWALL_CONFIG"
        printf '%s\n' new-state >"$FIREWALL_STATE_FILE"
        firewall_mark_additive_transaction_committed ||
            fail "应能原子标记轻量事务已提交"

        ACTIVE_FIREWALL_ADDITIVE_DIR=""
        firewall_recover_pending_additive_transaction ||
            fail "已提交但清理中断的轻量事务应只清理残留"
        assert_file_contains "$FIREWALL_CONFIG" '^new-config$'
        assert_file_contains "$FIREWALL_STATE_FILE" '^new-state$'
        [ ! -e "$FIREWALL_ROLLBACK_DIR/firewall-additive" ] ||
            fail "已提交事务恢复时应清理目录"
    )
}

test_disabled_firewall_port_transition_skips_rollback_store() {
    (
        local case_dir="$TEST_TMP/disabled-port-transition"
        local recover_calls=0

        mkdir -p "$case_dir"
        VPSBOX_STATE_DIR="$case_dir/state"
        FIREWALL_ROLLBACK_DIR="$VPSBOX_STATE_DIR/firewall-rollbacks"
        FIREWALL_CONFIG="$VPSBOX_STATE_DIR/firewall.nft"
        FIREWALL_STATE_FILE="$VPSBOX_STATE_DIR/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        RUNTIME_DIR="$case_dir/run"
        unset ACTIVE_FIREWALL_ROLLBACK_DIR
        unset ACTIVE_FIREWALL_ADDITIVE_DIR
        unset ACTIVE_FIREWALL_TRANSITION_DIR

        firewall_recover_pending_rollbacks() { recover_calls=$((recover_calls + 1)); }
        firewall_runtime_enabled() { return 1; }
        firewall_persistence_enabled() { return 1; }
        firewall_service_active() { return 1; }

        firewall_prepare_port_transition 43333 ""
        firewall_complete_port_transition

        assert_eq 0 "$recover_calls" \
            "防火墙从未启用时，节点或 SSH 端口切换不应扫描持久回滚目录"
        if [ -e "$FIREWALL_ROLLBACK_DIR" ] || [ -L "$FIREWALL_ROLLBACK_DIR" ]; then
            fail "防火墙从未启用时不应创建持久回滚目录"
        fi
        [ ! -e "$FIREWALL_CONFIG" ] ||
            fail "防火墙从未启用时不应生成防火墙配置"
        [ ! -e "$FIREWALL_STATE_FILE" ] ||
            fail "防火墙从未启用时不应生成防火墙状态"

        mkdir -p "$FIREWALL_ROLLBACK_DIR"
        firewall_active_config_ready_for_sync
        assert_eq 1 "$recover_calls" \
            "已有回滚目录时仍必须进入原有恢复检查"
    )
}

test_enabled_firewall_sync_recreates_missing_rollback_store() {
    (
        local case_dir="$TEST_TMP/enabled-sync-missing-rollback-store"

        mkdir -p "$case_dir/state"
        VPSBOX_STATE_DIR="$case_dir/state"
        FIREWALL_ROLLBACK_DIR="$VPSBOX_STATE_DIR/firewall-rollbacks"
        FIREWALL_CONFIG="$VPSBOX_STATE_DIR/firewall.nft"
        FIREWALL_STATE_FILE="$VPSBOX_STATE_DIR/firewall.env"
        FIREWALL_SYSTEMD_UNIT="$case_dir/vpsbox-firewall.service"
        FIREWALL_OPENRC_SERVICE="$case_dir/vpsbox-firewall"
        unset ACTIVE_FIREWALL_ROLLBACK_DIR
        unset ACTIVE_FIREWALL_ADDITIVE_DIR
        printf '%s\n' 'table inet vpsbox {}' > "$FIREWALL_CONFIG"
        printf '%s\n' 'EXTRA_TCP_PORTS=' 'EXTRA_UDP_PORTS=' > "$FIREWALL_STATE_FILE"
        firewall_runtime_enabled() { return 0; }
        firewall_recover_pending_rollbacks() {
            fail "缺少回滚目录时没有遗留事务可恢复"
        }
        chown() { return 0; }
        chmod() { return 0; }

        firewall_active_config_ready_for_sync ||
            fail "已启用防火墙同步前应能重建缺失的回滚目录"
        [ -d "$FIREWALL_ROLLBACK_DIR" ] && [ ! -L "$FIREWALL_ROLLBACK_DIR" ] ||
            fail "已启用防火墙同步必须准备真实回滚目录"
        mktemp "$FIREWALL_ROLLBACK_DIR/config-backup.XXXXXX" >/dev/null ||
            fail "准备后的回滚目录必须可创建配置备份"
    )
}

test_incremental_rules_match_full_generation() {
    (
        local current="$TEST_TMP/current.nft" next="$TEST_TMP/next.nft" expected="$TEST_TMP/expected.nft"
        local protocol
        FW_ALLOWED_TCP=22
        FW_ALLOWED_UDP=''
        FW_EXTRA_TCP=''
        FW_EXTRA_UDP=''
        firewall_write_config "$current"
        for protocol in tcp udp both; do
            case "$protocol" in
                tcp) FW_EXTRA_TCP=9011 ;;
                udp) FW_EXTRA_UDP=9021 ;;
                both) FW_EXTRA_TCP=9011,9012; FW_EXTRA_UDP=9021,9022 ;;
            esac
            firewall_build_config_with_added_ports "$current" "$next" "$protocol"
            FW_ALLOWED_TCP="22,$FW_EXTRA_TCP"
            FW_ALLOWED_UDP="$FW_EXTRA_UDP"
            firewall_write_config "$expected"
            cmp -s "$next" "$expected" || fail "$protocol 增量规则应与完整生成逐字一致"
            mv "$next" "$current"
        done
    )
}

test_docker_proxy_listener_family_is_preserved() {
    (
        local other=0
        firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''; }
        firewall_validate_docker_connection() { printf -v "$1" %s 1; }
        firewall_collect_docker_container_ports() {
            firewall_record_docker_public_binding tcp 0.0.0.0 9101
            firewall_record_docker_public_binding udp :: 9102
            firewall_record_docker_public_binding tcp 0.0.0.0 9103
            firewall_record_docker_public_binding tcp :: 9103
        }
        firewall_collect_docker_network_bridges() { FW_DOCKER_BRIDGES=docker0; }
        firewall_docker_daemon_identity_unchanged() { :; }
        ss() {
            if [ "$2" != -6 ]; then
                echo 'tcp LISTEN 0 128 0.0.0.0:9101 0.0.0.0:* users:(("docker-proxy",pid=1,fd=1))'
                echo 'tcp LISTEN 0 128 0.0.0.0:9103 0.0.0.0:* users:(("docker-proxy",pid=2,fd=1))'
            fi
            if [ "$2" != -4 ]; then
                echo 'udp UNCONN 0 0 [::]:9102 [::]:* users:(("docker-proxy",pid=3,fd=1))'
                echo 'tcp LISTEN 0 128 [::]:9103 [::]:* users:(("docker-proxy",pid=4,fd=1))'
                if [ "$other" = 1 ]; then echo 'tcp LISTEN 0 128 [::]:9101 [::]:* users:(("web",pid=5,fd=1))'; fi
            fi
        }
        firewall_detect_allowed_ports
        assert_eq '22,80,443,8443' "$FW_ALLOWED_TCP"
        assert_eq '' "$FW_ALLOWED_UDP"
        assert_eq '9101,9103' "$FW_DOCKER_PROXY4_TCP"
        assert_eq 9103 "$FW_DOCKER_PROXY6_TCP"
        assert_eq 9102 "$FW_DOCKER_PROXY6_UDP"
        other=1
        firewall_detect_allowed_ports
        assert_eq '22,80,443,8443,9101' "$FW_ALLOWED_TCP" '同号独立服务不能被过滤'
    )
}

test_ssh_safe_snapshot_keeps_one_direct_rule() {
    (
        local config="$TEST_TMP/safe.nft" live="$TEST_TMP/live.nft"
        FW_ALLOWED_TCP='80,443'
        FW_ALLOWED_UDP=9012
        firewall_write_config "$config"
        firewall_write_ssh_safe_snapshot "$config" "$config" 23333
        firewall_config_additive_shape_valid "$config" '' '' || fail '补齐 SSH 后应能继续增量操作'
        assert_eq '80,443,23333' "$(firewall_config_direct_ports "$config" tcp)"
        printf '%s\n' 'table inet vpsbox {' ' chain input {' '  tcp dport 443 accept' \
            '  tcp dport 9000 ip saddr 192.0.2.1 accept' \
            '  meta nfproto ipv4 tcp dport 8080 accept' ' }' '}' > "$live"
        firewall_write_ssh_safe_snapshot "$live" "$live" 23333
        assert_eq '443,23333' "$(firewall_config_direct_ports "$live" tcp)"
        assert_eq 1 "$(grep -Ec '^[[:space:]]*tcp dport \{' "$live")"
        assert_file_contains "$live" 'tcp dport 9000 ip saddr 192.0.2.1 accept'
        assert_file_contains "$live" 'meta nfproto ipv4 tcp dport 8080 accept'
    )
}

setup_ssh_firewall_transition() {
    RUNTIME_DIR="$TEST_TMP/$1"
    FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
    mkdir -p "$RUNTIME_DIR"
    FW_ALLOWED_TCP="${2:-22,8081}"
    FW_ALLOWED_UDP=9012
    firewall_write_config "$FIREWALL_CONFIG"
    nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$FIREWALL_CONFIG"; }
    prepare_runtime_dir() { :; }
    ssh_effective_ports_csv() { echo 22; }
    ssh_listening_ports_csv() { echo "$listening"; }
    firewall_active_config_ready_for_sync() { :; }
    firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
    firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''; }
    firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
    firewall_install_managed_file() { cp "$1" "$2"; }
    firewall_apply_config_file() { :; }
    firewall_runtime_enabled() { return 0; }
    firewall_detect_docker_ports() { :; }
    firewall_detect_public_listeners() { FW_PUBLIC_TCP=8082; FW_PUBLIC_UDP=''; }
    create_ssh_restore_snapshot() { printf -v "$1" %s "$RUNTIME_DIR/ssh"; }
    remove_ssh_restore_snapshot() { :; }
    fail2ban_installed() { return 1; }
}

test_ssh_transition_snapshots_recovered_firewall() {
    (
        RUNTIME_DIR="$TEST_TMP/ssh-pending"
        FIREWALL_ROLLBACK_DIR="$RUNTIME_DIR/rollbacks"
        FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
        FIREWALL_STATE_FILE="$RUNTIME_DIR/firewall.env"
        mkdir -p "$FIREWALL_ROLLBACK_DIR"
        : > "$FIREWALL_STATE_FILE"
        FW_ALLOWED_TCP=22,8081
        firewall_write_config "$RUNTIME_DIR/committed"
        FW_ALLOWED_TCP=22,8081,9101
        firewall_write_config "$FIREWALL_CONFIG"
        # 上次新增端口在写入文件后中断。恢复后 9101 不应再进入 SSH 回滚快照。
        firewall_recover_pending_rollbacks() { cp "$RUNTIME_DIR/committed" "$FIREWALL_CONFIG"; }
        firewall_runtime_enabled() { :; }
        firewall_prepare_rollback_store() { :; }
        prepare_runtime_dir() { :; }
        firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
        ssh_effective_ports_csv() { echo 22; }
        ssh_listening_ports_csv() { echo 22; }
        firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''; }
        firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
        firewall_install_managed_file() { cp "$1" "$2"; }
        firewall_apply_config_file() { cp "$1" "$RUNTIME_DIR/live"; }
        nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$RUNTIME_DIR/committed"; }
        ssh_firewall_transition_begin 49222
        assert_eq '22,8081,49222' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        ssh_firewall_transition_abort
        cmp -s "$RUNTIME_DIR/committed" "$FIREWALL_CONFIG" || fail 'SSH 回滚重新写入了已撤销的端口'
        cmp -s "$RUNTIME_DIR/committed" "$RUNTIME_DIR/live" || fail '运行规则未恢复到上次提交状态'
    )
}

test_rejected_transition_does_not_apply_firewall() {
    local fault
    for fault in inactive missing_state recovery shape check query tcp_drift udp_drift; do
        (
            RUNTIME_DIR="$TEST_TMP/blocked-$fault"
            FIREWALL_ROLLBACK_DIR="$RUNTIME_DIR/rollbacks"
            FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
            FIREWALL_STATE_FILE="$RUNTIME_DIR/firewall.env"
            mkdir -p "$FIREWALL_ROLLBACK_DIR"
            [ "$fault" = missing_state ] || : > "$FIREWALL_STATE_FILE"
            FW_ALLOWED_TCP=8081
            firewall_write_config "$FIREWALL_CONFIG"
            cp "$FIREWALL_CONFIG" "$RUNTIME_DIR/before"
            firewall_runtime_enabled() { [ "$fault" != inactive ]; }
            firewall_recover_pending_rollbacks() { [ "$fault" != recovery ]; }
            firewall_prepare_rollback_store() { :; }
            prepare_runtime_dir() { :; }
            firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
            firewall_config_additive_shape_valid() { [ "$fault" != shape ]; }
            ssh_effective_ports_csv() { echo 22; }
            ssh_listening_ports_csv() { echo 22; }
            firewall_detect_managed_ports() { FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''; }
            firewall_install_managed_file() { echo install >> "$RUNTIME_DIR/writes"; }
            firewall_apply_config_file() { echo apply >> "$RUNTIME_DIR/writes"; }
            nft() {
                if [ "$*" = '-nn list chain inet vpsbox input' ]; then
                    case "$fault" in
                        query) return 1 ;;
                        tcp_drift) FW_ALLOWED_TCP=8888 firewall_write_config "$RUNTIME_DIR/live" ;;
                        udp_drift) FW_ALLOWED_UDP=9012 firewall_write_config "$RUNTIME_DIR/live" ;;
                        *) cat "$FIREWALL_CONFIG"; return ;;
                    esac
                    cat "$RUNTIME_DIR/live"
                else
                    [ "$fault:$1" = check:-c ] || echo apply >> "$RUNTIME_DIR/writes"
                    return 1
                fi
            }
            if ssh_firewall_transition_begin 49222 2>/dev/null; then fail "$fault 应取消切换"; fi
            [ ! -e "$RUNTIME_DIR/writes" ] || fail "$fault 预检失败时不应写入或重载防火墙"
            cmp -s "$RUNTIME_DIR/before" "$FIREWALL_CONFIG" || fail '拒绝切换后磁盘配置发生变化'
            assert_eq '' "$ACTIVE_FIREWALL_TRANSITION_DIR"
            assert_eq 0 "$ACTIVE_SSH_FIREWALL_TRANSITION"
        )
    done
}

test_failed_transition_preserves_rescue_backup() {
    (
        local backup
        RUNTIME_DIR="$TEST_TMP/transition-rescue"
        FIREWALL_CONFIG="$RUNTIME_DIR/firewall.nft"
        FIREWALL_ROLLBACK_DIR="$RUNTIME_DIR/rollbacks"
        ACTIVE_FIREWALL_TRANSITION_DIR="$RUNTIME_DIR/firewall-transition.test"
        mkdir -p "$FIREWALL_ROLLBACK_DIR" "$ACTIVE_FIREWALL_TRANSITION_DIR"
        echo old > "$FIREWALL_CONFIG"
        echo new > "$ACTIVE_FIREWALL_TRANSITION_DIR/target.nft"
        nft() { [ "$1" = -c ]; }
        firewall_install_managed_file() {
            [[ "$1" == */target.nft ]] || return 1
            cp "$1" "$2"
        }
        if firewall_replace_active_config "$ACTIVE_FIREWALL_TRANSITION_DIR/target.nft" 2>/dev/null; then
            fail '规则应用和旧配置写回均失败时不能报告成功'
        fi
        firewall_discard_port_transition
        backup="$(find "$FIREWALL_ROLLBACK_DIR" -name 'firewall-config-backup.*' -print -quit)"
        [ -n "$backup" ] || fail '快照清理误删了未能写回的持久备份'
        assert_file_contains "$backup" '^old$'
    )
}

test_port_transition_interrupt_only_rolls_back_published_rules() {
    local owner stage dir rc
    for owner in ssh node; do
        for stage in mark build check copy applying applied final; do
            if [ "$stage" = mark ] && [ "$owner" != node ]; then continue; fi
            dir="$TEST_TMP/interrupt-$owner-$stage"
            mkdir -p "$dir/rollback" "$dir/node"
            : > "$dir/events"
            rc=0
            (
                RUNTIME_DIR="$dir"
                FIREWALL_CONFIG="$dir/firewall.nft"
                FIREWALL_ROLLBACK_DIR="$dir/rollback"
                NODE_TRANSACTION_DIR="$dir/node"
                FW_ALLOWED_TCP=22,8081
                firewall_write_config "$FIREWALL_CONFIG"
                firewall_active_config_ready_for_sync() { :; }
                firewall_recover_before_sync() { :; }
                prepare_runtime_dir() { :; }
                firewall_load_state() { FW_EXTRA_TCP=''; FW_EXTRA_UDP=''; }
                firewall_detect_managed_ports() {
                    if [ "$stage" = build ] && [ ! -e "$dir/sent" ]; then
                        : > "$dir/sent"
                        kill -INT "$BASHPID"
                    fi
                    FW_SSH_PORTS=22; FW_NODE_TCP=''; FW_NODE_UDP=''
                }
                ssh_effective_ports_csv() { echo 22; }
                ssh_listening_ports_csv() { echo 22; }
                firewall_runtime_enabled() { :; }
                chown() { :; }
                cp() {
                    if [ "$stage" = copy ] && [[ "$1" == */target.nft ]]; then
                        kill -INT "$BASHPID"
                    fi
                    command cp "$@"
                }
                mv() {
                    echo install >> "$dir/events"
                    command mv "$@"
                }
                firewall_apply_config_file() { echo restore >> "$dir/events"; }
                nft() {
                    if [ "$*" = '-nn list chain inet vpsbox input' ]; then
                        cat "$FIREWALL_CONFIG"
                    elif [ "$1" = -c ] && [ "$stage" = check ] && [ ! -e "$dir/sent" ]; then
                        : > "$dir/sent"
                        kill -INT "$BASHPID"
                    elif [ "$1" = -f ]; then
                        if [ "$stage" = applying ] ||
                            { [ "$stage" = final ] && [ -e "$dir/applied" ]; }; then
                            kill -INT "$BASHPID"
                        fi
                        : > "$dir/applied"
                    fi
                }
                cleanup_vpsbox_lock() { :; }
                cleanup_vpsbox_runtime_service_transactions() { :; }
                rollback_pending_vpsbox_update() { :; }
                rollback_active_singbox_update() { :; }
                create_ssh_restore_snapshot() { printf -v "$1" %s "$dir/ssh"; }
                remove_ssh_restore_snapshot() { : > "$dir/cleaned"; }
                restore_ssh_runtime_snapshot() { echo ssh >> "$dir/events"; }
                fail2ban_installed() { return 1; }
                node_transaction_dir_valid() { :; }
                node_transaction_commit_state() { return 1; }
                restore_node_files() { echo node >> "$dir/events"; }
                remove_node_transaction_dir() { : > "$dir/cleaned"; }
                firewall_refresh_if_enabled() { echo refresh >> "$dir/events"; }
                install_lock_cleanup_traps
                if [ "$owner" = ssh ]; then
                    begin_ssh_runtime_transaction 22 1 || exit 2
                    ssh_firewall_transition_begin 49222 || exit 3
                    if [ "$stage" = final ]; then ssh_firewall_transition_finish || exit 4; fi
                else
                    # shellcheck disable=SC2034 # EXIT 清理从被测脚本读取活动节点事务。
                    ACTIVE_NODE_BACKUP="$NODE_TRANSACTION_DIR" ACTIVE_NODE_TRANSACTION_MUTATED=0
                    : > "$NODE_TRANSACTION_DIR/pending"
                    sync_node_transaction_store() {
                        if [ "$stage" = mark ]; then kill -INT "$BASHPID"; fi
                    }
                    publish_staged_node() {
                        if [ "$stage" = applied ]; then kill -INT "$BASHPID"; fi
                    }
                    check_node_config_set() { :; }
                    setup_service() { :; }
                    restart_singbox_cleanly() { :; }
                    verify_all_node_runtime() { :; }
                    commit_node_transaction() { exit 7; }
                    publish_and_accept_node_creation ss SS 49222 49222 '' '' || exit 6
                    exit 8
                fi
                [ "$stage" = applied ] || exit 5
                kill -INT "$BASHPID"
            ) || rc=$?
            assert_eq 130 "$rc" "$owner $stage 应触发中断清理"
            [ -e "$dir/cleaned" ] || fail "$owner $stage 未清理外层事务"
            if [ "$stage" = applying ] || [ "$stage" = applied ] || [ "$stage" = final ]; then
                assert_file_contains "$dir/events" '^restore$' '规则发布后仍须恢复快照'
            else
                assert_empty_file "$dir/events" "$owner $stage 中断时不得重载防火墙或恢复未修改的服务"
            fi
            if [ "$owner" = node ]; then
                if [ "$stage" = applied ] || [ "$stage" = final ]; then
                    assert_file_contains "$dir/events" '^node$' '开始发布节点后必须恢复节点文件'
                else
                    assert_file_not_contains "$dir/events" '^node$' '仅修改端口时不应停止节点服务'
                fi
            fi
            assert_eq '22,8081' "$(firewall_config_direct_ports "$dir/firewall.nft" tcp)"
            if compgen -G "$dir/firewall-transition.*" >/dev/null ||
                compgen -G "$dir/firewall-target-sync.*" >/dev/null ||
                compgen -G "$dir/.vpsbox-firewall.*" >/dev/null ||
                compgen -G "$dir/rollback/firewall-config-backup.*" >/dev/null; then
                fail "$owner $stage 中断后不应残留端口切换材料"
            fi
        done
    done
}

test_legacy_extra_set_spacing_is_normalized_across_protocols() {
    (
        setup_ssh_firewall_transition legacy-spacing
        local expected="$RUNTIME_DIR/expected" legacy="$RUNTIME_DIR/old"
        FW_ALLOWED_TCP=22,8081,9101,9102
        FW_EXTRA_TCP=9101,9102
        FW_EXTRA_UDP=9012
        firewall_write_config "$expected"
        # 旧版每次替换集合都多留一个空行，两个协议都可能有残留。
        awk '/set extra_(tcp|udp)_dnat_ports / { extra=1 }
             { print }
             extra && /^[[:space:]]*}/ { print ""; print ""; extra=0 }' "$expected" > "$legacy"
        cp "$legacy" "$FIREWALL_CONFIG"
        firewall_load_state() { FW_EXTRA_TCP=9101,9102; FW_EXTRA_UDP=9012; }
        firewall_sync_target_ports '' '' '' '' 1
        cmp -s "$expected" "$FIREWALL_CONFIG" || fail '端口同步后旧版集合多余空行仍存在'
        FW_EXTRA_UDP=9012,9103
        FW_ALLOWED_UDP=9012,9103
        firewall_write_config "$expected"
        firewall_build_config_with_added_ports "$legacy" "$FIREWALL_CONFIG" udp
        cmp -s "$expected" "$FIREWALL_CONFIG" || fail '只加 UDP 时也应清理旧版 TCP 集合多余空行'
    )
}

test_legacy_ssh_snapshot_merges_only_direct_tcp_rules() {
    (
        local original dest port
        FW_DOCKER_PROXY6_TCP=9001
        setup_ssh_firewall_transition ssh-legacy
        original="$RUNTIME_DIR/original"
        dest="$RUNTIME_DIR/safe"
        # 旧版补 SSH 快照时会把第二条普通 TCP 规则追加到 input 末尾。
        awk '/chain input / { input=1 }
             input && /^[[:space:]]*}/ {
                 print "        tcp dport 9000 ip saddr 192.0.2.1 accept"
                 print "        tcp dport { 2222 } accept"
                 input=0
             }
             { print }' "$FIREWALL_CONFIG" > "$original"
        for port in 2222 23333; do
            firewall_write_ssh_safe_snapshot "$original" "$dest" "$port"
            assert_eq 1 "$(grep -Ec '^[[:space:]]*tcp dport \{' "$dest")"
            assert_eq "$(merge_port_csv 22,2222,8081 "$port")" "$(firewall_config_direct_ports "$dest" tcp)"
            assert_file_contains "$dest" 'tcp dport 9000 ip saddr 192.0.2.1 accept'
            assert_file_contains "$dest" 'meta nfproto ipv6 tcp dport \{ 9001 \} accept'
            assert_eq 9012 "$(firewall_config_direct_ports "$dest" udp)"
        done
        cp "$original" "$FIREWALL_CONFIG"
        firewall_sync_target_ports 23333 '' '' '' 1
        cmp -s "$dest" "$FIREWALL_CONFIG" || fail '旧版多条 TCP 规则应可直接增量更新'
        sed 's/tcp dport { 2222 }/udp dport { 2222 }/' "$original" > "$dest"
        if firewall_config_additive_shape_valid "$dest" '' ''; then fail '不应放宽多条 UDP 规则的校验'; fi
    )
}

test_legacy_direct_ports_match_template_after_one_update() {
    (
        local legacy expected
        setup_ssh_firewall_transition old-order
        legacy="$RUNTIME_DIR/legacy"
        expected="$RUNTIME_DIR/expected"
        cp "$FIREWALL_CONFIG" "$expected"
        # 旧版把普通规则写在 DHCP 前。首次增量更新就应与完整生成一致。
        awk '/meta nfproto ipv4 udp sport/ {
                print "        tcp dport { 22, 8081 } accept"
                print "        udp dport { 9012 } accept"
             }
             !/^[[:space:]]*(tcp|udp) dport /' "$expected" > "$legacy"
        cp "$legacy" "$FIREWALL_CONFIG"
        firewall_sync_target_ports '' '' '' '' 1
        cmp -s "$expected" "$FIREWALL_CONFIG" || fail '首次端口同步未能恢复模板顺序'
        FW_EXTRA_TCP=9001
        FW_ALLOWED_TCP=22,8081,9001
        firewall_write_config "$expected"
        firewall_build_config_with_added_ports "$legacy" "$FIREWALL_CONFIG" tcp
        cmp -s "$expected" "$FIREWALL_CONFIG" || fail '只添加 TCP 时也应恢复普通端口顺序'
    )
}

test_ssh_abort_preserves_unrelated_rules() {
    (
        local listening=22
        setup_ssh_firewall_transition ssh-abort
        ssh_firewall_transition_begin 49222
        listening=2222
        ssh_firewall_transition_abort
        assert_eq '22,2222,8081' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq 9012 "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
        firewall_config_additive_shape_valid "$FIREWALL_CONFIG" '' ''
    )
}

test_ssh_rollback_retains_snapshot_until_full_recovery() {
    local fault
    for fault in service config listeners fail2ban install apply cleanup preexisting; do
        (
            local listening=22 original=22,8081 snapshot
            [ "$fault" != preexisting ] || original=22,8081,49222
            setup_ssh_firewall_transition "ssh-retry-$fault" "$original"
            begin_ssh_runtime_transaction 22 1
            ssh_firewall_transition_begin 49222
            ssh_firewall_transition_finish
            snapshot="$ACTIVE_FIREWALL_TRANSITION_DIR/firewall.nft"
            cp "$snapshot" "$RUNTIME_DIR/before"
            restore_ssh_runtime_snapshot() { [ "$fault" != service ]; }
            ssh_effective_ports_csv() { [ "$fault" != config ] || return 1; echo 22; }
            ssh_listening_ports_csv() { [ "$fault" != listeners ] || return 1; echo "$listening"; }
            firewall_install_managed_file() { [ "$fault" != install ] || return 1; cp "$1" "$2"; }
            firewall_apply_config_file() { [ "$fault" != apply ]; }
            remove_ssh_restore_snapshot() { [ "$fault" != cleanup ]; }
            if [ "$fault" = fail2ban ]; then
                mark_active_ssh_fail2ban_mutated
                restore_ssh_fail2ban_snapshot() { [ "$fault" != fail2ban ]; }
            fi
            listening=22,49222
            if [ "$fault" = preexisting ]; then fault=service; fi
            if rollback_active_ssh_transaction 2>/dev/null; then fail "$fault 失败时不得宣称已恢复"; fi
            assert_eq 1 "$ACTIVE_SSH_FIREWALL_TRANSITION" "$fault 失败后必须保留端口切换"
            [ -n "$ACTIVE_SSH_TRANSACTION_DIR" ] && cmp -s "$RUNTIME_DIR/before" "$snapshot" ||
                fail "$fault 失败后原始快照必须保持不变"
            assert_eq '22,8081,49222' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
            fault=none
            listening=22
            rollback_active_ssh_transaction
            assert_eq "$original" "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
            assert_eq 9012 "$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
            assert_eq '' "$ACTIVE_SSH_TRANSACTION_DIR$ACTIVE_FIREWALL_TRANSITION_DIR"
            assert_eq 0 "$ACTIVE_SSH_FIREWALL_TRANSITION"
            [ ! -e "$snapshot" ] || fail '完整恢复后应移除端口快照'
        )
    done
}

test_incomplete_ssh_recovery_cannot_be_bypassed() {
    (
        local listening=22
        setup_ssh_firewall_transition ssh-retry-menu
        begin_ssh_runtime_transaction 22 1
        ssh_firewall_transition_begin 49222
        restore_ssh_runtime_snapshot() { return 1; }
        ssh_listening_ports_csv() { return 1; }
        cleanup_vpsbox_runtime_host_transactions "" 2>/dev/null
        assert_eq '22,8081,49222' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        ssh_listening_ports_csv() { echo 22; }
        if firewall_settle_pending_port_transition 2>/dev/null; then fail '防火墙菜单绕过了 SSH 恢复失败'; fi
        [ -f "$ACTIVE_FIREWALL_TRANSITION_DIR/firewall.nft" ] || fail '不能提前清理 SSH 端口快照'
        restore_ssh_runtime_snapshot() { return 0; }
        firewall_settle_pending_port_transition
        assert_eq '22,8081' "$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq '' "$ACTIVE_SSH_TRANSACTION_DIR$ACTIVE_FIREWALL_TRANSITION_DIR"
    )
}

test_internal_port_transition_preserves_unrelated_public_ports() {
    (
        local case_dir="$TEST_TMP/target-transition"
        local managed_node_tcp=31423 direct_tcp direct_udp

        forbid_init
        mkdir -p "$case_dir"
        RUNTIME_DIR="$case_dir/run"
        FIREWALL_CONFIG="$case_dir/firewall.nft"
        # shellcheck disable=SC2034 # 被测事务函数动态读取并更新。
        ACTIVE_FIREWALL_TRANSITION_DIR=""
        FW_ALLOWED_TCP="80,443,23333,31423"
        FW_ALLOWED_UDP="443,31423"
        FW_EXTRA_TCP=""
        FW_EXTRA_UDP=""
        FW_DOCKER_PUBLIC4_TCP=""
        FW_DOCKER_PUBLIC4_UDP=""
        FW_DOCKER_PUBLIC6_TCP=""
        FW_DOCKER_PUBLIC6_UDP=""
        FW_DOCKER_PROXY4_TCP=""
        FW_DOCKER_PROXY4_UDP=""
        FW_DOCKER_PROXY6_TCP=""
        FW_DOCKER_PROXY6_UDP=""
        FW_DOCKER_BRIDGES=""
        firewall_write_config "$FIREWALL_CONFIG"

        prepare_runtime_dir() { mkdir -p "$RUNTIME_DIR"; }
        ssh_effective_ports_csv() { printf '%s\n' 23333; }
        ssh_listening_ports_csv() { printf '%s\n' 23333; }
        firewall_active_config_ready_for_sync() { :; }
        firewall_load_state() { FW_EXTRA_TCP=""; FW_EXTRA_UDP=""; }
        firewall_detect_managed_ports() {
            # shellcheck disable=SC2034 # 被测增量同步函数动态读取。
            FW_SSH_PORTS=23333
            # shellcheck disable=SC2034 # 被测增量同步函数动态读取。
            FW_NODE_TCP="$managed_node_tcp"
            # shellcheck disable=SC2034 # 被测增量同步函数动态读取。
            FW_NODE_UDP=""
        }
        firewall_replace_active_config() { cp "$1" "$FIREWALL_CONFIG"; }
        firewall_detect_docker_ports() { forbid "内部端口切换不得重新扫描 Docker"; }
        firewall_detect_public_listeners() { forbid "内部端口切换不得重新扫描公网监听"; }
        firewall_sync_active_config() { forbid "内部端口切换不得走完整防火墙对账"; }

        nft() { [ "$*" = '-nn list chain inet vpsbox input' ] && cat "$FIREWALL_CONFIG"; }
        firewall_prepare_port_transition 43333 "" 31423 ""
        direct_tcp="$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        assert_eq '80,443,23333,31423,43333' "$direct_tcp" \
            "准备阶段应仅增补新节点端口并保留旧节点与其他公网端口"

        managed_node_tcp=43333
        firewall_complete_port_transition
        direct_tcp="$(firewall_config_direct_ports "$FIREWALL_CONFIG" tcp)"
        direct_udp="$(firewall_config_direct_ports "$FIREWALL_CONFIG" udp)"
        assert_eq '80,443,23333,43333' "$direct_tcp" \
            "完成阶段应只移除旧节点 TCP 端口"
        assert_eq '443,31423' "$direct_udp" \
            "TCP 节点切换不得改动同号 UDP 或其他公网 UDP 端口"
        assert_no_forbidden "内部端口切换触发了无关来源扫描"
    )
}

main() {
    local name
    local -a required=(
        process_start_ticks
        normalize_port_decimal
        normalize_port_csv
        is_public_listen_addr
        collect_listening_sockets
        firewall_check_conflicts
        firewall_openrc_service_enabled
        run_bounded_in_new_session
        run_bounded_with_timeout
        firewall_start_rollback_watchdog
        firewall_apply_desired_state
        firewall_detect_docker_ports_for_update
        firewall_directory_metadata_is_exact
        firewall_desired_state_is_current
        firewall_detect_docker_ports
        firewall_detect_public_listeners
        firewall_detect_allowed_ports
        firewall_build_config_with_added_ports
        firewall_read_live_allowed_ports
        firewall_view_rules
        firewall_live_config_matches_expected
        firewall_active_config_ready_for_sync
        firewall_prepare_port_transition
        firewall_complete_port_transition
    )
    local -a tests=(
        test_port_decimal_normalization
        test_public_listener_address_classification
        test_listener_sample_collects_expected_public_ports
        test_security_group_suggestions_exclude_dhcp_clients
        test_security_group_report_handles_each_mktemp_failure
        test_allowed_ports_merge_known_public_docker_and_extra_sources
        test_stopped_public_service_is_removed_unless_extra
        test_default_tcp_only_applies_to_host_input
        test_default_tcp_migration_and_port_transitions
        test_live_config_match_accepts_numeric_nft_snapshot
        test_live_config_match_rejects_critical_drift
        test_view_rules_reads_live_nft_instead_of_current_listeners
        test_view_rules_inactive_reports_no_live_ports_without_scanning
        test_view_rules_distinguishes_missing_and_unknown_table
        test_firewall_port_columns_wrap_without_splitting_ports
        test_firewall_menu_distinguishes_scan_failure_from_empty
        test_firewall_ssh_sources_match_menu_and_reject_partial_results
        test_view_rules_accepts_normalized_forward_priority_expression
        test_view_rules_rejects_unhooked_or_permissive_base_chains
        test_firewall_table_parsers_consume_large_trailing_input
        test_systemd_enabled_inactive_firewalld_conflict
        test_openrc_enabled_inactive_firewalld_conflict
        test_case_pid_registry_survives_nested_subshell
        test_bounded_background_processes_release_lock
        test_provisional_bounded_cleanup_terminates_direct_child_session
        test_timeout_processes_release_lock
        test_busybox_timeout_fallback_releases_lock
        test_watchdog_survives_parent_without_holding_lock
        test_stopped_docker_fixed_binding_is_public
        test_stopped_docker_fixed_binding_without_host_ip_is_rejected
        test_stopped_docker_requires_explicit_ignore_for_full_update
        test_additive_config_builder_adds_tcp_without_rebuilding_other_rules
        test_additive_config_builder_creates_first_udp_rule_and_set
        test_adding_port_uses_lightweight_commit_path
        test_extra_port_actions_use_recovered_state
        test_extra_port_recovery_failure_stops_before_state_read
        test_duplicate_extra_ports_are_noop_with_clear_message
        test_apply_without_rollback_watchdog_must_not_touch_firewall
        test_unchanged_firewall_skips_confirmation_and_mutation
        test_second_firewall_scan_can_become_noop_before_mutation
        test_confirmation_rejects_changed_firewall_rules
        test_firewall_noop_requires_complete_managed_state
        test_firewall_disable_internal_verifies_service_and_live_table
        test_firewall_disable_requires_confirmed_service_state
        test_firewall_disable_preserves_files_until_absence_confirmed
        test_inactive_extra_ports_report_save_failure
        test_extra_port_remove_and_clear_commit_expected_state
        test_firewall_preflight_never_modifies_kernel_table
        test_lightweight_add_rejects_live_port_drift
        test_lightweight_add_does_not_rescan_docker_or_ssh
        test_additive_transaction_restores_only_config_state_and_live_rules
        test_additive_transaction_recovery_keeps_committed_files
        test_disabled_firewall_port_transition_skips_rollback_store
        test_enabled_firewall_sync_recreates_missing_rollback_store
        test_internal_port_transition_preserves_unrelated_public_ports
        test_incremental_rules_match_full_generation
        test_docker_proxy_listener_family_is_preserved
        test_ssh_safe_snapshot_keeps_one_direct_rule
        test_ssh_transition_snapshots_recovered_firewall
        test_rejected_transition_does_not_apply_firewall
        test_failed_transition_preserves_rescue_backup
        test_port_transition_interrupt_only_rolls_back_published_rules
        test_legacy_extra_set_spacing_is_normalized_across_protocols
        test_legacy_ssh_snapshot_merges_only_direct_tcp_rules
        test_legacy_direct_ports_match_template_after_one_update
        test_ssh_abort_preserves_unrelated_rules
        test_ssh_rollback_retains_snapshot_until_full_recovery
        test_incomplete_ssh_recovery_cannot_be_bypassed
    )

    for name in "${required[@]}"; do
        require_function "$name"
    done
    run_registered_test_suite \
        "${BASH_SOURCE[0]}" "firewall regression tests" "${tests[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
