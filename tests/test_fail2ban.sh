#!/usr/bin/env bash

set -euo pipefail

# shellcheck source=tests/test_helper.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"

# vpsbox.sh 通过直接执行保护后可以安全加载；测试只覆盖函数，不运行主菜单。
# shellcheck disable=SC1091
source "$REPO_DIR/vpsbox.sh"

# 多数封禁用例需要固定本机地址夹具，但仍要保留并直接验证生产实现，
# 防止文件级 mock 让 fail2ban_local_ipv4_text 的回归永久不可见。
eval "production_fail2ban_local_ipv4_text() $(declare -f fail2ban_local_ipv4_text | sed '1d')"

MOCK_CALL_LOG="$TEST_TMP/fail2ban-calls.log"
MOCK_JAIL_STATE="$TEST_TMP/fail2ban-jail.state"
MOCK_BACKEND_STATE="$TEST_TMP/fail2ban-backend.state"
MOCK_ACTION_NAME="nftables-multiport"
MOCK_ACTIONBAN="/usr/sbin/nft add element inet f2b-table addr-set-sshd { <ip> }"
MOCK_SECOND_ACTION_NAME=""
MOCK_SECOND_ACTIONBAN=""
MOCK_ACTION_PORTS="6384"
MOCK_ACTION_PORT_QUERY_FAIL=0
MOCK_BAN_MODE="normal"
MOCK_UNBAN_FAIL=0

test_cleanup() {
    if [ "${KEEP_TEST_TMP:-0}" = "1" ]; then
        printf '保留测试临时目录：%s\n' "$TEST_TMP" >&2
    else
        rm -rf -- "$TEST_TMP"
    fi
}
trap test_cleanup EXIT

reset_mock() {
    : > "$MOCK_CALL_LOG"
    : > "$MOCK_JAIL_STATE"
    : > "$MOCK_BACKEND_STATE"
    MOCK_ACTION_NAME="nftables-multiport"
    MOCK_ACTIONBAN="/usr/sbin/nft add element inet f2b-table addr-set-sshd { <ip> }"
    MOCK_SECOND_ACTION_NAME=""
    MOCK_SECOND_ACTIONBAN=""
    MOCK_ACTION_PORTS="6384"
    MOCK_ACTION_PORT_QUERY_FAIL=0
    MOCK_BAN_MODE="normal"
    MOCK_UNBAN_FAIL=0
    ACTIVE_FAIL2BAN_TEST_IP=""
    # Read by the production cleanup function through shared global state.
    # shellcheck disable=SC2034
    ACTIVE_FAIL2BAN_TEST_BACKENDS=""
    ACTIVE_FAIL2BAN_SYNC_BACKUP=""
    ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING=""
    fail2ban_local_ipv4_text() {
        printf '%s\n' 10.0.0.1
    }
}

remove_mock_ip() {
    local file="$1" ip="$2" tmp
    tmp="${file}.tmp"
    grep -Fvx -- "$ip" "$file" > "$tmp" || true
    mv -f -- "$tmp" "$file"
}

fail2ban-client() {
    printf '%s\n' "$*" >> "$MOCK_CALL_LOG"

    if [ "${1:-}" = "-t" ]; then
        return 0
    fi
    case "${1:-} ${2:-} ${3:-}" in
        "get sshd actions")
            printf 'The jail sshd has the following actions:\n%s\n' "$MOCK_ACTION_NAME"
            [ -z "$MOCK_SECOND_ACTION_NAME" ] || printf '%s\n' "$MOCK_SECOND_ACTION_NAME"
            ;;
        "get sshd action")
            case "${5:-}" in
                actionban)
                    if [ -n "$MOCK_SECOND_ACTION_NAME" ] &&
                        [ "${4:-}" = "$MOCK_SECOND_ACTION_NAME" ]; then
                        printf '%s\n' "$MOCK_SECOND_ACTIONBAN"
                    else
                        printf '%s\n' "$MOCK_ACTIONBAN"
                    fi
                    ;;
                port)
                    [ "$MOCK_ACTION_PORT_QUERY_FAIL" -eq 0 ] || return 1
                    printf '%s\n' "$MOCK_ACTION_PORTS"
                    ;;
                *) return 2 ;;
            esac
            ;;
        "get sshd banip")
            tr '\n' ' ' < "$MOCK_JAIL_STATE"
            printf '\n'
            ;;
        "set sshd banip")
            local ip="${4:-}"
            [ -n "$ip" ] || return 2
            [ "$MOCK_BAN_MODE" != "command-fails" ] || return 1
            printf '%s\n' "$ip" >> "$MOCK_JAIL_STATE"
            if [ "$MOCK_BAN_MODE" = "normal" ]; then
                printf '%s\n' "$ip" >> "$MOCK_BACKEND_STATE"
            fi
            printf '1\n'
            ;;
        "set sshd unbanip")
            local ip="${4:-}"
            [ -n "$ip" ] || return 2
            [ "$MOCK_UNBAN_FAIL" -eq 0 ] || return 1
            remove_mock_ip "$MOCK_JAIL_STATE" "$ip"
            remove_mock_ip "$MOCK_BACKEND_STATE" "$ip"
            printf '1\n'
            ;;
        "status sshd ")
            return 0
            ;;
        *)
            return 2
            ;;
    esac
}

nft() {
    if [[ " $* " != *" list ruleset "* ]]; then
        return 2
    fi

    printf 'table inet f2b-table {\n'
    printf '  set addr-set-sshd { type ipv4_addr; elements = { '
    paste -sd ', ' "$MOCK_BACKEND_STATE"
    printf ' } }\n}\n'
}

# 重试等待在本地 mock 中无需真实耗时。
sleep() {
    :
}

test_action_parser() {
    local -a actions=()
    reset_mock
    mapfile -t actions < <(fail2ban_action_names)
    assert_eq "1" "${#actions[@]}" "应只解析实际 action 名称"
    assert_eq "nftables-multiport" "${actions[0]}" "action 名称解析错误"
}

test_real_local_ipv4_text_prefers_ip_and_falls_back_to_hostname() {
    local bin="$TEST_TMP/local-ipv4-bin" output="$TEST_TMP/local-ipv4.out"

    mkdir -p "$bin"
    cat > "$bin/ip" <<'EOF'
#!/bin/sh
[ "$*" = "-o -4 addr show" ] || exit 2
printf '%s\n' '2: eth0    inet 192.0.2.10/24 scope global eth0'
EOF
    cat > "$bin/hostname" <<'EOF'
#!/bin/sh
exit 99
EOF
    chmod 755 "$bin/ip" "$bin/hostname"

    PATH="$bin" production_fail2ban_local_ipv4_text > "$output" ||
        fail "存在 ip 命令时生产地址枚举应成功"
    assert_file_contains "$output" '192[.]0[.]2[.]10/24'

    rm -f "$bin/ip"
    cat > "$bin/hostname" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-I" ] || exit 2
printf '%s\n' '198.51.100.20 2001:db8::20'
EOF
    chmod 755 "$bin/hostname"

    PATH="$bin" production_fail2ban_local_ipv4_text > "$output" ||
        fail "缺少 ip 时生产地址枚举应回退到 hostname -I"
    assert_file_contains "$output" '^198[.]51[.]100[.]20 2001:db8::20$'
}

