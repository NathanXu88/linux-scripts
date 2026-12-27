#!/usr/bin/env bash
# Debian 12 / 13 主机管理
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
# Debian tools shortcut: j
SCRIPT_VERSION=1.1.0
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

install_shortcut() (
    local target=/usr/local/bin/j src=${1:-$0} tmp
    [[ $src -ef $target ]] && return 0
    if [[ -L $target || -e $target ]] && ! { [[ -f $target && ! -L $target ]] && grep -Fxq '# Debian tools shortcut: j' "$target"; }; then
        error '已有其他程序占用 /usr/local/bin/j，未覆盖。'; exit 1
    fi
    [[ -f $src ]] || { error '请下载脚本后运行以安装 j。'; exit 1; }
    mkdir -p /usr/local/bin || exit 1
    tmp=$(mktemp /usr/local/bin/.debian-tools.XXXXXX) || exit 1
    trap 'rm -f "$tmp"' EXIT
    install -m 755 -o root -g root "$src" "$tmp" && mv -fT "$tmp" "$target" || exit 1
    echo '已安装快捷命令 j。'
)

fetch_https() {
    if command -v curl >/dev/null; then
        curl -fsSL --proto '=https' --connect-timeout 10 --max-time 45 --retry 2 -H 'Cache-Control: no-cache' -o "$2" "$1"
    elif command -v wget >/dev/null; then
        wget --https-only --timeout=15 --tries=2 --no-cache -O "$2" "$1"
    else
        error '请先安装 curl 或 wget。'
    fi
}

update_script() (
    local repo=NathanXu88/linux-scripts dir sha file
    dir=$(mktemp -d) || exit 1
    file=$dir/debian-tools.sh
    trap 'rm -f "$dir/main" "$file"; rmdir "$dir"' EXIT
    echo '正在查询 GitHub 最新版本…'
    fetch_https "https://api.github.com/repos/$repo/commits/main?ts=$(date +%s)" "$dir/main" || exit 1
    sha=$(sed -nE 's/^[[:space:]]*\{?[[:space:]]*"sha"[[:space:]]*:[[:space:]]*"([0-9a-f]{40})".*/\1/p' "$dir/main" | sed -n '1p')
    [[ $sha =~ ^[0-9a-f]{40}$ ]] || { error '无法识别 GitHub 提交，保留原版。'; exit 1; }
    fetch_https "https://raw.githubusercontent.com/$repo/$sha/debian-tools.sh" "$file" || exit 1
    grep -Fxq '# Debian tools shortcut: j' "$file" && grep -Fxq 'main "$@"' "$file" && bash -n "$file" || {
        error '下载文件未通过检查，保留原版。'; exit 1
    }
    if cmp -s "$file" /usr/local/bin/j; then
        echo "已是最新版本（${sha:0:7}）。"
        exit 10
    fi
    install_shortcut "$file" || exit 1
)

# 只统计主 SSH 服务的监听端口，不把会话转发端口算进去。
ssh_listeners() {
    local pid
    pid=$(systemctl show ssh.service -p MainPID --value) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss -H -ltnp | awk -v id="pid=$pid," 'index($0,id){sub(/^.*:/,"",$4);print $4}' | sort -nu
}

