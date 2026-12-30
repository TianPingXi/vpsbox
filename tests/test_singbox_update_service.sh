#!/usr/bin/env bash

set -euo pipefail
# shellcheck source=tests/test_helper.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/test_helper.sh"
# shellcheck source=../vpsbox.sh
source "$REPO_DIR/vpsbox.sh"
trap 'rm -rf -- "$TEST_TMP"' EXIT

write_update_test_binary() {
    printf '#!/bin/sh\nprintf "sing-box version %s\\n"\n' "$1" > "$case_binary"
    chmod 755 "$case_binary"
}

setup_service_update_case() {
    case_root="$TEST_TMP/$1"
    case_manager="${2:-systemd}"
    case_active=1 case_enabled=1 case_managed=0 case_failure=early
    case_reload_failure=0 case_restore_failure=0 case_package=none
    mkdir -p "$case_root/bin"
    case_binary="$case_root/bin/sing-box"
    write_update_test_binary 1.13.13
    PATH="$case_root/bin:$PATH"
    VPSBOX_STATE_DIR="$case_root/state"
    SINGBOX_UPDATE_TRANSACTION_DIR="$VPSBOX_STATE_DIR/singbox-update"
    # shellcheck disable=SC2034 # 生产事务函数动态读取。
    SINGBOX_UPDATE_TRANSACTION_STATE="$SINGBOX_UPDATE_TRANSACTION_DIR/state"
    mock_singbox_update_service_files "$case_root/service-files"
    singbox_update_service_manager() { printf '%s\n' "$case_manager"; }
    case_entry=systemd-local
    [ "$case_manager" != openrc ] || case_entry=openrc
    printf 'ExecStart=%s run -c /etc/sing-box/custom.json\nUser=custom\n' "$case_binary" \
        > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
    chmod 640 "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
    cp -a "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" "$case_root/original"
    : > "$case_root/events"
    # 既有回滚用例从用户已同意切换自定义服务的场景开始。拒绝及 EOF 另行测试。
    exec <<< YES

    # 节点校验、包安装、进程与服务管理均使用替身；事务、文件恢复和状态恢复用生产函数。
    singbox_binary_is_package_managed() { return 0; }
    ensure_node_dependencies() { return 0; }
    node_core_artifacts_present() { return 0; }
    node_exists() { return 0; }
    configured_node_protocols() { printf 'vless,ss\n'; }
    require_valid_node_state_if_present() { return 0; }
    # shellcheck disable=SC2034 # 生产运行验收读取节点信息。
    load_protocol_state() {
        if [ "$1" = vless ]; then PORT=20002 DOMAIN=vless.example REALITY_PRIVATE_KEY=fixture
        else PORT=20001; fi
    }
    check_node_config_set() { return 0; }
    repair_node_uri_cache_best_effort() { return 0; }
    service_manager_is_active() { [ "$case_active" = 1 ]; }
    service_is_enabled() { [ "$case_enabled" = 1 ]; }
    singbox_config_pids() { [ "$case_managed" = 0 ] || printf '424242\n'; }
    service_stop() { case_active=0; case_managed=0; }
    stop_singbox_config_processes() { case_managed=0; }
    service_enable() { case_enabled=1; }
    service_disable() { case_enabled=0; }
    service_start() {
        printf '%s\n' start >> "$case_root/events"
        case_active=1
        if grep -q 'run -C ' "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; then
            case_managed=1
        fi
    }
    systemctl() {
        [ "$*" = daemon-reload ] || return 2
        printf '%s\n' reload >> "$case_root/events"
        [ "$case_reload_failure" = 0 ]
    }
    prepare_singbox_rollback_package() {
        [ "$case_package" = available ] || return 23
        : > "$2/old.deb"
        printf '%s\n' "$2/old.deb"
    }
    install_singbox_package_file() {
        write_update_test_binary 1.13.13
        printf 'package unit\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
        case_active=1
    }
    run_singbox_installer() {
        if [ "$case_failure" != early ]; then
            write_update_test_binary 1.13.14
            local entry
            while IFS= read -r entry; do
                printf 'new package unit\n' > "$SINGBOX_TEST_SERVICE_ROOT/$entry"
            done < <(singbox_update_service_entries "$case_manager")
        fi
        return 23
    }
    # 只在恢复文件的最终 rename 处注入失败，不绕过生产恢复逻辑。
    mv() {
        if [ "$case_restore_failure" = 1 ] && [[ "${!#}" == "$SINGBOX_TEST_SERVICE_ROOT/"* ]]; then
            return 23
        fi
        command mv "$@"
    }
    setup_service() { fail '更新失败的回滚不得重建服务模板'; }
}

