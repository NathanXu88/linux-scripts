#!/usr/bin/env bash
# Debian 12 / 13 主机管理
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
SSH_CONF=/etc/ssh/sshd_config.d/00-debian-tools.conf
MARK='# Managed by debian-tools'
SWAP_DIR=/var/lib/debian-tools
FSTAB=/etc/fstab

error() { printf '错误：%s\n' "$*" >&2; return 1; }
confirm() {
    local reply
    read -r -p "$1 [y/N] " reply && [[ $reply == [yY] ]]
}
number() {
    [[ $1 =~ ^[1-9][0-9]{0,6}$ ]] && (( $1 <= $2 ))
}

update_system() {
    echo '刷新软件源并升级已安装的软件包。APT 会在升级前显示变更。'
    apt-get -o APT::Update::Error-Mode=any update && apt-get upgrade || return 1
    echo '系统更新完成。'
    if [[ -f /run/reboot-required ]]; then echo '请择时重启系统。'; fi
}

set_zone() {
    confirm '将系统时区改为上海时间（UTC+8）？' || return 0
    timedatectl set-timezone Asia/Shanghai || return 1
    date '+当前时间  %F %T %Z (UTC %:z)'
}

listening() {
    ss -H -ltn "sport = :$1" | grep . >/dev/null
}

# 配置修改和服务重载均成功后才保留新文件。
apply_ports() (
    local tmp port existed=0 committed=0
    tmp=$(mktemp -d /etc/ssh/.debian-tools.XXXXXX) || exit 1
    if [[ -e $SSH_CONF ]]; then
        cp -p "$SSH_CONF" "$tmp/old" || exit 1
        existed=1
    fi
    rollback_ports() {
        if (( ! committed )); then
            if (( existed )); then
                mv -f "$tmp/old" "$SSH_CONF" || { echo "请从 $tmp/old 恢复 SSH 配置" >&2; return 1; }
            else
                rm -f "$SSH_CONF"
            fi
            sshd -t && systemctl reload ssh.service || echo '请立即检查 SSH 服务，保持当前连接。' >&2
            echo '已尝试恢复原 SSH 设置。' >&2
        fi
        rm -f "$tmp/old" "$tmp/new"
        rmdir "$tmp"
    }
    trap rollback_ports EXIT
    trap 'exit 1' INT TERM HUP
    { echo "$MARK"; printf 'Port %s\n' "$@"; } > "$tmp/new" || exit 1
    mv -f "$tmp/new" "$SSH_CONF" || exit 1
    sshd -t || exit 1
    for port in "$@"; do
        sshd -T | grep -Fx "port $port" >/dev/null || { error 'SSH 未加载端口配置，请检查 Include。'; exit 1; }
    done
    systemctl reload ssh.service || exit 1
    sleep 1
    for port in "$@"; do
        ss -H -ltnp "sport = :$port" | grep -F '"sshd"' >/dev/null || { error "未检测到 sshd 监听 $port"; exit 1; }
    done
    committed=1
)