apply_ports() (
    local port=$1 root=/etc/ssh tmp f config committed=0 i
    local -a files=() saved=()
    shopt -s nullglob
    for f in "$root/sshd_config" "$root"/sshd_config.d/*.conf; do
        [[ -f $f && ! -L $f ]] || { error "无法安全修改 $f"; exit 1; }
        if [[ $f == "$root/sshd_config" ]] || grep -Eiq '^[[:space:]]*(port|listenaddress)[[:space:]=]' "$f"; then
            files+=("$f")
        fi
    done
    tmp=$(mktemp -d /var/backups/debian-ssh.XXXXXX) || exit 1
    echo "SSH 原配置备份：$tmp"
    rollback_ports() {
        if (( ! committed )); then
            for f in "${saved[@]}"; do
                cp -p "$tmp$f" "$f" || echo "恢复失败：$f" >&2
            done
            sshd -t && systemctl reload ssh.service || echo '请保持当前连接并检查备份。' >&2
            echo '端口切换失败，已尝试恢复原配置。' >&2
        fi
    }
    trap rollback_ports EXIT
    trap 'exit 1' INT TERM HUP
    for f in "${files[@]}"; do
        cp -p --parents "$f" "$tmp" || exit 1
        saved+=("$f")
        # 保留监听地址和注释，仅修改明确指定的 IPv4、主机名或带括号 IPv6 端口。
        sed -Ei '/^[[:space:]]*Port[[:space:]=]/Id
            s/^([[:space:]]*ListenAddress[[:space:]=]+(\[[^]]+\]|[^:[:space:]]+)):[0-9]+([[:space:]]|$)/\1:'"$port"'\3/I' "$f" || exit 1
    done
    sed -i "1iPort $port" "$root/sshd_config" || exit 1
    sshd -t || exit 1
    config=$(sshd -T) || exit 1
    [[ $(awk '$1=="port"{print $2}' <<< "$config" | sort -nu) == "$port" ]] || { error '其他 Include 文件仍定义了旧端口。'; exit 1; }
    awk -v p="$port" '$1=="listenaddress"{sub(/^.*:/,"",$2);if($2!=p)exit 1}' <<< "$config" || exit 1
    systemctl reload ssh.service || exit 1
    for i in {1..10}; do
        sleep 0.5
        if [[ $(ssh_listeners) == "$port" ]]; then committed=1; exit 0; fi
    done
    error '实际监听端口未符合预期。'
)

change_ssh() {
    local port current
    command -v sshd >/dev/null && command -v ss >/dev/null || { error '请安装 openssh-server 和 iproute2。'; return; }
    if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        error '检测到 ssh.socket 接管端口，请先确认套接字配置。'; return
    fi
    systemctl is-active --quiet ssh.service && sshd -t || { error 'SSH 服务未运行或原配置有误。'; return; }
    current=$(ssh_listeners) || return 1
    [[ -n $current ]] || { error '未检测到主 SSH 服务的监听端口。'; return; }
    echo "当前监听端口：$(xargs <<< "$current")"
    read -r -p '只保留哪个 SSH 端口（1–65535，回车取消）：' port || return 1
    [[ -n $port ]] || return 0
    number "$port" 65535 || { error '请输入有效端口，不要加前导零。'; return; }
    if ! grep -Fxq "$port" <<< "$current" && listening "$port"; then error '端口已被占用。'; return; fi
    echo "请先在防火墙和云安全组放行 TCP $port，保持当前连接。"
    confirm "确认只保留 SSH 端口 $port 并移除其他监听端口？" || return 0
    apply_ports "$port" || return 1
    echo "SSH 当前仅监听 $port。请另开终端用 ssh -p $port 用户名@服务器地址 验证后再退出。"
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

network_status() {
    local cc queue
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || cc=未知
    queue=$(sysctl -n net.core.default_qdisc 2>/dev/null) || queue=未知
    printf '  TCP 拥塞控制  %s\n  默认队列      %s\n' "$cc" "$queue"
    if command -v tc >/dev/null; then
        tc qdisc show | awk '$1=="qdisc" && $4=="dev" && $5!="lo" && $2!="ingress" && $2!="clsact" {
            key=$5 "  " $2; if (!seen[key]++) print "  实际队列      " key
        }'
    else
        echo '  查看实际队列需要 iproute2。'
    fi
}

show_info() {
    local model freq virt a b
    model=$(awk -F ': ' '/^(model name|Hardware)[[:space:]]*:/{print $2;exit}' /proc/cpuinfo)
    freq=$(awk -F ': ' '/^cpu MHz/{printf "%.0f MHz",$2;exit}' /proc/cpuinfo)
    virt=$(systemd-detect-virt 2>/dev/null)
    printf '\n%s  系统概况%s\n' "$accent" "$reset"
    printf '  主机名称      %s\n  系统版本      %s\n  内核版本      %s\n' "$(hostname)" "$PRETTY_NAME" "$(uname -r)"
    printf '  虚拟化        %s\n  本机时间      %s\n' "${virt:-未知}" "$(date '+%F %T %Z %:z')"
    awk '{printf "  运行时间      %d 天 %d 小时 %d 分\n",$1/86400,$1/3600%24,$1/60%60}' /proc/uptime
    printf '\n%s  硬件与资源%s\n' "$accent" "$reset"
    printf '  CPU 型号      %s\n  架构与线程    %s · %s 逻辑 CPU · %s\n' "${model:-未知}" "$(uname -m)" "$(nproc)" "${freq:-频率未知}"
    read -r a < /proc/stat
    sleep 0.5
    read -r b < /proc/stat
    printf '%s\n%s\n' "$a" "$b" | awk '{for(i=2;i<=9;i++) t[NR]+=$i; idle[NR]=$5+$6} END{
        dt=t[2]-t[1]; if(dt>0) printf "  CPU 占用      %.1f%%\n",100*(1-(idle[2]-idle[1])/dt)}'
    awk '{print "  负载 1/5/15   " $1 "  " $2 "  " $3}' /proc/loadavg
    LC_ALL=C free -h | awk '/^Mem:/{print "  内存 已用/总  "$3" / "$2} /^Swap:/{print "  Swap 已用/总  "$3" / "$2}'
    df -hP / | awk 'NR==2{print "  根分区        "$3" / "$2" ("$5")"}'
    printf '\n%s  网络与连接%s\n' "$accent" "$reset"
    if command -v ip >/dev/null; then
        ip -o addr show scope global | awk '{print "  " $2 "  " $4}'
    fi
    awk '/^nameserver[[:space:]]/{print "  DNS           "$2}' /etc/resolv.conf
    if command -v ss >/dev/null; then
        printf '  TCP 已建立    %s\n  UDP 套接字    %s\n' "$(ss -Htn state established | wc -l)" "$(ss -Haun | wc -l)"
    fi
    awk 'NR>2 && $1!="lo:" {printf "  %-12s  收 %.2f GiB  发 %.2f GiB\n",$1,$2/1073741824,$10/1073741824}' /proc/net/dev
    network_status
}

enable_bbr() (
    local key_cc=net.ipv4.tcp_congestion_control key_q=net.core.default_qdisc
    local conf=/etc/sysctl.d/99-zz-debian-tools-bbr.conf old_cc old_q tmp committed=0
    old_cc=$(sysctl -n "$key_cc") && old_q=$(sysctl -n "$key_q") || { error '当前内核或容器无法访问网络参数。'; exit 1; }
    if [[ -L $conf || ( -e $conf && $(head -n1 "$conf") != "$MARK" ) ]]; then
        error "已有其他配置文件 $conf，未覆盖。"; exit 1
    fi
    echo '将把新 TCP 连接的默认拥塞控制设为 BBR，默认队列设为 FQ，并写入开机配置。'
    confirm '确认启用 BBR + FQ？' || exit 0
    if command -v modprobe >/dev/null; then
        modprobe tcp_bbr 2>/dev/null || :
        modprobe sch_fq 2>/dev/null || :
    fi
    if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -w bbr >/dev/null; then
        error '当前内核未提供 BBR，请检查 tcp_bbr 模块或宿主机限制。'; exit 1
    fi
    tmp=$(mktemp /etc/sysctl.d/.debian-tools.XXXXXX) || exit 1
    cleanup_bbr() {
        if (( ! committed )); then
            sysctl -q -w "$key_cc=$old_cc" "$key_q=$old_q" || echo '恢复失败，请检查 sysctl 权限。' >&2
        fi
        rm -f "$tmp"
    }
    trap cleanup_bbr EXIT
    trap 'exit 1' INT TERM HUP
    printf '%s\n%s = fq\n%s = bbr\n' "$MARK" "$key_q" "$key_cc" > "$tmp" || exit 1
    chmod 644 "$tmp" || exit 1
    sysctl -q -w "$key_q=fq" && sysctl -q -w "$key_cc=bbr" || exit 1
    [[ $(sysctl -n "$key_q") == fq && $(sysctl -n "$key_cc") == bbr ]] || { error '参数校验失败。'; exit 1; }
    mv -fT "$tmp" "$conf" || exit 1
    committed=1
    echo "默认参数已验证，已保存至 $conf"
    network_status
    echo '已有网卡可能仍用旧队列。可择时重启后用 j info 复查，多队列网卡请查看 mq 下的队列。'
)

bbr_menu() {
    local reply
    network_status
    printf '\n  [1]  启用 BBR + FQ\n  [0]  返回\n'
    read -r -p '  请选择 › ' reply || return 1
    case $reply in
        1) enable_bbr;;
        0|'') return 0;;
        *) error '无效选项。';;
    esac
}

main() {
    local ID='' VERSION_ID='' choice accent='' reset=''
    [[ -r /etc/os-release ]] || { error '无法识别系统。'; return; }
    . /etc/os-release
    [[ $ID == debian && $VERSION_ID =~ ^(12|13)$ ]] || { error '仅支持 Debian 12 和 13。'; return; }
    if [[ ${1:-} == info ]]; then show_info; return; fi
    (( EUID == 0 )) || { error '请使用 root 或 sudo 运行。'; return; }
    command -v flock >/dev/null || { error '请安装 util-linux。'; return; }
    exec 9>/run/debian-tools.lock || return 1
    flock -n 9 || { error '已有管理脚本在运行。'; return; }
    install_shortcut || echo "快捷命令安装失败，仍可使用本菜单。" >&2
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        accent=$'\033[1;36m'; reset=$'\033[0m'
    fi
    while :; do
        if [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]]; then printf '\033[2J\033[H'; fi
        printf '%s  Debian %s  /  主机管理  v%s%s\n' "$accent" "$VERSION_ID" "$SCRIPT_VERSION" "$reset"
        printf '  %s  ·  %s\n' "$(hostname)" "$(date '+%F %R %Z')"
        printf '  ──────────────────────────────\n'
        printf '  [1]  查看本机信息\n  [2]  更新系统软件包\n  [3]  设置北京时间（UTC+8）\n  [4]  修改 SSH 端口\n  [5]  调整虚拟内存（Swap）\n  [6]  修改 root 密码\n  [7]  BBR + FQ 网络设置\n  [8]  更新脚本\n\n  [0]  退出\n\n'
        read -r -p '  请输入编号 › ' choice || break
        case $choice in
            1|i|I|info) show_info;;
            2) update_system;;
            3) set_zone;;
            4) change_ssh;;
            5) swap_menu;;
            6) passwd root;;
            7) bbr_menu;;
            8) if update_script; then
                   exec /usr/local/bin/j 9>&-
               elif (( $? != 10 )); then
                   error '更新失败，请检查网络和 GitHub 访问权限。'
               fi;;
            0) break;;
            *) error '请输入 0 至 8。';;
        esac || echo '操作未完成，请检查上方提示。' >&2
        if [[ -t 0 ]]; then read -r -p '  按回车返回主菜单…' _ || break; fi
    done
}
if (( EUID != 0 )) && [[ ${1:-} != info && ( $0 == /usr/local/bin/j || $0 == j ) ]]; then
    exec sudo /usr/local/bin/j "$@"
fi
main "$@"