assert_service_update_restored() {
    local active="$1" enabled="$2" managed="$3" entry
    assert_eq 1.13.13 "$(singbox_version)"
    cmp -s "$case_root/original" "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" || fail '原服务定义必须逐字恢复'
    assert_eq 640 "$(stat -c '%a' "$SINGBOX_TEST_SERVICE_ROOT/$case_entry")"
    assert_eq 0:0 "$(stat -c '%u:%g' "$SINGBOX_TEST_SERVICE_ROOT/$case_entry")"
    assert_eq "$active" "$case_active"
    assert_eq "$enabled" "$case_enabled"
    assert_eq "$managed" "$case_managed"
    while IFS= read -r entry; do
        [ "$entry" = "$case_entry" ] || [ ! -e "$SINGBOX_TEST_SERVICE_ROOT/$entry" ] ||
            fail '原本不存在的服务文件必须清除'
    done < <(singbox_update_service_entries "$case_manager")
    [ ! -e "$SINGBOX_UPDATE_TRANSACTION_DIR" ] || fail '成功恢复后应清理事务'
}

test_update_failure_restores_original_service_matrix() {
    require_root_permission_semantics || return "$?"
    local manager phase active enabled managed
    for manager in systemd openrc; do
        for phase in early mutated; do
            for active in 0 1; do
                for enabled in 0 1; do
                    for managed in 0 1; do
                        [ "$active" = 1 ] || [ "$managed" = 0 ] || continue
                        (
                            setup_service_update_case "$manager-$phase-$active-$enabled-$managed" "$manager"
                            case_failure="$phase" case_active="$active" case_enabled="$enabled" case_managed="$managed"
                            if [ "$managed" = 1 ]; then
                                sed -i 's@run -c /etc/sing-box/custom.json@run -C /etc/sing-box/vpsbox.d@' \
                                    "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                                cp -a "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" "$case_root/original"
                            fi
                            wait_for_port_listener() { printf 'listener:%s:%s\n' "$1" "$2" >> "$case_root/events"; }
                            if update_singbox > "$case_root/output" 2>&1; then fail '安装失败必须返回失败'; fi
                            assert_service_update_restored "$active" "$enabled" "$managed"
                            if [ "$managed" = 1 ]; then
                                assert_file_contains "$case_root/events" '^listener:20002:tcp$'
                                assert_file_contains "$case_root/events" '^listener:20001:both$'
                            else
                                assert_file_not_contains "$case_root/events" '^listener:' '停服或自定义服务回滚不应要求节点监听'
                            fi
                        )
                    done
                done
            done
        done
    done
}

test_update_package_rollback_restores_custom_service() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case package
        case_package=available case_failure=mutated
        if update_singbox > "$case_root/output" 2>&1; then fail '安装失败必须返回失败'; fi
        assert_service_update_restored 1 1 0
    )
}

test_update_service_snapshot_recovers_on_next_start() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case startup
        local backup_dir='' enabled='' active=''
        prepare_singbox_update_transaction "$case_binary" 1.13.13 backup_dir enabled active
        case_failure=mutated
        run_singbox_installer || true
        # 丢弃进程内句柄，恢复只能依赖持久记录。
        # shellcheck disable=SC2034 # 生产事务清理函数动态读取。
        ACTIVE_SINGBOX_UPDATE_DIR=''
        recover_pending_singbox_update > "$case_root/output" 2>&1
        assert_service_update_restored 1 1 0
    )
}

test_update_service_restore_failure_retains_transaction() {
    require_root_permission_semantics || return "$?"
    local failure
    for failure in file reload start; do
        (
            setup_service_update_case "restore-$failure"
            case_failure=mutated case_package=available
            case "$failure" in
                file) case_restore_failure=1 ;;
                reload) case_reload_failure=1 ;;
                start) service_start() { return 23; } ;;
            esac
            if update_singbox > "$case_root/output" 2>&1; then fail '恢复失败不得报成功'; fi
            [ -f "$SINGBOX_UPDATE_TRANSACTION_DIR/pending" ] || fail '恢复失败必须保留事务'
            assert_eq 0 "$case_active"
            if [ "$failure" != start ]; then
                assert_file_not_contains "$case_root/events" '^start$' '文件或 reload 失败后不得启动服务'
            fi
        )
    done
}