test_sshd_config_forces_nftables_banaction() {
    local output="$TEST_TMP/fail2ban-nftables-config.out"

    render_fail2ban_sshd_config 6384 systemd > "$output"
    assert_file_contains "$output" '^banaction = nftables-multiport$' \
        "vpsbox 管理的 sshd jail 应固定使用 nftables"
    assert_file_contains "$output" '^bantime = 1d$' \
        "vpsbox 管理的 sshd jail 应封禁一天"
}

test_missing_nftables_dependency_is_installed_automatically() {
    (
        local nft_ready=0
        local log="$TEST_TMP/fail2ban-nftables-auto-install.log"
        : > "$log"
        command() {
            if [ "${1:-}" = "-v" ] && [ "${2:-}" = "nft" ]; then
                [ "$nft_ready" -eq 1 ]
            else
                builtin command "$@"
            fi
        }
        install_fail2ban_nftables_dependency() {
            printf '%s\n' install >> "$log"
            nft_ready=1
        }
        confirm_default_yes() {
            printf '%s\n' confirm >> "$log"
            return 1
        }

        ensure_fail2ban_nftables_dependency
        assert_file_contains "$log" '^install$' \
            "缺少 nft 时应自动安装 nftables"
        assert_file_not_contains "$log" '^confirm$' \
            "自动补齐 nftables 前不得询问用户"
    )
}

test_nftables_dependency_install_requires_nft_command() {
    (
        local nft_ready=0
        local output="$TEST_TMP/fail2ban-nftables-incomplete.out"
        command() {
            if [ "${1:-}" = "-v" ] && [ "${2:-}" = "nft" ]; then
                [ "$nft_ready" -eq 1 ]
            else
                builtin command "$@"
            fi
        }
        install_fail2ban_nftables_dependency() { return 0; }

        if ensure_fail2ban_nftables_dependency >"$output" 2>&1; then
            fail "nftables 安装后仍缺少 nft 命令时不得继续"
        fi
        assert_file_contains "$output" 'nftables 安装后仍找不到 nft 命令'
    )
}

test_exact_ipv4_match() {
    fail2ban_ipv4_in_text '192.0.2.1' 'elements = { 192.0.2.10 }' &&
        fail "精确匹配不得把 192.0.2.10 识别为 192.0.2.1"
    fail2ban_ipv4_in_text '192.0.2.1' 'elements = { 192.0.2.1/24 }' &&
        fail "精确匹配不得把网段识别为单个测试地址"
    fail2ban_ipv4_in_text '192.0.2.1' 'elements = { 192.0.2.1/32 }' ||
        fail "精确匹配应识别带 /32 的 IPv4"
}

test_successful_real_ban_round_trip() {
    local output="$TEST_TMP/success.out"
    reset_mock

    if ! verify_fail2ban_real_ban > "$output" 2>&1; then
        sed -n '1,120p' "$output" >&2
        fail "真实封禁验证的成功路径不应失败"
    fi

    assert_file_contains "$MOCK_CALL_LOG" \
        '^set sshd banip (192\.0\.2\.|198\.51\.100\.|203\.0\.113\.)' \
        "应使用 TEST-NET IPv4 执行手动封禁"
    assert_file_contains "$MOCK_CALL_LOG" '^set sshd unbanip ' "验证后必须解封测试地址"
    assert_empty_file "$MOCK_JAIL_STATE" "验证后 jail 内不应残留测试地址"
    assert_empty_file "$MOCK_BACKEND_STATE" "验证后 nftables 内不应残留测试地址"
    assert_eq "" "$ACTIVE_FAIL2BAN_TEST_IP" "成功清理后应清空活动测试 IP"
}

test_unknown_action_is_rejected_before_ban() {
    local output="$TEST_TMP/unknown-action.out"
    reset_mock
    MOCK_ACTION_NAME="sendmail-whois"
    MOCK_ACTIONBAN="printf '%s' '<ip>' | /usr/sbin/sendmail root"

    if verify_fail2ban_real_ban > "$output" 2>&1; then
        fail "含未知或外部副作用 action 时必须拒绝测试"
    fi

    assert_file_not_contains "$MOCK_CALL_LOG" '^set sshd banip ' \
        "拒绝未知 action 后不得执行手动封禁"
    assert_empty_file "$MOCK_JAIL_STATE"
    assert_empty_file "$MOCK_BACKEND_STATE"

    reset_mock
    MOCK_SECOND_ACTION_NAME="sendmail-whois"
    MOCK_SECOND_ACTIONBAN="/usr/sbin/sendmail root"
    if verify_fail2ban_real_ban > "$output" 2>&1; then
        fail "nftables 与外部副作用 action 并存时必须拒绝测试"
    fi
    assert_file_not_contains "$MOCK_CALL_LOG" '^set sshd banip ' \
        "混合 action 未完全验证前不得执行手动封禁"
}

test_missing_backend_rule_is_cleaned() {
    local output="$TEST_TMP/missing-backend.out"
    reset_mock
    MOCK_BAN_MODE="jail-only"

    if verify_fail2ban_real_ban > "$output" 2>&1; then
        fail "jail 已记录但真实防火墙未落地时必须报失败"
    fi

    assert_file_contains "$MOCK_CALL_LOG" '^set sshd unbanip ' \
        "部分封禁失败后仍必须尝试解封"
    assert_empty_file "$MOCK_JAIL_STATE" "失败清理后 jail 内不应残留测试地址"
    assert_empty_file "$MOCK_BACKEND_STATE" "失败清理后防火墙内不应残留测试地址"
    assert_eq "" "$ACTIVE_FAIL2BAN_TEST_IP" "清理完成后应清空活动测试 IP"
}

test_cleanup_keeps_residual_state_visible() {
    local output="$TEST_TMP/unban-failure.out" residual_ip status
    reset_mock
    MOCK_UNBAN_FAIL=1

    if verify_fail2ban_real_ban_advisory > "$output" 2>&1; then
        fail "无法解封测试地址时 advisory 必须保留残留状态"
    else
        status=$?
    fi

    assert_eq "2" "$status" "存在残留时应返回专用状态码"
    assert_file_contains "$output" '\[WARN\]' \
        "深度检测残留应以警告呈现"
    assert_file_not_contains "$output" '\[ERR\]' \
        "深度检测残留不应误报为基础配置失败"
    residual_ip="$ACTIVE_FAIL2BAN_TEST_IP"
    [ -n "$residual_ip" ] || fail "解封失败后必须保留活动测试 IP 供再次清理"
    assert_file_contains "$MOCK_JAIL_STATE" "^${residual_ip//./\\.}$" \
        "解封失败场景应能观察到 jail 残留"

    MOCK_UNBAN_FAIL=0
    cleanup_active_fail2ban_test > /dev/null 2>&1 || fail "恢复后再次清理应成功"
    assert_empty_file "$MOCK_JAIL_STATE"
    assert_empty_file "$MOCK_BACKEND_STATE"
    assert_eq "" "$ACTIVE_FAIL2BAN_TEST_IP" "再次清理成功后应清空活动测试 IP"
}

