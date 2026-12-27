#!/usr/bin/env bash
# PortMeter / Debian 12 & 13
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
target=/usr/local/bin/portmeter
[[ -r /etc/os-release ]] || exit 1
. /etc/os-release
[[ $ID == debian && $VERSION_ID =~ ^(12|13)$ ]] || { echo '仅支持 Debian 12 / 13'; exit 1; }
if (( EUID )); then exec sudo bash "$0" "$@"; fi
if [[ ${1:-} == install ]]; then
    set -e
    [[ -f $0 ]] || { echo '请先下载脚本，再运行安装。'; exit 1; }
    for f in "$target" /etc/systemd/system/portmeter.{service,timer}; do
        if [[ -L $f || -e $f ]] && ! grep -Fxq '# PortMeter / Debian 12 & 13' "$f"; then
            echo "已有同名文件：$f"; exit 1
        fi
    done
    if ! command -v nft >/dev/null || ! command -v python3 >/dev/null || ! command -v ss >/dev/null; then
        apt-get update && apt-get install -y nftables python3 iproute2 || exit 1
    fi
    nft list tables >/dev/null
    install -d -m 700 /var/lib/portmeter
    mkdir -p /usr/local/bin
    if [[ ! $0 -ef $target ]]; then
        tmp=$(mktemp /usr/local/bin/.portmeter.XXXXXX)
        trap 'rm -f "$tmp"' EXIT
        install -m 755 "$0" "$tmp"
        mv -fT "$tmp" "$target"
    fi
    cat > /etc/systemd/system/portmeter.service <<'UNIT'
# PortMeter / Debian 12 & 13
[Unit]
Description=PortMeter accounting and monthly reset
After=local-fs.target nftables.service
Before=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/portmeter sync
[Install]
WantedBy=multi-user.target
UNIT
    cat > /etc/systemd/system/portmeter.timer <<'UNIT'