test_failed_rollback_package_is_stopped_before_binary_fallback() {
    require_root_permission_semantics || return "$?"
    local failure
    for failure in binary stop; do
        (
            setup_service_update_case "package-failure-$failure"
            case_active=0 case_enabled=0 case_failure=mutated case_package=available
            local package_attempted=0
            install_singbox_package_file() {
                write_update_test_binary 1.13.13
                printf 'package unit\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                case_active=1
                package_attempted=1
                return 23
            }
            service_stop() {
                if [ "$package_attempted" = 1 ] && [ "$failure" = stop ]; then
                    return 23
                fi
                case_active=0
                case_managed=0
            }
            mv() {
                if [ "${!#}" = "$case_binary" ]; then
                    printf 'binary-replace:active=%s\n' "$case_active" >> "$case_root/events"
                    return 23
                fi
                command mv "$@"
            }
            if update_singbox > "$case_root/output" 2>&1; then fail '回滚失败必须返回失败'; fi
            [ -f "$SINGBOX_UPDATE_TRANSACTION_DIR/pending" ] || fail '回滚失败必须保留事务'
            if [ "$failure" = binary ]; then
                assert_eq 0 "$case_active" '旧包失败且二进制替换失败后不得留下意外启动的服务'
                assert_file_contains "$case_root/events" '^binary-replace:active=0$' '替换二进制前必须先停止旧包启动的服务'
                assert_file_contains "$case_root/output" '旧 sing-box 二进制恢复失败'
            else
                assert_empty_file "$case_root/events" '旧包启动的服务无法停止时不得覆盖二进制或启动服务'
                assert_file_contains "$case_root/output" '回滚软件包后的 sing-box 未能停止'
            fi
        )
    done
}

test_update_restores_absent_service_and_vendor_definition() {
    require_root_permission_semantics || return "$?"
    local layout
    for layout in absent vendor; do
        (
            setup_service_update_case "layout-$layout"
            rm "$SINGBOX_TEST_SERVICE_ROOT/systemd-local"
            case_active=0 case_enabled=0 case_failure=mutated
            if [ "$layout" = vendor ]; then
                case_entry=systemd-usr
                cp -a "$case_root/original" "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                case_active=1
            fi
            if update_singbox > "$case_root/output" 2>&1; then fail '安装失败必须返回失败'; fi
            if [ "$layout" = vendor ]; then
                assert_service_update_restored 1 0 0
            else
                [ -z "$(find "$SINGBOX_TEST_SERVICE_ROOT" -type f -print)" ] || fail '原本没有服务文件时必须清除新增文件'
                assert_eq 0 "$case_active"
                assert_eq 0 "$case_enabled"
                [ ! -e "$SINGBOX_UPDATE_TRANSACTION_DIR" ] || fail '完整恢复后应清理事务'
            fi
        )
    done
}

test_update_service_snapshot_damage_and_legacy_are_rejected() {
    require_root_permission_semantics || return "$?"
    local damage
    for damage in corrupt missing symlink legacy binary; do
        (
            setup_service_update_case "damage-$damage"
            local backup_dir='' enabled='' active=''
            prepare_singbox_update_transaction "$case_binary" 1.13.13 backup_dir enabled active
            case_failure=mutated
            run_singbox_installer || true
            case "$damage" in
                corrupt) printf 'tamper\n' >> "$backup_dir/service/systemd-local" ;;
                missing) rm "$backup_dir/service/systemd-local" ;;
                symlink) mv "$backup_dir/service/systemd-local" "$backup_dir/saved"; ln -s ../saved "$backup_dir/service/systemd-local" ;;
                legacy) sed -i 's/^version=.*/version=1/; /^node_protocols=/d' "$backup_dir/state"; rm -rf "$backup_dir/service" ;;
                binary) rm "$backup_dir/old-binary" ;;
            esac
            if recover_pending_singbox_update > "$case_root/output" 2>&1; then fail '不完整事务必须拒绝恢复'; fi
            if [ "$damage" = legacy ]; then assert_file_contains "$case_root/output" '旧版 sing-box 更新事务没有原服务定义快照'; fi
            assert_eq 1.13.14 "$(singbox_version)" '拒绝恢复时不得改写二进制'
            assert_empty_file "$case_root/events" '拒绝恢复时不得 reload 或启动服务'
            [ -f "$backup_dir/pending" ] || fail '不完整事务必须保留'
        )
    done
}

test_update_managed_service_restore_requires_original_process() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case missing-managed-process
        case_managed=1 case_failure=mutated
        sed -i 's@run -c /etc/sing-box/custom.json@run -C /etc/sing-box/vpsbox.d@' \
            "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
        service_start() { case_active=1; case_managed=0; }
        if update_singbox > "$case_root/output" 2>&1; then fail '原受管进程缺失时不得报告恢复成功'; fi
        [ -f "$SINGBOX_UPDATE_TRANSACTION_DIR/pending" ] || fail '服务状态恢复不完整必须保留事务'
        assert_file_contains "$case_root/output" '原服务状态恢复失败'
    )
}