test_runtime_cleanup_reuses_active_unban() {
    reset_mock
    printf '198.51.100.254\n' > "$MOCK_JAIL_STATE"
    printf '198.51.100.254\n' > "$MOCK_BACKEND_STATE"
    ACTIVE_FAIL2BAN_TEST_IP="198.51.100.254"
    ACTIVE_FAIL2BAN_TEST_BACKENDS="nftables"

    cleanup_vpsbox_runtime > /dev/null 2>&1 || fail "全局运行时清理应复用 Fail2ban 解封"
    assert_empty_file "$MOCK_JAIL_STATE"
    assert_empty_file "$MOCK_BACKEND_STATE"
    assert_eq "" "$ACTIVE_FAIL2BAN_TEST_IP"
}

test_stale_active_test_blocks_new_ban() {
    local status old_ip="203.0.113.253"
    reset_mock
    printf '%s\n' "$old_ip" > "$MOCK_JAIL_STATE"
    printf '%s\n' "$old_ip" > "$MOCK_BACKEND_STATE"
    ACTIVE_FAIL2BAN_TEST_IP="$old_ip"
    # shellcheck disable=SC2034 # 被测的运行时清理函数动态读取。
    ACTIVE_FAIL2BAN_TEST_BACKENDS="nftables"
    MOCK_UNBAN_FAIL=1

    if verify_fail2ban_real_ban > "$TEST_TMP/stale-active.out" 2>&1; then
        fail "旧测试地址未清理时不得启动新验证"
    else
        status=$?
    fi
    assert_eq "2" "$status"
    assert_eq "$old_ip" "$ACTIVE_FAIL2BAN_TEST_IP" "不得覆盖旧的活动测试地址"
    assert_file_not_contains "$MOCK_CALL_LOG" '^set sshd banip ' "不得封禁新的测试地址"

    MOCK_UNBAN_FAIL=0
    cleanup_active_fail2ban_test >/dev/null 2>&1 || fail "测试收尾应能清理旧地址"
}

test_sync_deep_validation_failure_warns_and_commits() {
    local sync_dir="$TEST_TMP/sync-advisory" systemctl_log="$TEST_TMP/systemctl-advisory.log"
    local output="$TEST_TMP/sync-advisory.out"
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"
    MOCK_BAN_MODE="jail-only"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

    sync_fail2ban_sshd_port > "$output" 2>&1 ||
        fail "真实封禁普通失败不得否定已通过基础验收的配置"
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^port = 6384$' \
        "深度检测普通失败后应保留新配置"
    assert_file_not_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "深度检测普通失败不得恢复旧配置"
    assert_file_contains "$output" '真实封禁深度检测未通过；已保留当前配置' \
        "普通深度检测失败应明确降级为警告"
    assert_file_not_contains "$output" '\[ERR\]' \
        "普通深度检测失败不得显示为硬错误"
    assert_file_not_contains "$output" '已恢复同步前的配置与服务状态' \
        "普通深度检测失败不得触发回滚"
    assert_file_contains "$systemctl_log" '^marked$' \
        "基础验收通过后必须标记变更已应用"
}

test_sync_non_nftables_backend_rolls_back() {
    local sync_dir="$TEST_TMP/sync-non-nftables"
    local systemctl_log="$TEST_TMP/systemctl-non-nftables.log"
    local output="$TEST_TMP/sync-non-nftables.out"
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"
    MOCK_ACTION_NAME="sendmail-whois"
    MOCK_ACTIONBAN="/usr/sbin/sendmail root"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

    if sync_fail2ban_sshd_port > "$output" 2>&1; then
        fail "sshd jail 未使用 nftables 后端时同步不得成功"
    fi
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "nftables 后端身份不符时必须恢复旧配置"
    assert_file_contains "$output" '未使用预期的 nftables 防火墙后端'
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "后端身份不符不得标记变更已应用"
}

test_sync_config_precheck_failure_rolls_back() {
    local sync_dir="$TEST_TMP/sync-config-failure"
    local systemctl_log="$TEST_TMP/systemctl-config-failure.log"
    local config_checks=0
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }
    fail2ban-client() {
        if [ "${1:-}" = "-t" ]; then
            config_checks=$((config_checks + 1))
            [ "$config_checks" -gt 1 ]
            return
        fi
        return 0
    }

    if sync_fail2ban_sshd_port > "$TEST_TMP/sync-config-failure.out" 2>&1; then
        fail "Fail2ban 配置预检失败时同步不得成功"
    fi
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "配置预检失败后必须恢复旧配置"
    assert_file_contains "$systemctl_log" '^restart fail2ban$' \
        "恢复旧配置后必须恢复原运行状态"
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "配置预检失败不得标记变更已应用"
}

test_sync_service_failure_rolls_back() {
    local sync_dir="$TEST_TMP/sync-service-failure"
    local systemctl_log="$TEST_TMP/systemctl-service-failure.log"
    local restart_calls=0
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() {
        printf '%s\n' "$*" >> "$systemctl_log"
        if [ "${1:-}" = "restart" ]; then
            restart_calls=$((restart_calls + 1))
            [ "$restart_calls" -gt 3 ]
            return
        fi
        return 0
    }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

    if sync_fail2ban_sshd_port > "$TEST_TMP/sync-service-failure.out" 2>&1; then
        fail "Fail2ban 服务重启失败时同步不得成功"
    fi
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "服务重启失败后必须恢复旧配置"
    assert_eq 4 "$(grep -c '^restart fail2ban$' "$systemctl_log")" \
        "三次服务重试失败后应再重启一次恢复旧配置"
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "服务重启失败不得标记变更已应用"
}

test_sync_jail_not_ready_rolls_back() {
    local sync_dir="$TEST_TMP/sync-jail-failure"
    local systemctl_log="$TEST_TMP/systemctl-jail-failure.log"
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }
    fail2ban-client() {
        [ "${1:-}" = "-t" ] && return 0
        [ "${1:-} ${2:-}" != "status sshd" ]
    }

    if sync_fail2ban_sshd_port > "$TEST_TMP/sync-jail-failure.out" 2>&1; then
        fail "sshd jail 未就绪时同步不得成功"
    fi
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "sshd jail 未就绪时必须恢复旧配置"
    assert_file_contains "$systemctl_log" '^restart fail2ban$' \
        "jail 验证失败后必须恢复原服务状态"
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "jail 未就绪不得标记变更已应用"
}