change_ssh() {
    local port current old
    local -a ports=()
    command -v sshd >/dev/null && command -v ss >/dev/null || { error '请安装 openssh-server 和 iproute2。'; return; }
    if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        error '检测到 ssh.socket 接管端口，请先确认套接字配置。'; return
    fi
    systemctl is-active --quiet ssh.service && sshd -t || { error 'SSH 服务未运行或原配置有误。'; return; }
    if [[ -L $SSH_CONF || ( -e $SSH_CONF && $(head -n1 "$SSH_CONF") != "$MARK" ) ]]; then
        error "已有非本工具管理的文件 $SSH_CONF"; return
    fi
    current=$(sshd -T | awk '$1=="port"{print $2}' | sort -nu) || return 1
    [[ -n $current ]] || { error '无法读取 SSH 端口。'; return; }
    mapfile -t ports <<< "$current"
    echo "当前配置端口：${ports[*]}"
    read -r -p '新 SSH 端口（1–65535，回车取消）：' port || return 1
    [[ -n $port ]] || return 0
    number "$port" 65535 || { error '请输入有效端口，不要加前导零。'; return; }
    for old in "${ports[@]}"; do
        if [[ $port == "$old" ]]; then
            if (( ${#ports[@]} == 1 )); then echo '端口未改变。'; return 0; fi
            echo '将移除本工具配置的其他端口。其他 SSH 文件显式指定的端口仍会保留。'
            confirm "已通过另一个终端成功登录 $port，确认仅保留此端口？" || return 0
            apply_ports "$port" || return 1
            echo '当前生效的端口配置：'
            sshd -T | grep '^port '
            return
        fi
    done
    if listening "$port"; then error '端口已被占用。'; return; fi
    echo "先在防火墙和云安全组放行 TCP $port，保持当前 SSH 会话。"
    confirm "添加 $port 并暂时保留原端口？" || return 0
    apply_ports "${ports[@]}" "$port" || return 1
    echo "已监听 $port。请另开终端用 ssh -p $port 用户名@服务器地址 验证。"
    echo "成功后再次选择 3，输入 $port，确认移除旧端口。"
}

active_swap() {
    awk -v path="$1" '$1==path {found=1} END{exit !found}' /proc/swaps
}

resize_swap() (
    local size=$1 old new stage table backup
    local done_swap=0 old_active=0
    [[ -f $FSTAB && ! -L $FSTAB && ! -L $SWAP_DIR ]] || { error '请检查 fstab 和 Swap 目录。'; exit 1; }
    install -d -m 700 "$SWAP_DIR" || exit 1
    old=$(awk -v base="$SWAP_DIR/" 'index($1,base)==1 {print $1}' "$FSTAB") || exit 1
    case "$old" in
        ""|"$SWAP_DIR/b") new=$SWAP_DIR/a ;;
        "$SWAP_DIR/a") new=$SWAP_DIR/b ;;
        *) error '发现异常 Swap 记录，请检查 /etc/fstab。'; exit 1 ;;
    esac
    if [[ -n $old ]]; then
        [[ -f $old && ! -L $old ]] && grep -Fx "$old none swap sw 0 0 $MARK" "$FSTAB" >/dev/null || { error '原 Swap 不属于本工具或文件缺失。'; exit 1; }
        if active_swap "$old"; then old_active=1; fi
    fi
    [[ ! -e $new && ! -L $new ]] || { error "已有文件 $new，已停止以免覆盖。"; exit 1; }
    local free
    free=$(df -Pm "$SWAP_DIR" | awk 'END{print $4}') || exit 1
    (( free >= size + 256 )) || { error '可用磁盘不足，需要容纳新文件并至少留出 256 MiB。'; exit 1; }
    umask 077
    stage=$(mktemp -d /etc/.debian-swap.XXXXXX) || exit 1
    table=$stage/new
    backup=$stage/original
    cleanup_swap() {
        if (( ! done_swap )); then
            if (( old_active )) && ! active_swap "$old"; then swapon "$old" || { echo "请检查 $old，备份在 $stage"; return 1; }; fi
            if [[ -f $backup && ! -e $table ]]; then
                mv -f "$backup" "$FSTAB" || return 1
                systemctl daemon-reload
            fi
            if active_swap "$new"; then swapoff "$new" || return 1; fi
            rm -f "$new"
        fi
        rm -f "$table" "$backup"
        rmdir "$stage"
    }
    trap cleanup_swap EXIT
    trap 'exit 1' INT TERM HUP
    cp -p "$FSTAB" "$table" && cp -p "$FSTAB" "$backup" || exit 1
    awk -v old="$old" 'old=="" || $1!=old' "$backup" > "$table" || exit 1
    echo "$new none swap sw 0 0 $MARK" >> "$table" || exit 1
    dd if=/dev/zero of="$new" bs=1M count="$size" status=progress conv=excl || exit 1
    chmod 600 "$new" && mkswap "$new" && swapon "$new" || exit 1
    cmp -s "$backup" "$FSTAB" || { error 'fstab 已被其他程序修改。'; exit 1; }
    mv -f "$table" "$FSTAB" && systemctl daemon-reload || exit 1
    if (( old_active )); then swapoff "$old" || exit 1; fi
    done_swap=1
    if [[ -n $old ]]; then rm -f "$old" || exit 1; fi
    echo '已设置开机启用。当前 Swap：'
    swapon --show
)

swap_menu() {
    local choice size
    free -h
    swapon --show
    printf '\n  [1]  512 MiB\n  [2]  1024 MiB\n  [3]  2048 MiB\n  [4]  自定义大小\n  [0]  返回\n'
    read -r -p '  请选择 › ' choice || return 1
    case $choice in
        1) size=512;; 2) size=1024;; 3) size=2048;;
        4) read -r -p '输入大小（MiB，正整数）：' size || return 1;;
        0|'') return 0;; *) error '无效选项。'; return;;
    esac
    number "$size" 9999999 || { error '请输入 1–9999999 的整数。'; return; }
    echo '只创建或调整本工具的 Swap 文件，其他交换分区与文件仍会计入总量。'
    confirm "设置为 $size MiB 并开机启用？" || return 0
    resize_swap "$size"
}

main() {
    local ID='' VERSION_ID='' choice accent='' reset=''
    [[ -r /etc/os-release ]] || { error '无法识别系统。'; return; }
    . /etc/os-release
    [[ $ID == debian && $VERSION_ID =~ ^(12|13)$ ]] || { error '仅支持 Debian 12 和 13。'; return; }
    (( EUID == 0 )) || { error '请用 root 或 sudo bash debian-tools.sh 运行。'; return; }
    command -v flock >/dev/null || { error '请安装 util-linux。'; return; }
    exec 9>/run/debian-tools.lock || return 1
    flock -n 9 || { error '已有管理脚本在运行。'; return; }
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        accent=$'\033[1;36m'; reset=$'\033[0m'
    fi
    while :; do
        if [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]]; then printf '\033[2J\033[H'; fi
        printf '%s  Debian %s  /  主机管理%s\n' "$accent" "$VERSION_ID" "$reset"
        printf '  %s  ·  %s\n' "$(hostname)" "$(date '+%F %R %Z')"
        printf '  ──────────────────────────────\n'
        printf '  [1]  更新系统软件包\n  [2]  设置北京时间（UTC+8）\n  [3]  修改 SSH 端口\n  [4]  调整虚拟内存（Swap）\n  [5]  修改 root 密码\n\n  [0]  退出\n\n'
        read -r -p '  请输入编号 › ' choice || break
        case $choice in
            1) update_system;;
            2) set_zone;;
            3) change_ssh;;
            4) swap_menu;;
            5) passwd root;;
            0) break;;
            *) error '请输入 0 至 5。';;
        esac || echo '操作未完成，请检查上方提示。' >&2
        if [[ -t 0 ]]; then read -r -p '  按回车返回主菜单…' _ || break; fi
    done
}
main "$@"