test_custom_service_requires_explicit_consent() {
    local action
    require_root_permission_semantics || return "$?"
    for action in update_singbox start_service_action restart_service_action begin_node_creation_transaction; do
        (
            setup_service_update_case "guard-$action"
            ensure_node_runtime_commands() { :; }
            prepare_singbox_update_transaction() { fail '未确认时不得准备更新事务'; }
            begin_node_transaction() { fail '未确认时不得创建节点事务'; }
            install_singbox_if_missing() { fail '未确认时不得安装或改写服务'; }
            if "$action" SS </dev/null >"$case_root/out" 2>&1; then fail '未确认时不得接管'; fi
            assert_file_contains "$case_root/out" '自定义'
            assert_service_update_restored 1 1 0
        )
    done
    (
        setup_service_update_case guard-stopped
        case_active=0
        prepare_singbox_update_transaction() { fail '不得覆盖已停止的自定义服务'; }
        if update_singbox <<< n >"$case_root/out" 2>&1; then fail '不得自动接管停止的自定义服务'; fi
        assert_file_contains "$case_root/out" '自定义'
        assert_service_update_restored 0 1 0
        confirm_singbox_service_change <<< YES
        singbox_service_definition_is_current() { :; }
        confirm_singbox_service_change </dev/null || fail '模板一致不应要求确认'
        case_active=1
        if confirm_singbox_service_change </dev/null; then fail '模板一致但运行自定义配置也要确认'; fi
    )
}

test_update_checks_running_node_listeners_before_commit() {
    local scenario
    require_root_permission_semantics || return "$?"
    for scenario in missing-vless missing-ss-tcp missing-ss-udp ready stopped; do
        (
            setup_service_update_case "listeners-$scenario"
            [ "$scenario" != stopped ] || case_active=0
            run_singbox_installer() { write_update_test_binary "$SINGBOX_RELEASE_VERSION"; }
            setup_service() { printf 'ExecStart=%s run -C /etc/sing-box/vpsbox.d\n' "$case_binary" > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; }
            sleep() { :; }
            ss() {
                printf 'ss:%s\n' "$*" >> "$case_root/events"
                case "$*" in
                    '-H -ltnp')
                        [ "$scenario" = missing-vless ] || printf 'LISTEN 0 128 0.0.0.0:20002 0.0.0.0:* users:(("sing-box",pid=424242,fd=3))\n'
                        [ "$scenario" = missing-ss-tcp ] || printf 'LISTEN 0 128 0.0.0.0:20001 0.0.0.0:* users:(("sing-box",pid=424242,fd=3))\n' ;;
                    '-H -lunp')
                        [ "$scenario" = missing-ss-udp ] || printf 'UNCONN 0 0 0.0.0.0:20001 0.0.0.0:* users:(("sing-box",pid=424242,fd=3))\n' ;;
                    *) return 2 ;;
                esac
            }
            case "$scenario" in
                missing-*)
                    if update_singbox > "$case_root/output" 2>&1; then fail "监听缺失时不得提交更新：$scenario"; fi
                    assert_file_contains "$case_root/output" '节点完整性或监听验收失败'
                    assert_file_not_contains "$case_root/output" '更新完成'
                    assert_service_update_restored 1 1 0 ;;
                ready|stopped)
                    update_singbox > "$case_root/output" 2>&1
                    assert_eq "$SINGBOX_RELEASE_VERSION" "$(singbox_version)"
                    [ ! -e "$SINGBOX_UPDATE_TRANSACTION_DIR" ] || fail '成功更新必须清理事务'
                    if [ "$scenario" = stopped ]; then
                        assert_eq 0 "$case_active"
                        assert_file_not_contains "$case_root/events" '^(ss:|start)'
                    else
                        assert_eq 1 "$case_active"
                        assert_file_contains "$case_root/events" '^ss:-H -lunp$'
                    fi ;;
            esac
        )
    done
}

test_update_rechecks_service_after_listeners() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case listener-exit
        case_managed=1
        printf 'ExecStart=%s run -C /etc/sing-box/vpsbox.d\n' "$case_binary" > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
        cp -a "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" "$case_root/original"
        run_singbox_installer() { write_update_test_binary "$SINGBOX_RELEASE_VERSION"; }
        setup_service() { :; }
        # 最后一次监听检查仍成功，但新版服务已经退出，回滚后则只剩服务管理器报告 active。
        wait_for_port_listener() {
            [ "$2" = both ] || return 0
            if [ "$(singbox_version)" = "$SINGBOX_RELEASE_VERSION" ]; then
                case_active=0
            else
                case_managed=0
            fi
        }
        if update_singbox > "$case_root/output" 2>&1; then fail '监听验收期间服务退出不得提交更新'; fi
        assert_file_not_contains "$case_root/output" '更新完成'
        assert_file_contains "$case_root/output" '旧 sing-box 已恢复，但受管节点完整性或监听验收失败'
        assert_eq 1.13.13 "$(singbox_version)"
        singbox_update_transaction_valid || fail '回滚验收时受管进程消失必须保留事务'
        wait_for_port_listener() { :; }
        recover_pending_singbox_update > "$case_root/retry" 2>&1
        assert_service_update_restored 1 1 1
    )
}