test_sync_port_mismatch_rolls_back() {
    local sync_dir="$TEST_TMP/sync-port-mismatch"
    local systemctl_log="$TEST_TMP/systemctl-port-mismatch.log"
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$systemctl_log"
    MOCK_ACTION_PORTS="22"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { printf '运行中\n'; }
    fail2ban_service_is_enabled() { return 0; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

    if sync_fail2ban_sshd_port > "$TEST_TMP/sync-port-mismatch.out" 2>&1; then
        fail "Fail2ban 端口与 SSH 生效端口不一致时同步不得成功"
    fi
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "端口一致性验证失败时必须恢复旧配置"
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "端口不一致不得标记变更已应用"
}

test_sync_residual_test_ip_warns_and_commits() {
    local sync_dir="$TEST_TMP/sync-residual"
    local transition_log="$TEST_TMP/systemctl-residual.log"
    local output="$TEST_TMP/sync-residual.out"
    local running=0
    reset_mock
    mkdir -p "$sync_dir"
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
    : > "$transition_log"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() {
        [ "$running" -eq 1 ] && printf '运行中\n' || printf '未运行\n'
    }
    fail2ban_service_is_enabled() { return 1; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '6384\n'; }
    is_systemd() { return 0; }
    chown() { return 0; }
    systemctl() {
        case "${1:-}" in
            start|restart) running=1 ;;
            stop) running=0 ;;
        esac
        printf '%s\n' "$*" >> "$transition_log"
    }
    verify_fail2ban_real_ban_advisory() {
        ACTIVE_FAIL2BAN_TEST_IP="192.0.2.254"
        return 2
    }
    mark_change_applied() { printf 'marked\n' >> "$transition_log"; }

    sync_fail2ban_sshd_port > "$output" 2>&1 ||
        fail "测试地址未清理不得否定已通过基础验收的同步"
    assert_eq $'start fail2ban\nstop fail2ban\nmarked' "$(cat "$transition_log")" \
        "残留告警前必须先恢复原停止状态并标记基础变更已应用"
    assert_eq 0 "$running" "残留告警后必须恢复原运行状态"
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^port = 6384$' \
        "测试地址残留告警不得回滚已通过基础验收的新配置"
    assert_file_not_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^old-config$' \
        "测试地址残留告警不得恢复旧配置"
    assert_file_contains "$output" \
        'Fail2ban 基础配置已通过并保留，但深度检测的测试地址仍未完全清理' \
        "测试地址残留应明确警告基础配置已保留"
    assert_file_not_contains "$output" '\[ERR\]' \
        "测试地址残留不得显示为同步硬错误"
    assert_eq "192.0.2.254" "$ACTIVE_FAIL2BAN_TEST_IP" \
        "测试地址残留后必须保留活动状态供退出清理重试"
}

test_install_fail2ban_residual_deep_check_warns_and_succeeds() {
    (
        local install_dir="$TEST_TMP/install-residual"
        local output="$TEST_TMP/install-residual.out"
        local event_log="$TEST_TMP/install-residual.log"
        mkdir -p "$install_dir"
        FAIL2BAN_CONFIG_DIR="$install_dir"
        FAIL2BAN_VPSBOX_SSHD_CONF="$install_dir/99-vpsbox-sshd.local"
        printf 'old-config\n' > "$FAIL2BAN_VPSBOX_SSHD_CONF"
        : > "$event_log"
        ACTIVE_FAIL2BAN_TEST_IP=""
        ACTIVE_FAIL2BAN_TEST_BACKENDS=""

        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        fail2ban_installed() { return 0; }
        fail2ban_service_state() { printf '运行中\n'; }
        fail2ban_service_is_enabled() { return 0; }
        ensure_change_store() { return 0; }
        backup_change_file_once() { return 0; }
        manifest_set_once() { return 0; }
        begin_change_transaction() { return 0; }
        ensure_fail2ban_nftables_dependency() { return 0; }
        ensure_fail2ban_service_running() { return 0; }
        ssh_effective_ports_csv() { printf '6384\n'; }
        is_systemd() { return 0; }
        systemctl() { printf '%s\n' "$*" >> "$event_log"; }
        fail2ban_sshd_state() { printf '已启用\n'; }
        verify_fail2ban_real_ban_advisory() {
            ACTIVE_FAIL2BAN_TEST_IP="198.51.100.254"
            ACTIVE_FAIL2BAN_TEST_BACKENDS="nftables"
            return 2
        }
        mark_change_applied() { printf 'marked:%s\n' "$1" >> "$event_log"; }

        install_fail2ban > "$output" 2>&1 ||
            fail "深度检测测试地址残留不得令 Fail2ban 安装报告失败"
        assert_file_contains "$output" \
            'Fail2ban 基础配置已通过并保留，但深度检测的测试地址仍未完全清理' \
            "安装流程应保留深度检测残留警告"
        assert_file_not_contains "$output" '\[ERR\]' \
            "深度检测残留不得显示为安装硬错误"
        assert_file_contains "$output" \
            'Fail2ban 已安装，SSH 防护已启用，端口：6384' \
            "基础验收通过后安装流程应正常完成"
        assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^port = 6384$' \
            "安装流程应保留通过基础验收的新配置"
        assert_eq "198.51.100.254" "$ACTIVE_FAIL2BAN_TEST_IP" \
            "安装完成后必须保留活动测试地址供退出清理重试"
        assert_eq "nftables" "$ACTIVE_FAIL2BAN_TEST_BACKENDS" \
            "退出清理重试需要保留测试地址对应的封禁后端"
        assert_file_contains "$event_log" '^marked:FAIL2BAN_SSHD$' \
            "残留告警不得阻止记录已应用状态"
    )
}

test_sync_restores_initial_stopped_state() {
    local sync_dir="$TEST_TMP/sync-stopped" systemctl_log="$TEST_TMP/systemctl-stopped.log"
    local completed_log running=0
    reset_mock
    mkdir -p "$sync_dir"
    # shellcheck disable=SC2034 # 被测同步函数动态读取。
    FAIL2BAN_CONFIG_DIR="$sync_dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$sync_dir/99-vpsbox-sshd.local"
    : > "$systemctl_log"
    MOCK_ACTION_PORTS="2222"

    fail2ban_installed() { return 0; }
    fail2ban_service_state() { [ "$running" -eq 1 ] && printf '运行中\n' || printf '未运行\n'; }
    fail2ban_service_is_enabled() { return 1; }
    manifest_set_once() { return 0; }
    backup_change_file_once() { return 0; }
    begin_change_transaction() { return 0; }
    ssh_effective_ports_csv() { printf '2222\n'; }
    is_systemd() { return 0; }
    systemctl() {
        printf '%s\n' "$*" >> "$systemctl_log"
        case "${1:-}" in
            start|restart) running=1 ;;
            stop) running=0 ;;
        esac
    }
    mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

    sync_fail2ban_sshd_port > "$TEST_TMP/sync-stopped.out" 2>&1 ||
        fail "原本停止的 Fail2ban 应能临时验证并恢复停止状态"
    assert_file_contains "$systemctl_log" '^start fail2ban$' "验证前应临时启动 Fail2ban"
    assert_file_contains "$systemctl_log" '^stop fail2ban$' "验证后应恢复原停止状态"
    assert_file_contains "$systemctl_log" '^marked$'
    assert_eq 0 "$running" "同步后不得把原本停止的 Fail2ban 留在运行状态"
    assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_BACKUP" "同步完成后不得保留中断恢复备份句柄"
    assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING" "同步完成后不得保留中断恢复活动标记"

    completed_log="$(cat "$systemctl_log")"
    cleanup_vpsbox_runtime >/dev/null 2>&1
    assert_eq "$completed_log" "$(cat "$systemctl_log")" \
        "同步完成后的退出清理不得再次停止服务或回滚配置"
    assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^port = 2222$' \
        "同步完成后的退出清理必须保留已验收配置"
}