# PortMeter / Debian 12 & 13
[Unit]
Description=PortMeter minute checkpoint
[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Persistent=true
[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable portmeter.service portmeter.timer
    systemctl start portmeter.service
    systemctl restart portmeter.timer
    echo '安装完成，日后输入 portmeter 打开菜单。'
    if [[ -t 0 ]]; then exec "$target"; fi
    exit 0
fi
[[ -d /var/lib/portmeter ]] || { echo "请先运行 sudo bash $0 install"; exit 1; }
exec python3 - "$@" 3<&0 <<'PY'
import calendar, datetime as dt, fcntl, json, os, re, subprocess, sys, tempfile
from pathlib import Path
from contextlib import contextmanager

sys.stdin = os.fdopen(3)
ROOT = Path('/var/lib/portmeter')
DB = ROOT/'ports.json'
COLOR = sys.stdout.isatty() and not os.getenv('NO_COLOR')
MODES = {'1':'单向出站', '2':'双向合计', '3':'单向入站'}
def paint(s, c=36):
    return f'\033[1;{c}m{s}\033[0m' if COLOR else s

def run(*args, data=None):
    r=subprocess.run(args, input=data, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(r.stderr.strip() or '命令失败：'+args[0])
    return r.stdout

def save(rows):
    with tempfile.NamedTemporaryFile('w',dir=ROOT,delete=False) as f:
        json.dump(rows,f,ensure_ascii=False)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name,DB)

def cycle(day, today):
    def boundary(y,m):
        return dt.date(y,m,min(day,calendar.monthrange(y,m)[1]))
    first=boundary(today.year,today.month)
    prev=first.replace(day=1)-dt.timedelta(days=1)
    nxt=first.replace(day=28)+dt.timedelta(days=4)
    if today<first:
        return boundary(prev.year,prev.month),first
    return first,boundary(nxt.year,nxt.month)

def used(r):
    return (r['rx'] if r['mode']!='1' else 0)+(r['tx'] if r['mode']!='3' else 0)

def table(p):
    if not re.fullmatch('[1-9][0-9]{0,4}',p) or int(p)>65535:
        raise ValueError('端口范围为 1–65535')
    return 'pm_port_'+p

def build(p,r,exists):
    t='inet '+table(p)
    lines=['delete table '+t] if exists else []
    lines.append('add table '+t)
    left=r['cap']-used(r)
    if r['blocked']: left=0
    if r['cap'] and left>0:
        lines.append(f'add counter {t} pm_over')
        lines.append(f'add quota {t} budget {{ over {left} bytes; }}')
    for direction,hook,field,skip in [('rx','input','dport','1'),('tx','output','sport','3')]:
        lines.append(f'add counter {t} pm_{direction}')
        lines.append(f'add chain {t} pm_{hook} {{ type filter hook {hook} priority 10; policy accept; }}')
        iface='iifname' if hook=='input' else 'oifname'
        match=f'add rule {t} pm_{hook} {iface} != "lo" meta l4proto {{ tcp, udp }} th {field} {int(p)} '
        if r['cap'] and left<=0:
            lines.append(match+'drop')
            continue
        rate=r[direction+'_rate']
        if rate:
            lines.append(match+f'limit rate over {rate*125000} bytes/second drop')
        if r['cap'] and r['mode']!=skip:
            lines.append(match+'quota name "budget" counter name "pm_over" drop')
        lines.append(match+f'counter name "pm_{direction}"')
    return '\n'.join(lines)+'\n'

def apply(p,r,exists):
    text=build(p,r,exists)
    run('nft','-c','-f','-',data=text)
    run('nft','-f','-',data=text)
    r['last']=[0,0]

def sample(p,r):
    objects=json.loads(run('nft','-j','list','table','inet',table(p)))['nftables']
    counts={o['counter']['name']:o['counter']['bytes'] for o in objects if 'counter' in o}
    now=[counts['pm_rx'],counts['pm_tx']]
    for i,k in enumerate(('rx','tx')):
        old=r['last'][i]
        r[k]+=now[i]-old if now[i]>=old else now[i]
    r['last']=now
    return counts.get('pm_over',0)>0

def fresh(r):
    r.update(rx=0,tx=0,last=[0,0],blocked=False)

@contextmanager
def locked():
    with (ROOT/'lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        rows=json.loads(DB.read_text()) if DB.exists() else {}
        tables=set(run('nft','list','tables').splitlines())
        for p,r in rows.items():
            exists='table inet '+table(p) in tables
            over=sample(p,r) if exists else False
            start=str(cycle(r['day'],dt.date.today())[0])
            reset=start>r['start']
            if reset:
                fresh(r)
                r['start']=start
            stop=bool(r['cap'] and (over or used(r)>=r['cap'] or r['blocked']))
            if reset or not exists or stop!=r['blocked']:
                r['blocked']=stop
                apply(p,r,exists)
        if rows: save(rows)
        yield rows

def number(label,low,high,default=None):
    hint='' if default is None else f' [{default}]'
    value=input(label+hint+' › ').strip()
    if not value and default is not None: return default
    if not value.isascii() or not value.isdigit() or not low<=int(value)<=high:
        raise ValueError(f'请输入 {low} 到 {high} 的整数')
    return int(value)

def protect(p):
    ssh=os.getenv('SSH_CONNECTION','').split()
    if p=='22' or (ssh and p==ssh[-1]) or 'sshd' in run('ss','-H','-ltnp','sport = :'+p):
        raise ValueError('该端口用于 SSH 管理，不能添加限制。')

def configure(rows):
    p=str(number('本机服务端口',1,65535))
    protect(p)
    old=rows.get(p,{})
    label=input(f"备注 [{old.get('label','')}] › ").strip() or old.get('label','')
    if (label and not label.isprintable()) or len(label)>32: raise ValueError('备注最多 32 个可打印字符')
    print('  1  只计出站\n  2  入站 + 出站\n  3  只计入站')
    mode=str(number('计费方向',1,3,int(old.get('mode','2'))))
    print('总额与限速填 0 表示不限，1 GB = 1000 MB。')
    amount=input(f"周期总额（例 512MB、1.5GB、2TB）[{old.get('cap',0)/1e9:g}GB] › ").strip().upper()
    cap=old.get('cap',0)
    if amount:
        m=re.fullmatch(r'(\d{1,7}(?:\.\d{1,3})?)(MB|GB|TB)?',amount)
        if not m: raise ValueError('请输入有效的流量总额')
        cap=round(float(m[1])*{'MB':10**6,'GB':10**9,'TB':10**12}[m[2] or 'GB'])
        if cap>10**18: raise ValueError('总额过大')
    rx=number('入站限速 Mbps',0,1000000,old.get('rx_rate',0))
    tx=number('出站限速 Mbps',0,1000000,old.get('tx_rate',0))
    day=number('每月重置日（短月取月末）',1,31,old.get('day',1))
    print(f'{p} · {MODES[mode]} · {fmt(cap) if cap else "不限额"} · 每月 {day} 日 00:00')
    print('修改保留累计量，按新方向重算。达到总额后封锁该端口，直至重置。')
    if input('保存并生效？[y/N] ').lower()!='y': return
    with locked() as live:
        current=live.get(p,{})
        if not current and 'table inet '+table(p) in run('nft','list','tables').splitlines():
            raise ValueError('检测到同名表，未覆盖')
        protect(p)
        r=dict(current)
        if not r: fresh(r)
        r.update(mode=mode,cap=cap,day=day,rx_rate=rx,tx_rate=tx,label=label,
                 start=str(cycle(day,dt.date.today())[0]))
        r['blocked']=bool(cap and used(r)>=cap)
        apply(p,r,bool(current))
        live[p]=r
        save(live)
    print('已保存。')

def fmt(n):
    for unit in ['B','KB','MB','GB','TB','PB']:
        if n<1000 or unit=='PB': return f'{n:.2f} {unit}'
        n/=1000

def panel(rows):
    print(paint('  PORTMETER   /   端口流量管理'))
    print('  '+dt.datetime.now().strftime('%Y-%m-%d %H:%M %Z')+'  ·  '+str(len(rows))+' 个端口')
    print('  ────────────────────────────────────')
    if not rows: print('  尚无监控端口，选择 2 开始。')
    for p in sorted(rows,key=int):
        r=rows[p]
        total=used(r)
        cap=r['cap']
        state=paint('已封锁',31) if r['blocked'] else paint('监控中',32)
        print(f"  {paint(p)}  {r['label']}  {state}  {MODES[r['mode']]}")
        if cap:
            pct=min(1,total/cap)
            blocks=int(16*pct)
            print('  '+paint('━'*blocks,33 if pct>=.8 else 32)+'·'*(16-blocks)+f'  {pct:.1%}')
        print(f"  已计 {fmt(total)} / {fmt(cap) if cap else '不限额'}")
        print(f"  入站 {fmt(r['rx'])}   出站 {fmt(r['tx'])}")
        print(f"  限速 ↓入 {r['rx_rate'] or '不限'}  ↑出 {r['tx_rate'] or '不限'}  Mbps")
        print(f"  重置 {cycle(r['day'],dt.date.today())[1]} 00:00")
        print('  ────────────────────────────────────')

def remove_or_reset(delete):
    p=str(number('端口号',1,65535))
    action='移除监控与限制' if delete else '清零并解除配额封锁'
    if input(f'确认对 {p} {action}？[y/N] ').lower()!='y':return
    with locked() as rows:
        if p not in rows: raise ValueError('端口未添加')
        if delete:
            run('nft','delete','table','inet',table(p))
            del rows[p]
        else:
            fresh(rows[p])
            apply(p,rows[p],True)
        save(rows)

def menu():
    while True:
        try:
            with locked() as rows: pass
            if sys.stdout.isatty(): print('\033[2J\033[H',end='')
            panel(rows)
            print(paint('\n  端口管理'))
            print('  [1]  刷新流量面板\n  [2]  添加或修改端口\n  [3]  查看本机监听端口\n  [4]  手动重置流量\n  [5]  移除端口限制\n  [6]  查看守护状态\n  [0]  退出\n')
            choice=input('  请输入编号 › ').strip()
            if choice=='0':return
            if choice in ('','1'):continue
            if choice=='2':configure(rows)
            elif choice=='3':print(run('ss','-lntup'))
            elif choice in ('4','5'):remove_or_reset(choice=='5')
            elif choice=='6':
                print(run('systemctl','list-timers','portmeter.timer','--no-pager'))
                print(run('journalctl','-u','portmeter.service','-n','10','--no-pager'))
            else: print('无效选项。')
        except (RuntimeError,ValueError,OSError) as e:
            print(paint(str(e),31))
            if 'rows' not in locals():sys.exit(1)
        input('  按回车返回 › ')

if __name__=='__main__':
    try:
        if sys.argv[1:]==['sync']:
            with locked():pass
        elif sys.argv[1:]==['status']:
            with locked() as rows:panel(rows)
        else:menu()
    except (EOFError,KeyboardInterrupt):print()
PY