test_update_rollback_requires_managed_listeners_on_retry() {
    require_root_permission_semantics || return "$?"
    (
        local udp_ready=0
        setup_service_update_case rollback-listeners
        case_managed=1 case_package=available
        printf 'ExecStart=%s run -C /etc/sing-box/vpsbox.d\n' "$case_binary" > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
        cp -a "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" "$case_root/original"
        run_singbox_installer() { write_update_test_binary "$SINGBOX_RELEASE_VERSION"; }
        setup_service() { :; }
        wait_for_port_listener() {
            printf '%s:%s:%s\n' "$(singbox_version)" "$1" "$2" >> "$case_root/events"
            [ "$2" != both ] || [ "$udp_ready" = 1 ]
        }
        if update_singbox > "$case_root/output" 2>&1; then fail '新版和旧版均缺监听时不得提交'; fi
        assert_file_contains "$case_root/events" "^$SINGBOX_RELEASE_VERSION:20001:both$"
        assert_file_contains "$case_root/events" '^1\.13\.13:20001:both$'
        assert_file_contains "$case_root/output" '旧 sing-box 已恢复，但受管节点完整性或监听验收失败'
        assert_file_not_contains "$case_root/output" '更新完成|旧 sing-box 二进制和服务状态已恢复'
        assert_file_contains "$SINGBOX_UPDATE_TRANSACTION_STATE" '^node_protocols=vless,ss$'
        singbox_update_transaction_valid || fail '回滚验收失败必须保留可恢复事务'

        if uninstall_all </dev/null > "$case_root/uninstall" 2>&1; then fail '未恢复时不得进入卸载流程'; fi
        assert_file_contains "$case_root/uninstall" '尚未恢复的 sing-box 更新'
        if update_singbox > "$case_root/retry" 2>&1; then fail '未恢复时不得再次更新'; fi
        assert_file_contains "$case_root/retry" '尚未恢复的 sing-box 更新'

        # 启动恢复不能因为某一协议的配置与状态同时消失而缩小验收范围。
        udp_ready=1
        configured_node_protocols() { printf 'vless\n'; }
        if recover_pending_singbox_update > "$case_root/output" 2>&1; then fail '原节点缺失时不得清理恢复材料'; fi
        assert_file_contains "$case_root/output" '当前节点协议与 sing-box 更新前不一致'
        configured_node_protocols() { printf 'vless,ss\n'; }
        recover_pending_singbox_update > "$case_root/output" 2>&1
        assert_service_update_restored 1 1 1
    )
}

test_update_rollback_checks_nodes_without_managed_listeners() {
    local active
    require_root_permission_semantics || return "$?"
    for active in 0 1; do
        (
            setup_service_update_case "rollback-static-$active"
            case_active="$active"
            # 原服务停止或运行自定义配置，都应保留更新前已有的受管节点。
            run_singbox_installer() {
                write_update_test_binary "$SINGBOX_RELEASE_VERSION"
                configured_node_protocols() { printf 'none\n'; }
                return 23
            }
            wait_for_port_listener() { printf 'listener\n' >> "$case_root/events"; return 1; }
            if update_singbox > "$case_root/output" 2>&1; then fail '安装失败不应成功'; fi
            assert_eq 1.13.13 "$(singbox_version)"
            assert_eq "$active" "$case_active"
            singbox_update_transaction_valid || fail '节点丢失时不得清理停服或自定义服务的恢复材料'
            assert_file_contains "$case_root/output" '当前节点协议与 sing-box 更新前不一致'

            configured_node_protocols() { printf 'vless,ss\n'; }
            require_valid_node_state_if_present() { return 1; }
            if recover_pending_singbox_update > "$case_root/output" 2>&1; then fail '节点不完整时不得完成恢复'; fi
            singbox_update_transaction_valid || fail '重试失败必须保留恢复材料'
            require_valid_node_state_if_present() { return 0; }
            recover_pending_singbox_update > "$case_root/output" 2>&1
            assert_service_update_restored "$active" 1 0
            assert_file_not_contains "$case_root/events" '^listener$'
        )
    done
}