run_interrupted_fail2ban_sync_case() {
    local case_name="$1" initial_state="$2" original_config="$3"
    local sync_dir="$TEST_TMP/$case_name"
    local service_state="$sync_dir/service.state"
    local systemctl_log="$sync_dir/systemctl.log"
    local output="$sync_dir/output"
    local status

    reset_mock
    mkdir -p "$sync_dir"
    case "$original_config" in
        present) printf 'old-config\n' > "$sync_dir/99-vpsbox-sshd.local" ;;
        absent) rm -f -- "$sync_dir/99-vpsbox-sshd.local" ;;
        *) fail "未知的 Fail2ban 原配置夹具：$original_config" ;;
    esac
    printf '%s\n' "$initial_state" > "$service_state"
    : > "$systemctl_log"
    MOCK_ACTION_PORTS="2222"

    if (
        FAIL2BAN_CONFIG_DIR="$sync_dir"
        FAIL2BAN_VPSBOX_SSHD_CONF="$FAIL2BAN_CONFIG_DIR/99-vpsbox-sshd.local"
        fail2ban_installed() { return 0; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        ensure_fail2ban_nftables_dependency() { return 0; }
        fail2ban_service_state() {
            [ "$(cat "$service_state")" = "running" ] &&
                printf '运行中\n' || printf '未运行\n'
        }
        fail2ban_service_is_enabled() { return 1; }
        manifest_set_once() { return 0; }
        backup_change_file_once() { return 0; }
        begin_change_transaction() { return 0; }
        ssh_effective_ports_csv() { printf '2222\n'; }
        is_systemd() { return 0; }
        chown() { return 0; }
        systemctl() {
            printf '%s\n' "$*" >> "$systemctl_log"
            case "${1:-}" in
                start|restart) printf 'running\n' > "$service_state" ;;
                stop) printf 'stopped\n' > "$service_state" ;;
            esac
        }
        fail2ban_sshd_state() { printf '已启用\n'; }
        fail2ban_sshd_uses_only_nftables() { return 0; }
        verify_fail2ban_real_ban_advisory() { exit 130; }
        mark_change_applied() { printf 'marked\n' >> "$systemctl_log"; }

        trap cleanup_vpsbox_runtime EXIT
        sync_fail2ban_sshd_port
    ) > "$output" 2>&1; then
        fail "Fail2ban 同步在注入退出后不得报告成功：$case_name"
    else
        status=$?
    fi

    assert_eq 130 "$status" "中断同步应保留原退出码：$case_name"
    if [ "$original_config" = "present" ]; then
        assert_file_contains "$sync_dir/99-vpsbox-sshd.local" '^old-config$' \
            "中断退出后必须恢复同步前配置：$case_name"
        assert_file_not_contains "$sync_dir/99-vpsbox-sshd.local" '^port = 2222$' \
            "中断退出后不得保留未提交配置：$case_name"
    elif [ -e "$sync_dir/99-vpsbox-sshd.local" ]; then
        fail "中断退出后必须删除同步前不存在的配置：$case_name"
    fi
    assert_eq "$initial_state" "$(cat "$service_state")" \
        "中断退出后必须恢复原服务状态：$case_name"
    assert_file_not_contains "$systemctl_log" '^marked$' \
        "中断同步不得标记变更已应用：$case_name"
}

test_interrupted_sync_restores_initial_stopped_state() {
    run_interrupted_fail2ban_sync_case interrupted-sync-stopped stopped absent
    assert_eq $'start fail2ban\nstop fail2ban' \
        "$(cat "$TEST_TMP/interrupted-sync-stopped/systemctl.log")" \
        "原停止服务应只在验收期间启动，中断清理后恢复停止"
}

test_interrupted_sync_restores_initial_running_state() {
    run_interrupted_fail2ban_sync_case interrupted-sync-running running present
    assert_eq $'restart fail2ban\nrestart fail2ban' \
        "$(cat "$TEST_TMP/interrupted-sync-running/systemctl.log")" \
        "原运行服务应在中断清理后重新加载旧配置并保持运行"
}

test_interrupted_sync_cleanup_failure_is_consumed_once() {
    (
        local backup="$TEST_TMP/interrupted-sync-cleanup-failure.backup"
        local restore_calls=0
        reset_mock
        printf 'old-config\n' > "$backup"
        ACTIVE_FAIL2BAN_SYNC_BACKUP="$backup"
        ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING=0
        restore_fail2ban_sshd_sync_state() {
            restore_calls=$((restore_calls + 1))
            return 23
        }

        if cleanup_active_fail2ban_sync; then
            fail "Fail2ban 中断恢复失败时不得报告成功"
        fi
        assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_BACKUP" \
            "中断恢复失败后必须消费进程内备份句柄，避免重复回滚"
        assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING" \
            "中断恢复失败后必须消费进程内活动标记，避免重复回滚"
        [ -f "$backup" ] || fail "中断恢复失败后必须保留磁盘备份"
        cleanup_active_fail2ban_sync || fail "已消费的中断恢复再次清理应为空操作"
        assert_eq 1 "$restore_calls" "中断恢复失败后不得重复执行同一回滚"
    )
}

test_invalid_restored_config_still_stops_initially_stopped_service() {
    (
        local systemctl_log="$TEST_TMP/fail2ban-invalid-restore-stopped.log"
        local running=1
        : > "$systemctl_log"
        restore_fail2ban_sshd_config_file() { return 0; }
        fail2ban-client() { return 1; }
        is_systemd() { return 0; }
        systemctl() {
            printf '%s\n' "$*" >> "$systemctl_log"
            [ "${1:-}" != "stop" ] || running=0
        }
        fail2ban_service_state() {
            [ "$running" -eq 1 ] && printf '运行中\n' || printf '未运行\n'
        }

        if restore_fail2ban_sshd_sync_state "" 0; then
            fail "旧配置预检失败时不得报告完整恢复"
        fi
        assert_file_contains "$systemctl_log" '^stop fail2ban$' \
            "旧配置预检失败也必须停止同步期间临时启动的服务"
        assert_eq 0 "$running" "旧配置预检失败后不得留下临时运行的 Fail2ban"
    )
}

test_invalid_restored_config_does_not_restart_initially_running_service() {
    (
        local systemctl_log="$TEST_TMP/fail2ban-invalid-restore-running.log"
        : > "$systemctl_log"
        restore_fail2ban_sshd_config_file() { return 0; }
        fail2ban-client() { return 1; }
        is_systemd() { return 0; }
        systemctl() { printf '%s\n' "$*" >> "$systemctl_log"; }

        if restore_fail2ban_sshd_sync_state "" 1; then
            fail "旧配置预检失败时不得报告完整恢复"
        fi
        assert_eq "" "$(cat "$systemctl_log")" \
            "旧配置预检失败时不得重启原本运行的服务"
    )
}

test_sync_healthy_configuration_only_checks_nftables_dependency() {
    (
        local log="$TEST_TMP/fail2ban-sync-healthy.log"
        : > "$log"
        fail2ban_installed() { return 0; }
        fail2ban_sshd_configuration_healthy() { return 0; }
        ensure_fail2ban_nftables_dependency() { printf '%s\n' dependency >> "$log"; }
        manifest_set_once() { printf '%s\n' manifest >> "$log"; }
        backup_change_file_once() { printf '%s\n' backup >> "$log"; }
        verify_fail2ban_real_ban() { printf '%s\n' ban-test >> "$log"; }

        sync_fail2ban_sshd_port >/dev/null
        assert_eq dependency "$(cat "$log")" \
            "健康配置只应复核 nftables 依赖，不得备份、改写或测试封禁"
    )
}

test_fail2ban_health_requires_canonical_current_config() {
    (
        local dir="$TEST_TMP/fail2ban-health"
        reset_mock
        mkdir -p "$dir"
        FAIL2BAN_VPSBOX_SSHD_CONF="$dir/99-vpsbox-sshd.local"
        render_fail2ban_sshd_config 22222 systemd > "$FAIL2BAN_VPSBOX_SSHD_CONF"
        fail2ban_installed() { return 0; }
        fail2ban_service_state() { printf '运行中\n'; }
        fail2ban_service_is_enabled() { return 0; }
        ssh_effective_ports_csv() { printf '22222\n'; }
        is_systemd() { return 0; }
        MOCK_ACTION_PORTS="22222"

        fail2ban_sshd_configuration_healthy ||
            fail "规范配置、端口及服务状态正常时应识别为健康"
        assert_eq "已启用" "$(fail2ban_sshd_state)" \
            "磁盘配置和运行态端口都一致时应显示已启用"
        MOCK_ACTION_PORTS="22"
        if fail2ban_sshd_configuration_healthy; then
            fail "运行态仍使用旧端口时不得识别为健康"
        fi
        assert_eq "端口未同步" "$(fail2ban_sshd_state)" \
            "运行态仍使用旧端口时应显示端口未同步"
        MOCK_ACTION_PORTS="22222"
        MOCK_ACTION_PORT_QUERY_FAIL=1
        if fail2ban_sshd_configuration_healthy; then
            fail "无法读取运行态端口时不得识别为健康"
        fi
        assert_eq "无法确认" "$(fail2ban_sshd_state)" \
            "读取失败不能断言端口不一致"
        MOCK_ACTION_PORT_QUERY_FAIL=0
        MOCK_ACTION_NAME="iptables-multiport"
        MOCK_ACTIONBAN="/usr/sbin/iptables -w -I f2b-sshd 1 -s <ip> -j REJECT"
        if fail2ban_sshd_configuration_healthy; then
            fail "配置文件正确但运行态仍使用 iptables 时不得识别为健康"
        fi
        MOCK_ACTION_NAME="nftables-multiport"
        MOCK_ACTIONBAN="/usr/sbin/nft add element inet f2b-table addr-set-sshd { <ip> }"
        printf 'port = 22\n' >> "$FAIL2BAN_VPSBOX_SSHD_CONF"
        if fail2ban_sshd_configuration_healthy; then
            fail "含额外漂移内容的 Fail2ban 配置不得跳过同步"
        fi
    )
}

test_install_fail2ban_healthy_only_checks_nftables_dependency() {
    (
        local log="$TEST_TMP/fail2ban-install-healthy.log"
        : > "$log"
        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 0; }
        ensure_fail2ban_nftables_dependency() { printf '%s\n' dependency >> "$log"; }
        fail2ban_installed() { printf '%s\n' installed-check >> "$log"; return 0; }
        apt_get_bounded() { printf '%s\n' package >> "$log"; }
        ensure_fail2ban_service_running() { printf '%s\n' service >> "$log"; }
        sync_fail2ban_sshd_port() { printf '%s\n' sync >> "$log"; }

        install_fail2ban >/dev/null
        assert_eq dependency "$(cat "$log")" \
            "健康的 Fail2ban 只应复核 nftables 依赖，不得触发其他包管理或服务修改"
    )
}

test_installed_fail2ban_repairs_without_package_manager() {
    (
        local log="$TEST_TMP/fail2ban-install-repair.log"
        : > "$log"
        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        fail2ban_installed() { return 0; }
        apt_get_bounded() { printf '%s\n' package >> "$log"; }
        ensure_fail2ban_service_running() { printf '%s\n' service >> "$log"; }
        sync_fail2ban_sshd_port() { printf '%s\n' sync >> "$log"; }
        fail2ban_service_is_enabled() { return 0; }
        fail2ban_service_state() { printf '运行中\n'; }
        fail2ban_sshd_state() { printf '已启用\n'; }
        ssh_effective_ports_csv() { printf '22222\n'; }
        ensure_change_store() { printf '%s\n' change-store >> "$log"; }
        backup_change_file_once() { printf 'backup:%s\n' "$1" >> "$log"; }
        manifest_set_once() { printf 'manifest:%s=%s\n' "$1" "$2" >> "$log"; }
        begin_change_transaction() { printf 'begin:%s\n' "$1" >> "$log"; }
        mark_change_applied() { printf 'applied:%s\n' "$1" >> "$log"; }

        install_fail2ban >/dev/null
        assert_file_contains "$log" '^service$'
        assert_file_contains "$log" '^sync$'
        assert_file_not_contains "$log" '^package$' "已安装时不得访问软件源"
    )
}

test_install_fail2ban_records_service_state_before_mutation() {
    (
        local log="$TEST_TMP/fail2ban-install-baseline.log"
        local running=0 enabled=0
        : > "$log"
        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        fail2ban_installed() { return 0; }
        fail2ban_service_state() {
            [ "$running" -eq 1 ] && printf '运行中\n' || printf '未运行\n'
        }
        fail2ban_service_is_enabled() { [ "$enabled" -eq 1 ]; }
        ensure_change_store() { printf '%s\n' change-store >> "$log"; }
        backup_change_file_once() { printf 'backup:%s\n' "$1" >> "$log"; }
        manifest_set_once() { printf 'manifest:%s=%s\n' "$1" "$2" >> "$log"; }
        begin_change_transaction() { printf 'begin:%s\n' "$1" >> "$log"; }
        ensure_fail2ban_service_running() {
            printf '%s\n' service-mutation >> "$log"
            running=1
            enabled=1
        }
        sync_fail2ban_sshd_port() { printf '%s\n' sync >> "$log"; }
        fail2ban_sshd_state() { printf '已启用\n'; }
        ssh_effective_ports_csv() { printf '22222\n'; }
        mark_change_applied() { printf 'applied:%s\n' "$1" >> "$log"; }

        install_fail2ban >/dev/null

        assert_file_contains "$log" '^manifest:FAIL2BAN_ACTIVE=inactive$'
        assert_file_contains "$log" '^manifest:FAIL2BAN_ENABLED=disabled$'
        assert_file_contains "$log" '^begin:FAIL2BAN_SSHD$'
        assert_file_contains "$log" '^applied:FAIL2BAN_SSHD$'
        [ "$(grep -n '^manifest:FAIL2BAN_ACTIVE=' "$log" | cut -d: -f1)" -lt \
            "$(grep -n '^service-mutation$' "$log" | cut -d: -f1)" ] ||
            fail "Fail2ban 运行状态必须在服务启动前记录"
        [ "$(grep -n '^manifest:FAIL2BAN_ENABLED=' "$log" | cut -d: -f1)" -lt \
            "$(grep -n '^service-mutation$' "$log" | cut -d: -f1)" ] ||
            fail "Fail2ban 自启状态必须在服务启用前记录"
    )
}

test_fail2ban_summary_distinguishes_inactive_and_unknown() {
    (
        local service_rc=3 jail_list=""
        fail2ban_installed() { :; }
        is_systemd() { :; }
        systemctl() {
            case "$service_rc" in 0) echo active ;; 3) echo inactive ;; esac
            return "$service_rc"
        }
        fail2ban-client() {
            [ "$*" = status ] && [ -n "$jail_list" ] || return 1
            printf 'Jail list: %s\n' "$jail_list"
        }
        assert_eq 未运行 "$(fail2ban_summary_state)"
        service_rc=1
        assert_eq 无法确认 "$(fail2ban_summary_state)"
        service_rc=0
        assert_eq 无法确认 "$(fail2ban_summary_state)"
        jail_list='nginx, sshd'
        assert_eq 无法确认 "$(fail2ban_summary_state)"
        jail_list=nginx
        assert_eq 'SSH 防护未启用' "$(fail2ban_summary_state)"
    )
}