test_update_requires_readable_protocol_record() {
    local fault
    require_root_permission_semantics || return "$?"
    for fault in missing symlink field no-nodes; do
        (
            setup_service_update_case "protocol-record-$fault"
            if [ "$fault" = no-nodes ]; then
                node_core_artifacts_present() { return 1; }
                configured_node_protocols() { printf 'none\n'; }
            fi
            setup_service() { printf 'ExecStart=%s run -C /etc/sing-box/vpsbox.d\n' "$case_binary" > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; }
            wait_for_port_listener() { :; }
            run_singbox_installer() {
                write_update_test_binary "$SINGBOX_RELEASE_VERSION"
                mv "$SINGBOX_UPDATE_TRANSACTION_STATE" "$case_root/original-state" || return 1
                case "$fault" in
                    missing) configured_node_protocols() { printf 'vless\n'; } ;;
                    symlink) ln -s "$case_root/original-state" "$SINGBOX_UPDATE_TRANSACTION_STATE" ;;
                    field) sed '/^node_protocols=/d' "$case_root/original-state" > "$SINGBOX_UPDATE_TRANSACTION_STATE" &&
                        chmod 600 "$SINGBOX_UPDATE_TRANSACTION_STATE" ;;
                    no-nodes) : ;;
                esac
            }
            if update_singbox > "$case_root/output" 2>&1; then fail "记录损坏时不得完成更新：$fault"; fi
            assert_file_contains "$case_root/output" '无法读取 sing-box 更新前的节点协议清单'
            assert_file_not_contains "$case_root/output" '更新完成'
            assert_eq 1.13.13 "$(singbox_version)"
            [ -f "$SINGBOX_UPDATE_TRANSACTION_DIR/pending" ] && [ -f "$SINGBOX_UPDATE_TRANSACTION_DIR/old-binary" ] ||
                fail '回滚无法验收时必须保留事务和旧二进制'
            mv -f "$case_root/original-state" "$SINGBOX_UPDATE_TRANSACTION_STATE"
            if [ "$fault" = missing ]; then configured_node_protocols() { printf 'vless,ss\n'; }; fi
            recover_pending_singbox_update > "$case_root/retry" 2>&1
            assert_service_update_restored 1 1 0
        )
    done
}

test_pending_update_blocks_start_but_allows_emergency_stop() {
    require_root_permission_semantics || return "$?"
    (
        local backup_dir='' enabled='' active='' action
        setup_service_update_case pending-actions
        prepare_singbox_update_transaction "$case_binary" 1.13.13 backup_dir enabled active
        forbid_init
        ensure_node_runtime_commands() { forbid '未恢复时不得准备启动依赖'; }
        for action in start_service_action restart_service_action; do
            if "$action" > "$case_root/output" 2>&1; then fail "更新未恢复时不得执行 $action"; fi
            assert_file_contains "$case_root/output" '尚未恢复的 sing-box 更新'
        done
        assert_no_forbidden
        assert_empty_file "$case_root/events"
        stop_service_action > "$case_root/output" 2>&1
        assert_eq 0 "$case_active"
        assert_file_contains "$case_root/output" '恢复.*可能重新启动'
        assert_file_contains "$case_root/output" '服务已停止'
        singbox_update_transaction_valid || fail '紧急停止不得破坏恢复依据'
        recover_pending_singbox_update > "$case_root/retry" 2>&1
        assert_service_update_restored 1 1 0
        stop_service_action > "$case_root/output" 2>&1
        assert_file_not_contains "$case_root/output" '可能重新启动'
    )
}

test_update_protocol_record_versions() {
    local scenario
    require_root_permission_semantics || return "$?"
    for scenario in missing invalid duplicate v2-with-list v2-without-list; do
        (
            local backup_dir='' enabled='' active=''
            setup_service_update_case "version-$scenario"
            prepare_singbox_update_transaction "$case_binary" 1.13.13 backup_dir enabled active
            cp -a "$backup_dir/state" "$case_root/saved-state"
            case "$scenario" in
                missing) sed -i '/^node_protocols=/d' "$backup_dir/state" ;;
                invalid) sed -i 's/^node_protocols=.*/node_protocols=other/' "$backup_dir/state" ;;
                duplicate) printf 'node_protocols=vless\n' >> "$backup_dir/state" ;;
                v2-with-list) sed -i 's/^version=.*/version=2/' "$backup_dir/state" ;;
                v2-without-list) sed -i 's/^version=.*/version=2/; /^node_protocols=/d' "$backup_dir/state" ;;
            esac
            write_update_test_binary "$SINGBOX_RELEASE_VERSION"
            if [ "$scenario" != v2-without-list ]; then
                configured_node_protocols() { printf 'vless\n'; }
                if recover_pending_singbox_update > "$case_root/output" 2>&1; then
                    fail "协议清单损坏或节点缺失时不得报告恢复成功：$scenario"
                fi
                [ -f "$backup_dir/pending" ] && [ -f "$backup_dir/old-binary" ] || fail '必须保留更新事务'
                if [ "$scenario" = v2-with-list ]; then
                    assert_file_contains "$case_root/output" '当前节点协议与 sing-box 更新前不一致'
                else
                    assert_eq "$SINGBOX_RELEASE_VERSION" "$(singbox_version)"
                    assert_empty_file "$case_root/events" '清单无效必须在操作服务前拒绝恢复'
                    cp -a "$case_root/saved-state" "$backup_dir/state"
                fi
                configured_node_protocols() { printf 'vless,ss\n'; }
            fi
            assert_file_contains "$case_root/saved-state" '^version=3$'
            recover_pending_singbox_update > "$case_root/retry" 2>&1
            assert_service_update_restored 1 1 0
        )
    done
}

test_update_snapshot_failure_prevents_installer() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case snapshot-failure
        chmod 666 "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
        run_singbox_installer() { printf 'installer\n' >> "$case_root/events"; return 23; }
        if update_singbox > "$case_root/output" 2>&1; then fail '快照失败必须中止更新'; fi
        assert_empty_file "$case_root/events"
        assert_eq 1 "$case_active"
        assert_eq 1.13.13 "$(singbox_version)"
    )
}

test_update_commit_failure_respects_pending_marker() {
    require_root_permission_semantics || return "$?"
    local stage
    for stage in before after; do
        (
            setup_service_update_case "commit-$stage"
            case_active=0
            run_singbox_installer() { write_update_test_binary "$SINGBOX_RELEASE_VERSION"; }
            setup_service() { printf 'run -C managed\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; }
            rm() {
                if [ "$stage" = before ] && [ "$*" = "-f -- $SINGBOX_UPDATE_TRANSACTION_DIR/pending" ] &&
                    [ ! -e "$case_root/failed-once" ]; then
                    : > "$case_root/failed-once"
                    return 23
                fi
                command rm "$@"
            }
            sync_node_transaction_store() {
                [ "$stage" != after ] || singbox_update_pending
            }
            if update_singbox > "$case_root/output" 2>&1; then fail '更新收尾失败必须返回非零'; fi
            assert_file_not_contains "$case_root/output" '更新完成'
            if [ "$stage" = before ]; then
                assert_file_contains "$case_root/output" '更新未提交'
                assert_service_update_restored 0 1 0
            else
                assert_file_contains "$case_root/output" '新版已保留'
                if singbox_update_pending; then fail '移除标记后不能留下待回滚状态'; fi
                recover_pending_singbox_update
                assert_eq "$SINGBOX_RELEASE_VERSION" "$(singbox_version)"
                assert_eq 0 "$case_active"
                assert_file_not_contains "$case_root/events" '^(start|reload)$'
            fi
        )
    done
}

test_update_failure_does_not_replace_binary_while_still_active() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case active-after-stop
        case_failure=late
        service_stop() { return 0; }
        if update_singbox > "$case_root/output" 2>&1; then fail '无法停服不得报告恢复成功'; fi
        assert_file_contains "$case_root/output" '拒绝在运行中覆盖二进制'
        assert_eq 1.13.14 "$(singbox_version)"
        singbox_update_transaction_valid || fail '停服失败应保留恢复材料'
        service_stop() { case_active=0; case_managed=0; }
        recover_pending_singbox_update > "$case_root/retry" 2>&1
        assert_service_update_restored 1 1 0
    )
}

test_update_rejects_version_output_on_command_failure() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case invalid-version
        run_singbox_installer() {
            write_update_test_binary "$SINGBOX_RELEASE_VERSION"
            printf 'exit 23\n' >> "$case_binary"
        }
        if update_singbox > "$case_root/output" 2>&1; then fail '版本命令失败时不得提交更新'; fi
        assert_file_contains "$case_root/output" '安装后的 sing-box 版本异常'
        assert_service_update_restored 1 1 0
        printf 'exit 23\n' >> "$case_binary"
        if singbox_binary_version_at "$case_binary" > "$case_root/version"; then fail '不能信任失败的版本命令'; fi
        assert_empty_file "$case_root/version"
        singbox_summary_line > "$case_root/summary"
        assert_file_contains "$case_root/summary" '版本未知'
        if update_singbox > "$case_root/retry" 2>&1; then fail '读取旧版本失败应中止'; fi
        assert_file_contains "$case_root/retry" '无法识别当前 sing-box 版本'
    )
}