test_fail2ban_service_state_does_not_require_client_binary() {
    (
        fail2ban_installed() { return 1; }
        is_systemd() { return 0; }
        systemctl() {
            [ "$*" = 'is-active fail2ban' ] && echo active
        }

        assert_eq "运行中" "$(fail2ban_service_state)" \
            "fail2ban-client 缺失时仍应按服务管理器记录真实运行状态"
    )
}

test_fail2ban_unsafe_baseline_and_rollback_checks() {
    (
        local log="$TEST_TMP/unknown-fail2ban" fault=active
        : > "$log"
        fail2ban_installed() { [ "$fault" != missing ]; }
        fail2ban_prior_change_state() { echo none; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        ensure_fail2ban_nftables_dependency() { :; }
        is_systemd() { :; }
        systemctl() {
            case "$1:$fault" in
                is-active:missing) echo inactive; return 4 ;;
                is-enabled:missing) echo not-found; return 4 ;;
                is-active:active|is-enabled:enabled) return 1 ;;
                is-active:starting) echo activating; return 3 ;;
                is-active:stopped) echo inactive; return 3 ;;
                is-active:*) echo active ;;
                is-enabled:*) echo enabled ;;
                stop:*|restart:*) return 0 ;;
                *) return 1 ;;
            esac
        }
        ensure_change_store() { echo write >> "$log"; return 1; }
        manifest_set_once() { echo write >> "$log"; return 1; }
        create_ssh_restore_snapshot() { echo snapshot >> "$log"; return 1; }
        for fault in active starting enabled; do
            if prepare_fail2ban_install_change 2>/dev/null; then fail '无法读取基线时不应准备安装'; fi
            if sync_fail2ban_sshd_port 2>/dev/null; then fail '无法读取基线时不应同步'; fi
            if [ "$fault" != enabled ] && begin_ssh_runtime_transaction 22 2>/dev/null; then
                fail '无法读取 Fail2ban 运行状态时不应进入 SSH 事务'
            fi
        done
        assert_empty_file "$log" '状态不明时不得创建快照或写入基线'
        restore_fail2ban_sshd_config_file() { :; }
        fail2ban-client() { :; }
        fault=active
        if restore_fail2ban_runtime_after_sync 0 2>/dev/null; then fail '未知不能视为停止'; fi
        if restore_fail2ban_sshd_sync_state '' 0 2>/dev/null; then fail '停止后必须回读'; fi
        fault=stopped
        if restore_fail2ban_sshd_sync_state '' 1; then fail '重启后已退出不能视为恢复成功'; fi
        restore_fail2ban_sshd_sync_state '' 0
        fault=missing
        assert_eq 0 "$(fail2ban_running_flag)"
        assert_eq disabled "$(fail2ban_enabled_state)"
    )
}

test_install_fail2ban_first_install_records_baseline_before_package_mutation() {
    (
        local log="$TEST_TMP/fail2ban-first-install-baseline.log"
        local installed=0 running=0 enabled=0
        local manifest_active_line manifest_enabled_line begin_line package_line
        : > "$log"
        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        fail2ban_installed() { [ "$installed" -eq 1 ]; }
        fail2ban_service_state() {
            [ "$running" -eq 1 ] && printf '运行中\n' || printf '未运行\n'
        }
        fail2ban_service_is_enabled() { [ "$enabled" -eq 1 ]; }
        ensure_change_store() { printf '%s\n' change-store >> "$log"; }
        backup_change_file_once() { printf 'backup:%s\n' "$1" >> "$log"; }
        manifest_set_once() { printf 'manifest:%s=%s\n' "$1" "$2" >> "$log"; }
        begin_change_transaction() { printf 'begin:%s\n' "$1" >> "$log"; }
        apt_get_bounded() {
            if [ "${2:-}" = install ]; then
                printf 'package-args:%s\n' "$*" >> "$log"
                printf '%s\n' package-mutation >> "$log"
                installed=1
                running=1
                enabled=1
            fi
        }
        ensure_fail2ban_service_running() { printf '%s\n' service-check >> "$log"; }
        sync_fail2ban_sshd_port() { printf '%s\n' sync >> "$log"; }
        fail2ban_sshd_state() { printf '已启用\n'; }
        ssh_effective_ports_csv() { printf '22222\n'; }
        mark_change_applied() { printf 'applied:%s\n' "$1" >> "$log"; }

        install_fail2ban >/dev/null

        assert_file_contains "$log" '^manifest:FAIL2BAN_ACTIVE=inactive$'
        assert_file_contains "$log" '^manifest:FAIL2BAN_ENABLED=disabled$'
        assert_file_contains "$log" '^begin:FAIL2BAN_SSHD$'
        assert_file_contains "$log" '^package-mutation$'
        assert_file_contains "$log" \
            '^package-args:[0-9][0-9]* install -y fail2ban nftables$' \
            "首次安装 Fail2ban 应同时安装 nftables"
        manifest_active_line="$(grep -n '^manifest:FAIL2BAN_ACTIVE=' "$log" | cut -d: -f1)"
        manifest_enabled_line="$(grep -n '^manifest:FAIL2BAN_ENABLED=' "$log" | cut -d: -f1)"
        begin_line="$(grep -n '^begin:FAIL2BAN_SSHD$' "$log" | cut -d: -f1)"
        package_line="$(grep -n '^package-mutation$' "$log" | cut -d: -f1)"
        [ "$manifest_active_line" -lt "$package_line" ] &&
            [ "$manifest_enabled_line" -lt "$package_line" ] &&
            [ "$begin_line" -lt "$package_line" ] ||
            fail "Fail2ban 首次安装前必须先记录运行、自启基线并建立事务"
    )
}

test_install_fail2ban_failure_keeps_pending_baseline() {
    (
        local log="$TEST_TMP/fail2ban-install-pending.log"
        : > "$log"
        # shellcheck disable=SC2034 # 被测安装函数动态读取。
        detect_os() { OS=debian; }
        fail2ban_sshd_configuration_healthy() { return 1; }
        fail2ban_installed() { return 0; }
        fail2ban_service_state() { printf '未运行\n'; }
        fail2ban_service_is_enabled() { return 1; }
        ensure_change_store() { :; }
        backup_change_file_once() { printf 'backup:%s\n' "$1" >> "$log"; }
        manifest_set_once() { printf 'manifest:%s=%s\n' "$1" "$2" >> "$log"; }
        begin_change_transaction() { printf 'pending:%s\n' "$1" >> "$log"; }
        ensure_fail2ban_service_running() { return 42; }
        mark_change_applied() { printf '%s\n' applied >> "$log"; }

        if install_fail2ban >/dev/null 2>&1; then
            fail "Fail2ban 服务启动失败时安装流程不得成功"
        fi
        assert_file_contains "$log" '^pending:FAIL2BAN_SSHD$'
        assert_file_not_contains "$log" '^applied$' "失败后不得把事务标记为已应用"
        assert_file_contains "$log" '^manifest:FAIL2BAN_ACTIVE=inactive$'
        assert_file_contains "$log" '^manifest:FAIL2BAN_ENABLED=disabled$'
    )
}