test_menu_start_failure_restores_stopped_service() {
    require_root_permission_semantics || return "$?"
    local mode
    for mode in light missing start-failed; do
        (
            setup_service_update_case "start-$mode"
            case_enabled=0 case_active=0
            ensure_node_runtime_commands() { :; }
            singbox_service_definition_is_current() { [ "$mode" != missing ]; }
            if [ "$mode" = missing ]; then rm "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; fi
            setup_service() {
                printf 'run -C managed\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                service_enable
            }
            service_start() {
                case_active=1 case_managed=1
                [ "$mode" != start-failed ]
            }
            verify_current_node_runtime() { return 1; }
            if start_service_action > "$case_root/output" 2>&1; then fail '启动失败必须返回非零'; fi
            assert_file_contains "$case_root/output" '已恢复操作前的 sing-box 服务状态'
            assert_eq 0 "$case_active"
            assert_eq 0 "$case_managed"
            assert_eq 0 "$case_enabled"
            if [ "$mode" = missing ]; then
                [ ! -e "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" ] || fail '不得留下新增的服务定义'
            else
                assert_empty_file "$case_root/events" '轻量启动失败不应重写服务定义'
            fi
        )
    done
}

test_menu_restart_failure_restores_service_definition_and_state() {
    require_root_permission_semantics || return "$?"
    local mode
    for mode in setup custom managed; do
        (
            setup_service_update_case "restart-$mode"
            case_enabled=0
            ensure_node_runtime_commands() { :; }
            if [ "$mode" = managed ]; then
                case_managed=1
                printf 'run -C previous\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                cp -a "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" "$case_root/original"
            fi
            setup_service() {
                printf 'run -C managed\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
                service_enable
                [ "$mode" != setup ]
            }
            verify_current_node_runtime() {
                printf 'verify\n' >> "$case_root/events"
                cmp -s "$case_root/original" "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"
            }
            if restart_service_action > "$case_root/output" 2>&1; then fail '重启失败必须返回非零'; fi
            assert_file_contains "$case_root/output" '已恢复操作前的 sing-box 服务状态'
            if [ "$mode" = managed ]; then
                assert_service_update_restored 1 0 1
                assert_eq 2 "$(grep -c '^verify$' "$case_root/events")" '恢复后必须再次验收原受管监听'
            else
                assert_service_update_restored 1 0 0
                if [ "$mode" = setup ]; then
                    assert_file_not_contains "$case_root/events" '^start$' '设置失败不应中断原实例'
                fi
            fi
        )
    done
}

test_menu_restart_interruption_restores_service() {
    require_root_permission_semantics || return "$?"
    (
        setup_service_update_case interrupted-restart
        ensure_node_runtime_commands() { :; }
        setup_service() { printf 'run -C managed\n' > "$SINGBOX_TEST_SERVICE_ROOT/$case_entry"; }
        verify_current_node_runtime() { exit 130; }
        local status=0
        ( trap cleanup_vpsbox_runtime_service_transactions EXIT; restart_service_action ) \
            > "$case_root/output" 2>&1 || status=$?
        assert_eq 130 "$status"
        assert_file_contains "$case_root/output" '已恢复操作前的 sing-box 服务状态'
        cmp -s "$case_root/original" "$SINGBOX_TEST_SERVICE_ROOT/$case_entry" || fail '中断后服务定义未恢复'
        assert_eq 2 "$(grep -c '^start$' "$case_root/events")"
    )
}

tests=(
    test_custom_service_requires_explicit_consent
    test_update_commit_failure_respects_pending_marker
    test_update_failure_does_not_replace_binary_while_still_active
    test_update_rejects_version_output_on_command_failure
    test_menu_start_failure_restores_stopped_service
    test_menu_restart_failure_restores_service_definition_and_state
    test_menu_restart_interruption_restores_service
    test_update_failure_restores_original_service_matrix
    test_update_package_rollback_restores_custom_service
    test_update_service_snapshot_recovers_on_next_start
    test_update_service_restore_failure_retains_transaction
    test_failed_rollback_package_is_stopped_before_binary_fallback
    test_update_restores_absent_service_and_vendor_definition
    test_update_service_snapshot_damage_and_legacy_are_rejected
    test_update_managed_service_restore_requires_original_process
    test_update_checks_running_node_listeners_before_commit
    test_update_rechecks_service_after_listeners
    test_update_rollback_requires_managed_listeners_on_retry
    test_update_rollback_checks_nodes_without_managed_listeners
    test_update_requires_readable_protocol_record
    test_pending_update_blocks_start_but_allows_emergency_stop
    test_update_protocol_record_versions
    test_update_snapshot_failure_prevents_installer
)
run_registered_test_suite "${BASH_SOURCE[0]}" "sing-box service update tests" "${tests[@]}"