test_fail2ban_backup_rotation_keeps_five() {
    local dir="$TEST_TMP/fail2ban-backups" i count
    mkdir -p "$dir"
    FAIL2BAN_VPSBOX_SSHD_CONF="$dir/99-vpsbox-sshd.local"
    for i in {1..8}; do
        printf '%s\n' "$i" > "${FAIL2BAN_VPSBOX_SSHD_CONF}.bak.2026010100000${i}"
    done

    prune_fail2ban_sshd_backups
    count="$(find "$dir" -maxdepth 1 -type f -name '*.bak.*' | wc -l | tr -d ' ')"
    assert_eq 5 "$count" "Fail2ban 历史备份应只保留最近 5 份"
    [ ! -e "${FAIL2BAN_VPSBOX_SSHD_CONF}.bak.20260101000001" ] || fail "最旧备份未删除"
    [ -e "${FAIL2BAN_VPSBOX_SSHD_CONF}.bak.20260101000008" ] || fail "最新备份不应删除"
}

test_fail2ban_atomic_restore_preserves_current_on_failure() {
    (
        local dir="$TEST_TMP/fail2ban-atomic-restore"
        mkdir -p "$dir"
        FAIL2BAN_VPSBOX_SSHD_CONF="$dir/99-vpsbox-sshd.local"
        printf '%s\n' old > "$dir/backup"
        printf '%s\n' current > "$FAIL2BAN_VPSBOX_SSHD_CONF"
        chown() { return 0; }
        mv() { return 1; }

        if restore_fail2ban_sshd_config_file "$dir/backup"; then
            fail "Fail2ban 原子恢复替换失败时不得报告成功"
        fi
        assert_file_contains "$FAIL2BAN_VPSBOX_SSHD_CONF" '^current$'
    )
}

test_fail2ban_rollback_failure_is_reported() {
    (
        local backup="$TEST_TMP/fail2ban-rollback-failure.backup"
        local output="$TEST_TMP/fail2ban-rollback-failure.out"
        printf 'old-config\n' > "$backup"
        restore_fail2ban_sshd_sync_state() {
            assert_eq "$backup" "$ACTIVE_FAIL2BAN_SYNC_BACKUP" \
                "显式回滚必须在恢复期间保持中断恢复备份句柄"
            assert_eq 0 "$ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING" \
                "显式回滚必须在恢复期间保持原服务状态"
            return 23
        }

        if fail2ban_sync_failure_with_rollback \
            "Fail2ban 测试失败" "$backup" 0 >"$output" 2>&1; then
            fail "Fail2ban 回滚失败路径不得报告成功"
        fi
        assert_file_contains "$output" '同步前状态未能完整恢复'
        assert_file_not_contains "$output" '已恢复同步前的配置与服务状态'
        assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_BACKUP" \
            "显式回滚返回后必须消费中断恢复备份句柄"
        assert_eq "" "$ACTIVE_FAIL2BAN_SYNC_WAS_RUNNING" \
            "显式回滚返回后必须消费中断恢复活动标记"
    )
}

test_interrupted_explicit_rollback_is_finished_by_exit_cleanup() {
    local backup="$TEST_TMP/fail2ban-interrupted-rollback.backup"
    local restore_count="$TEST_TMP/fail2ban-interrupted-rollback.count"
    local status
    printf 'old-config\n' > "$backup"
    printf '0\n' > "$restore_count"

    if (
        reset_mock
        restore_fail2ban_sshd_sync_state() {
            local count
            count="$(cat "$restore_count")"
            count=$((count + 1))
            printf '%s\n' "$count" > "$restore_count"
            [ "$count" -gt 1 ] || exit 130
        }

        trap cleanup_vpsbox_runtime EXIT
        fail2ban_sync_failure_with_rollback \
            "Fail2ban 测试失败" "$backup" 0
    ) > "$TEST_TMP/fail2ban-interrupted-rollback.out" 2>&1; then
        fail "显式回滚中断后不得报告成功"
    else
        status=$?
    fi

    assert_eq 130 "$status" "显式回滚中断应保留原退出码"
    assert_eq 2 "$(cat "$restore_count")" \
        "显式回滚被中断后 EXIT 清理必须接管并完成一次恢复"
}

main() {
    local -a required=(
        fail2ban_action_names
        fail2ban_sshd_runtime_ports_match
        fail2ban_ipv4_in_text
        production_fail2ban_local_ipv4_text
        ensure_fail2ban_nftables_dependency
        verify_fail2ban_real_ban
        verify_fail2ban_real_ban_advisory
        cleanup_active_fail2ban_test
        cleanup_active_fail2ban_sync
        arm_fail2ban_sync_rollback
    )
    local name
    local -a tests=(
        test_action_parser
        test_real_local_ipv4_text_prefers_ip_and_falls_back_to_hostname
        test_sshd_config_forces_nftables_banaction
        test_missing_nftables_dependency_is_installed_automatically
        test_nftables_dependency_install_requires_nft_command
        test_exact_ipv4_match
        test_successful_real_ban_round_trip
        test_unknown_action_is_rejected_before_ban
        test_missing_backend_rule_is_cleaned
        test_cleanup_keeps_residual_state_visible
        test_runtime_cleanup_reuses_active_unban
        test_stale_active_test_blocks_new_ban
        test_sync_deep_validation_failure_warns_and_commits
        test_sync_non_nftables_backend_rolls_back
        test_sync_config_precheck_failure_rolls_back
        test_sync_service_failure_rolls_back
        test_sync_jail_not_ready_rolls_back
        test_sync_port_mismatch_rolls_back
        test_sync_residual_test_ip_warns_and_commits
        test_install_fail2ban_residual_deep_check_warns_and_succeeds
        test_sync_restores_initial_stopped_state
        test_interrupted_sync_restores_initial_stopped_state
        test_interrupted_sync_restores_initial_running_state
        test_interrupted_sync_cleanup_failure_is_consumed_once
        test_invalid_restored_config_still_stops_initially_stopped_service
        test_invalid_restored_config_does_not_restart_initially_running_service
        test_sync_healthy_configuration_only_checks_nftables_dependency
        test_fail2ban_health_requires_canonical_current_config
        test_install_fail2ban_healthy_only_checks_nftables_dependency
        test_installed_fail2ban_repairs_without_package_manager
        test_install_fail2ban_records_service_state_before_mutation
        test_fail2ban_service_state_does_not_require_client_binary
        test_fail2ban_summary_distinguishes_inactive_and_unknown
        test_fail2ban_unsafe_baseline_and_rollback_checks
        test_install_fail2ban_first_install_records_baseline_before_package_mutation
        test_install_fail2ban_failure_keeps_pending_baseline
        test_fail2ban_backup_rotation_keeps_five
        test_fail2ban_atomic_restore_preserves_current_on_failure
        test_fail2ban_rollback_failure_is_reported
        test_interrupted_explicit_rollback_is_finished_by_exit_cleanup
    )

    for name in "${required[@]}"; do
        require_function "$name"
    done

    run_registered_test_suite \
        "${BASH_SOURCE[0]}" "Fail2Ban mock tests" "${tests[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
