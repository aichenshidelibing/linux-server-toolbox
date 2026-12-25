#!/usr/bin/env bash
# <SEC_SCRIPT_MARKER_v2.3>
# Local server administration. Sourcing this file performs no system changes.
LS_ETC_ROOT=${LS_ETC_ROOT:-/etc}
LS_SYS_ROOT=${LS_SYS_ROOT:-/sys}
LS_PROC_ROOT=${LS_PROC_ROOT:-/proc}
LS_RUN_ROOT=${LS_RUN_ROOT:-/run}
LS_STATE_ROOT=${LS_STATE_ROOT:-/var/lib/linux-server-toolbox/local-server}
LS_CLOUD_RUNTIME_CONFIG=${LS_CLOUD_RUNTIME_CONFIG:-/run/cloud-init/network-config.json}
LS_CLOUD_INSTANCE_CONFIG=${LS_CLOUD_INSTANCE_CONFIG:-/var/lib/cloud/instance/network-config.json}
LS_SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}")

ls_info() { printf '[INFO] %s\n' "$*" >&2; }
ls_error() { printf '[FAIL] %s\n' "$*" >&2; }
ls_exec() {
    local PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    local SYSTEMD_PAGER=cat SYSTEMD_COLORS=0
    local seconds=45 remaining
    export PATH SYSTEMD_PAGER SYSTEMD_COLORS
    if [ "${LS_COMMAND_DEADLINE:-0}" -gt 0 ]; then
        remaining=$((LS_COMMAND_DEADLINE-SECONDS))
        [ "$remaining" -gt 0 ] || return 124
        [ "$remaining" -ge 45 ] || seconds=$remaining
    fi
    # Network helpers must not keep transaction locks alive after this worker exits.
    timeout --kill-after=5s "${seconds}s" "$@" 7>&- 8>&- 9>&-
}

# Pure parsers/planners use JSON, never source configuration or backup data.
ls_python() {
    /usr/bin/python3 - "$LS_ETC_ROOT" "$@" <<'PY'
import sys, os, re, json, glob, ipaddress, pathlib, tempfile, stat, time
etc, action, *args = sys.argv[1:]
etc = os.path.abspath(etc)
def die(message):
    raise ValueError(message)
def load(path):
    with open(path) as f: return json.load(f)
def save(path, data):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.local-server-')
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f, ensure_ascii=False, indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
        os.chmod(tmp, 0o600); os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def safe(path):
    p = pathlib.Path(os.path.abspath(path))
    for part in [p, *p.parents]:
        if part.is_symlink(): die('拒绝符号链接配置路径: ' + str(part))
    if p.exists() and not p.is_file(): die('配置路径不是普通文件: ' + str(p))
def text(path):
    safe(path)
    if os.path.getsize(path) > 1024*1024: die('配置文件超过1MiB，停止自动编辑')
    return pathlib.Path(path).read_text()
def iface_valid(iface):
    if not re.fullmatch(r'[A-Za-z0-9_.-]{1,15}', iface) or iface == 'lo': die('无效网卡名称')
def unicast(s):
    if '%' in s: die('暂不支持带scope的地址')
    a = ipaddress.ip_address(s)
    if a.is_unspecified or a.is_multicast or a.is_loopback or a.is_reserved: die('需要有效单播IP: '+s)
    if a.version==4 and int(a)<16777216: die('不能使用0.0.0.0/8地址')
    if a.version == 6 and a.is_link_local: die('IPv6 link-local DNS需要scope，暂不支持')
    return a
def validate(op, cidr, gw, dns, mode):
    if op not in ('static','dhcp','dns') or mode not in ('keep','auto','manual'): die('无效操作或DNS模式')
    if any(c in dns for c in '\n\r\t'): die('DNS请用空格分隔')
    servers = dns.split()
    if len(servers)>6: die('最多填写6个DNS')
    for s in servers: unicast(s)
    if mode=='manual' and not servers: die('手动DNS不能为空')
    if mode!='manual' and servers: die('非手动模式不能填写DNS')
    if op=='dns' and mode!='manual': die('仅DNS操作需要手动DNS')
    if op=='static':
        if mode=='auto': die('静态IPv4不能从DHCP自动获得DNS')
        if not re.fullmatch(r'[0-9.]+/[0-9]{1,2}',cidr): die('IPv4必须带数字CIDR前缀')
        net = ipaddress.IPv4Interface(cidr)
        unicast(str(net.ip))
        if net.network.prefixlen < 31 and net.ip in (net.network.network_address,net.network.broadcast_address): die('不能使用网络或广播地址')
        if gw:
            g = unicast(gw)
            if g.version!=4 or g not in net.network or g==net.ip: die('网关必须是同子网的另一个IPv4地址')
            if net.network.prefixlen<31 and g in (net.network.network_address,net.network.broadcast_address): die('无效网关地址')
    elif cidr or gw: die('此操作不能更改IP或网关')
def yaml_documents():
    import yaml
    class Unique(yaml.SafeLoader): pass
    def mapping(loader,node,deep=False):
        result={}
        for k,v in node.value:
            key=loader.construct_object(k,deep=deep)
            if key in result: die('Netplan存在重复键，拒绝猜测合并结果')
            result[key]=loader.construct_object(v,deep=deep)
        return result
    Unique.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,mapping)
    docs=[]
    for path in sorted(glob.glob(etc+'/netplan/*.yaml')):
        original=text(path)
        if any(getattr(event,'anchor',None) for event in yaml.parse(original)):
            die('Netplan含YAML锚点或别名，停止自动编辑以免同时改动其他接口')
        data=yaml.load(original,Loader=Unique)
        if not isinstance(data,dict) or not isinstance(data.get('network'),dict): die('无效Netplan配置')
        docs.append((path,original,data))
    return docs
def netplan_target(iface):
    found=[]
    for path,original,data in yaml_documents():
        n=data['network']
        for group in ('bridges','bonds','vlans','wifis','tunnels'):
            if iface in (n.get(group) or {}): die('暂不自动修改桥接/绑定/VLAN/无线/隧道')
        for name,conf in (n.get('ethernets') or {}).items():
            if name==iface:
                if not isinstance(conf,dict): die('无效以太网配置')
                if any(k in conf for k in ('match','set-name','renderer')): die('暂不编辑match/重命名/单接口renderer配置')
                if conf.get('openvswitch') is not None or conf.get('routing-policy'): die('暂不编辑Open vSwitch或策略路由')
                if any(not isinstance(a,str) for a in conf.get('addresses',[])): die('地址含高级映射选项，停止自动编辑')
                if any(any(k in r for k in ('table','from','on-link')) for r in conf.get('routes',[])): die('路由含高级策略选项，停止自动编辑')
                found.append((path,original,data,conf))
            elif isinstance(conf,dict) and conf.get('match'):
                die('存在Netplan match规则，无法唯一判断管理范围')
        for group in ('bridges','bonds'):
            for conf in (n.get(group) or {}).values():
                if iface in conf.get('interfaces',[]): die('接口属于桥接或绑定')
    if len(found)!=1: die('Netplan目标接口必须仅定义在一个文件中')
    # Files outside /etc can override/merge configuration, so refuse that case.
    if etc=='/etc' and (glob.glob('/run/netplan/*.yaml') or glob.glob('/lib/netplan/*.yaml')): die('发现/run或/lib的Netplan配置，需人工处理合并')
    return found[0]
def if_files():
    seen=set(); result=[]
    def walk(path):
        path=os.path.abspath(path)
        if path in seen: return
        if len(seen)>64: die('interfaces包含文件过多')
        seen.add(path)
        if not os.path.exists(path): return
        original=text(path); result.append((path,original))
        for line in original.splitlines():
            words=line.split('#',1)[0].split()
            if not words or words[0] not in ('source','source-directory'): continue
            for pattern in words[1:]:
                if pattern.startswith('/etc/'): pattern=etc+pattern[4:]
                elif not os.path.isabs(pattern): pattern=os.path.join(os.path.dirname(path),pattern)
                if not os.path.abspath(pattern).startswith(etc+'/network/'): die('interfaces包含路径超出network目录')
                if words[0]=='source-directory':
                    paths=[]
                    for d in glob.glob(pattern):
                        paths.extend(p for p in glob.glob(d+'/*') if re.fullmatch(r'[A-Za-z0-9_-]+',os.path.basename(p)))
                else: paths=glob.glob(pattern)
                for p in sorted(paths): walk(p)
    walk(etc+'/network/interfaces'); return result
def if_target(iface):
    found=[]
    for path,original in if_files():
        lines=original.splitlines(keepends=True)
        for i,line in enumerate(lines):
            words=line.split('#',1)[0].split()
            if len(words)>=4 and words[:3]==['iface',iface,'inet']:
                if words[3] not in ('static','dhcp') or len(words)!=4: die('暂不支持此ifupdown方法')
                end=i+1
                while end<len(lines):
                    row=lines[end].split('#',1)[0].split()
                    if row and row[0] in ('iface','auto','allow-auto','allow-hotplug','source','source-directory','mapping'): break
                    if row and (row[0] not in ('address','netmask','gateway','dns-nameservers','dns-search','dns-domain','mtu','metric','broadcast','network') or '\\' in lines[end]): die('接口含自定义钩子或复杂选项，停止自动编辑')
                    end+=1
                found.append((path,original,lines,i,end))
    if len(found)!=1: die('ifupdown目标inet stanza必须唯一')
    return found[0]
def file_entry(path,old,new):
    return dict(path=path,original=old,content=new)
try:
    if action=='validate': validate(*args)
    elif action in ('plan-netplan','plan-ifupdown'):
        iface,op,cidr,gw,dns,mode,out,*extra=args
        iface_valid(iface); validate(op,cidr,gw,dns,mode)
        if action=='plan-netplan':
            import yaml
            path,old,data,conf=netplan_target(iface)
            if op!='dns':
                conf['dhcp4']=op=='dhcp'
                # Only IPv4 is replaced; existing static IPv6 remains.
                keep=[a for a in conf.get('addresses',[]) if isinstance(a,str) and ipaddress.ip_interface(a).version==6]
                conf['addresses']=keep+([str(ipaddress.IPv4Interface(cidr))] if op=='static' else [])
                conf.pop('gateway4',None)
                routes=[]
                for route in conf.get('routes',[]):
                    dest=route.get('to','')
                    via=route.get('via','')
                    if dest in ('default','0.0.0.0/0') and ':' not in via: continue
                    routes.append(route)
                if op=='static' and gw: routes.append({'to':'0.0.0.0/0','via':gw})
                if routes or 'routes' in conf: conf['routes']=routes
            if mode!='keep':
                ns=conf.setdefault('nameservers',{})
                ns['addresses']=dns.split() if mode=='manual' else []
                overrides=conf.setdefault('dhcp4-overrides',{})
                overrides['use-dns']=mode=='auto'
                # networkd requires matching overrides when both DHCP families run.
                if conf.get('dhcp6') is True:
                    conf.setdefault('dhcp6-overrides',{})['use-dns']=mode=='auto'
            new=yaml.safe_dump(data,sort_keys=False,allow_unicode=True)
            plan=dict(backend='netplan',interface=iface,files=[file_entry(path,old,new)])
        else:
            path,old,lines,start,end=if_target(iface)
            if mode=='manual' and (not extra or extra[0]!='ready'): die('ifupdown手动DNS需要已安装的resolvconf/resolved if-up钩子')
            remove=set()
            if op!='dns': remove.update(('address','netmask','gateway','broadcast','network'))
            if mode!='keep': remove.add('dns-nameservers')
            newlines=[lines[start] if op=='dns' else 'iface '+iface+' inet '+('static' if op=='static' else 'dhcp')+'\n']
            for line in lines[start+1:end]:
                words=line.split('#',1)[0].split()
                if not words or words[0] not in remove: newlines.append(line)
            if (op=='static' or mode=='manual') and not newlines[-1].endswith('\n'):
                newlines[-1]+='\n'
            if op=='static':
                newlines.append('    address '+str(ipaddress.IPv4Interface(cidr))+'\n')
                if gw: newlines.append('    gateway '+gw+'\n')
            if mode=='manual': newlines.append('    dns-nameservers '+' '.join(dns.split())+'\n')
            new=''.join(lines[:start]+newlines+lines[end:])
            plan=dict(backend='ifupdown',interface=iface,files=[file_entry(path,old,new)])
        plan.update(operation=op,cidr=cidr,gateway=gw,dns=dns,dns_mode=mode)
        save(out,plan)
    elif action=='owner':
        iface=args[0]; iface_valid(iface); np=False; iff=False
        for _,_,data in yaml_documents() if glob.glob(etc+'/netplan/*.yaml') else []:
            n=data['network']
            if iface in (n.get('ethernets') or {}): np=True
            if any(isinstance(c,dict) and c.get('match') for c in (n.get('ethernets') or {}).values()): die('存在Netplan match规则，管理归属不明确')
        for _,original in if_files():
            if re.search(r'^\s*iface\s+'+re.escape(iface)+r'\s+inet\s+',original,re.M): iff=True
        if np and iff: die('Netplan和ifupdown同时定义此网卡')
        print('netplan' if np else 'ifupdown' if iff else 'none')
    elif action=='plan-nm':
        iface,op,cidr,gw,dns,mode,out,uuid,before_path=args
        iface_valid(iface); validate(op,cidr,gw,dns,mode)
        before=load(before_path); after=dict(before)
        if op!='dns':
            after.update({'ipv4.method':'manual' if op=='static' else 'auto','ipv4.addresses':cidr if op=='static' else '', 'ipv4.gateway':gw if op=='static' else ''})
        if mode!='keep':
            for version in (4,6):
                after.update({'ipv%d.dns'%version:','.join(s for s in dns.split() if ipaddress.ip_address(s).version==version) if mode=='manual' else '',
                              'ipv%d.ignore-auto-dns'%version:'yes' if mode=='manual' else 'no'})
        save(out,dict(backend='networkmanager',interface=iface,files=[],nm=dict(uuid=uuid,before=before,after=after),operation=op,cidr=cidr,gateway=gw,dns=dns,dns_mode=mode))
    elif action=='nm-json':
        out=args[0]; values=args[1:]
        keys=['ipv4.method','ipv4.addresses','ipv4.gateway','ipv4.dns','ipv4.ignore-auto-dns','ipv6.dns','ipv6.ignore-auto-dns']
        if len(values)!=len(keys): die('NM快照字段不完整')
        save(out,dict(zip(keys,values)))
    elif action=='get':
        data=load(args[0])
        for key in args[1].split('.'): data=data[key]
        print(data if not isinstance(data,(dict,list)) else json.dumps(data,ensure_ascii=False))
    elif action=='nm-args':
        data=load(args[0])['nm'][args[1]]
        allowed={'ipv4.method','ipv4.addresses','ipv4.gateway','ipv4.dns','ipv4.ignore-auto-dns','ipv6.dns','ipv6.ignore-auto-dns'}
        if set(data)!=allowed: die('备份的NM字段不正确')
        for k,v in data.items():
            if '\n' in v or '\r' in v: die('无效NM字段')
            print(k); print(v)
    elif action=='snapshot':
        plan_path,txn=args; plan=load(plan_path)
        iface_valid(plan['interface'])
        if plan['backend'] not in ('netplan','ifupdown','networkmanager'): die('未知backend')
        for f in plan.get('files',[]):
            p=os.path.abspath(f['path'])
            prefix=etc+('/netplan/' if plan['backend']=='netplan' else '/network/')
            if not p.startswith(prefix): die('配置路径超出管理范围')
            old=text(p)
            if old!=f['original']: die('预览后配置已改变，请重新生成方案')
            s=os.stat(p); f.update(mode=stat.S_IMODE(s.st_mode),uid=s.st_uid,gid=s.st_gid)
        plan.update(status='pending',created=int(time.time()),unit=os.path.basename(txn))
        save(txn+'/state.json',plan)
    elif action=='write':
        state,which=args; data=load(state)
        for f in data.get('files',[]):
            path=f['path']; safe(path)
            fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path),prefix='.local-server-')
            try:
                with os.fdopen(fd,'w') as out: out.write(f[which]); out.flush(); os.fsync(out.fileno())
                os.chmod(tmp,f['mode'])
                if os.geteuid()==0: os.chown(tmp,f['uid'],f['gid'])
                os.replace(tmp,path)
            finally:
                if os.path.exists(tmp): os.unlink(tmp)
    elif action=='status':
        path,value=args; data=load(path); data['status']=value; save(path,data)
    elif action=='restore-plan':
        state,out=args; data=load(state)
        for f in data.get('files',[]):
            f['content']=f['original']; f['original']=text(f['path'])
        if data.get('nm'):
            data['nm']['after']=data['nm']['before']
        for key in ('status','created','unit'): data.pop(key,None)
        # A historical restore is validated by its manager; old IP expectations
        # describe the configuration being replaced, not the restored backup.
        data.update(operation='restore',cidr='',gateway='',dns='',dns_mode='keep')
        save(out,data)
    elif action=='preview':
        import difflib
        data=load(args[0]); print('管理器: '+data['backend']+'  网卡: '+data['interface'])
        for f in data.get('files',[]):
            print(''.join(difflib.unified_diff(f['original'].splitlines(True),f['content'].splitlines(True),fromfile=f['path']+' (当前)',tofile=f['path']+' (计划)')))
        if data.get('nm'): print(json.dumps(data['nm'],ensure_ascii=False,indent=2))
    elif action=='verify-address':
        state,addresses,routes=args; p=load(state); op=p.get('operation')
        if op not in ('static','dhcp'): sys.exit(0)
        ips=[a for link in load(addresses) for a in link.get('addr_info',[]) if a.get('family')=='inet' and a.get('scope')=='global']
        if op=='static':
            desired=ipaddress.IPv4Interface(p['cidr'])
            if not any(a.get('local')==str(desired.ip) and a.get('prefixlen')==desired.network.prefixlen for a in ips): die('新IPv4地址未在接口上生效')
            defaults=[r for r in load(routes) if r.get('dst')=='default']
            if p.get('gateway'):
                if not any(r.get('gateway')==p['gateway'] for r in defaults): die('新默认网关未生效')
            elif defaults: die('此接口仍存在IPv4默认路由')
        elif not ips: die('未获得DHCP IPv4租约')
    elif action=='verify-dns':
        state,actual=args; p=load(state); wanted={str(ipaddress.ip_address(s)) for s in p.get('dns','').split()}
        found=set()
        for word in pathlib.Path(actual).read_text().split():
            try: found.add(str(ipaddress.ip_address(word)))
            except ValueError: pass
        if not wanted.issubset(found): die('DNS运行值未包含全部所选地址，恢复原配置')
    else: die('未知内部操作')
except Exception as e:
    print('[FAIL] '+str(e),file=sys.stderr); sys.exit(1)
PY
}

ls_validate_input() { ls_python validate "$@"; }
ls_plan_netplan() { ls_python plan-netplan "$@"; }
ls_ifupdown_dns_ready() {
    local hook
    for hook in 000resolvconf resolved; do
        [ -x "$LS_ETC_ROOT/network/if-up.d/$hook" ] || continue
        if [ "$hook" = 000resolvconf ]; then command -v resolvconf >/dev/null 2>&1 && return 0
        else ls_exec systemctl is-active --quiet systemd-resolved && return 0; fi
    done
    return 1
}
ls_plan_ifupdown() {
    local ready=missing
    ls_ifupdown_dns_ready && ready=ready
    ls_python plan-ifupdown "$@" "$ready"
}
ls_nm_uuid() {
    local uuid
    uuid=$(ls_exec nmcli -g GENERAL.CON-UUID device show "$1") || return 1
    [[ "$uuid" =~ ^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$ ]] || return 1
    printf '%s\n' "$uuid"
}
ls_plan_nm() {
    local iface=$1 op=$2 cidr=$3 gateway=$4 dns=$5 mode=$6 out=$7 uuid tmp field value
    local -a values=()
    ls_validate_input "$op" "$cidr" "$gateway" "$dns" "$mode" || return 1
    uuid=$(ls_nm_uuid "$iface") || return 1
    for field in ipv4.method ipv4.addresses ipv4.gateway ipv4.dns ipv4.ignore-auto-dns ipv6.dns ipv6.ignore-auto-dns; do
        value=$(ls_exec nmcli --escape no -g "$field" connection show uuid "$uuid") || return 1
        [ "$value" != -- ] || value=''
        [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || return 1
        values+=("$value")
    done
    case "${values[0]}" in auto|manual) ;; *) ls_error '仅支持普通auto/manual IPv4连接。'; return 1;; esac
    tmp=$(mktemp) || return 1
    if ls_python nm-json "$tmp" "${values[@]}" &&
       ls_python plan-nm "$iface" "$op" "$cidr" "$gateway" "$dns" "$mode" "$out" "$uuid" "$tmp"; then rm -f -- "$tmp"; return 0; fi
    rm -f -- "$tmp"; return 1
}

ls_interface_safe() {
    local iface=$1 details
    [[ "$iface" =~ ^[a-zA-Z0-9_.-]{1,15}$ && "$iface" != lo ]] || return 1
    [ -d "$LS_SYS_ROOT/class/net/$iface" ] || return 1
    [ ! -d "$LS_SYS_ROOT/class/net/$iface/wireless" ] || return 1
    [ ! -e "$LS_SYS_ROOT/class/net/$iface/master" ] || return 1
    [ "$(cat "$LS_SYS_ROOT/class/net/$iface/type" 2>/dev/null)" = 1 ] || return 1
    details=$(ls_exec ip -d -j link show dev "$iface") || return 1
    /usr/bin/python3 -c 'import sys,json; x=json.load(sys.stdin); sys.exit(0 if len(x)==1 and not x[0].get("linkinfo",{}).get("info_kind") and not x[0].get("master") else 1)' <<< "$details"
}
ls_detect_manager() {
    local iface=$1 owner uuid nm=0 network_file='' network_status
    ls_interface_safe "$iface" || { ls_error '仅支持独立以太网卡，桥接/绑定/VLAN/无线接口需人工管理。'; return 1; }
    owner=$(ls_python owner "$iface") || return 1
    if ls_exec systemctl is-active --quiet NetworkManager 2>/dev/null; then
        uuid=$(ls_nm_uuid "$iface" 2>/dev/null) && nm=1
    fi
    if ls_exec systemctl is-active --quiet systemd-networkd 2>/dev/null; then
        network_status=$(ls_exec env LC_ALL=C networkctl status --no-pager --full "$iface" 2>/dev/null) || {
            ls_error 'networkd正在运行，但无法查询目标接口归属。'; return 1;
        }
        network_file=$(awk '/Network File:/ {sub(/^.*Network File:[[:space:]]*/,""); print; exit}' <<< "$network_status")
        case "$network_file" in ''|n/a|-)
            if ! grep -q '(unmanaged)' <<< "$network_status"; then
                ls_error 'networkd接口状态不明确，停止自动配置。'; return 1
            fi
            network_file='' ;;
        esac
        if [ -n "$network_file" ]; then
            if [ "$owner" != netplan ] || [ "$nm" = 1 ] || [[ "$network_file" != /run/systemd/network/*netplan*.network ]]; then
                ls_error '原生networkd或多个管理器正在管理此接口，停止修改。'; return 1
            fi
        fi
    fi
    case "$owner" in
        netplan)
            command -v netplan >/dev/null 2>&1 || { ls_error '缺少netplan命令。'; return 1; }
            if [ "$nm" = 1 ]; then
                local name; name=$(ls_exec nmcli -g connection.id connection show uuid "$uuid") || return 1
                [[ "$name" == netplan-* ]] || { ls_error '此接口同时存在非Netplan的活动NM连接。'; return 1; }
            fi
            printf 'netplan\n' ;;
        ifupdown)
            [ "$nm" = 0 ] || { ls_error 'ifupdown和NetworkManager同时管理此接口。'; return 1; }
            command -v ifup >/dev/null 2>&1 && command -v ifdown >/dev/null 2>&1 || return 1
            printf 'ifupdown\n' ;;
        none)
            [ "$nm" = 1 ] || { ls_error '未找到唯一支持的管理器；原生networkd/自定义网络仅提供诊断。'; return 1; }
            printf 'networkmanager\n' ;;
    esac
}

# Every existing ancestor must be root-owned and not writable by other users.
ls_path_secure() {
    local p=$1 kind=${2:-file} mode
    [[ "$p" == /* && "$p" != *$'\n'* ]] || return 1
    while [ "$p" != / ]; do
        [ ! -L "$p" ] || return 1
        if [ -e "$p" ]; then
            [ "$(stat -c %u -- "$p")" = 0 ] || return 1
            mode=$(stat -c %a -- "$p") || return 1
            (( (8#$mode & 0022) == 0 )) || return 1
        fi
        p=$(dirname -- "$p")
    done
    if [ "$kind" = file ]; then [ -f "$1" ]; else [ ! -e "$1" ] || [ -d "$1" ]; fi
}
ls_confirm() {
    local token=$1 prompt=$2 answer
    read -rp "$prompt（输入 $token 确认，其他输入取消）: " answer || return 1
    [ "$answer" = "$token" ]
}
ls_admin_ready() {
    [ "$(id -u)" = 0 ] || { ls_error '修改系统设置需要root。'; return 1; }
    [ "$LS_ETC_ROOT" = /etc ] && [ "$LS_SYS_ROOT" = /sys ] || { ls_error '写入模式只允许当前主机的/etc和/sys。'; return 1; }
    local dependency
    for dependency in timeout flock systemctl /usr/bin/python3; do
        command -v "$dependency" >/dev/null 2>&1 || { ls_error "缺少命令: $dependency"; return 1; }
    done
    ls_exec systemctl show --property=Version --value >/dev/null || { ls_error '需要运行中的systemd。'; return 1; }
    if command -v systemd-detect-virt >/dev/null 2>&1 && ls_exec systemd-detect-virt --container --quiet; then
        ls_error '容器内不更改主机设置。'; return 1
    fi
    ls_path_secure "$LS_STATE_ROOT" directory || { ls_error '状态目录权限不安全。'; return 1; }
    (umask 077; mkdir -p -- "$LS_STATE_ROOT") || return 1
}
# Call only from a subshell: release both locks on every return path.
ls_admin_lock() {
    local state status
    [ ! -L "$LS_STATE_ROOT/.admin-lock" ] && [ ! -L "$LS_STATE_ROOT/.lock" ] || return 1
    exec 7>"$LS_STATE_ROOT/.admin-lock" || return 1
    flock -n 7 || { ls_error '已有系统设置操作正在执行。'; return 1; }
    exec 8>"$LS_STATE_ROOT/.lock" || return 1
    flock -n 8 || { ls_error '网络设置正在执行，请稍后重试。'; return 1; }
    for state in "$LS_STATE_ROOT"/ls-net-*/state.json; do
        [ -f "$state" ] || continue
        ls_path_secure "$state" || return 1
        status=$(ls_python get "$state" status) || return 1
        case "$status" in
            committed|rolled-back|not-applied) ;;
            *) ls_error '请先在网络备份菜单确认或恢复未完成或状态未知的网络变更。'; return 1;;
        esac
    done
}
ls_admin_backup() (
    local label=$1 path dir parent
    shift
    [[ "$label" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || return 1
    [ "$#" -gt 0 ] || return 1
    parent="$LS_STATE_ROOT/config-backups"
    ls_path_secure "$parent" directory || return 1
    umask 077
    mkdir -p -- "$parent" || return 1
    for path in "$@"; do
        [[ "$path" == "$LS_ETC_ROOT"/* ]] || return 1
        if [ -e "$path" ] || [ -L "$path" ]; then ls_path_secure "$path" || return 1
        else ls_path_secure "$(dirname -- "$path")" directory || return 1; fi
    done
    dir=$(mktemp -d "$parent/$label-XXXXXXXX") || return 1
    if ! /usr/bin/python3 - "$dir" "$@" <<'PY'
import sys, os, json, pathlib, stat
dest, *paths = sys.argv[1:]
entries=[]
for i,path in enumerate(paths):
    entry={'path':path,'exists':os.path.exists(path)}
    if entry['exists']:
        st=os.stat(path,follow_symlinks=False)
        if not stat.S_ISREG(st.st_mode) or st.st_size>1024*1024:
            raise ValueError('备份源必须是小于1MiB的普通配置文件')
        name='file-'+str(i)
        pathlib.Path(dest+'/'+name).write_bytes(pathlib.Path(path).read_bytes())
        os.chmod(dest+'/'+name,0o600)
        entry.update(file=name,mode=stat.S_IMODE(st.st_mode),uid=st.st_uid,gid=st.st_gid)
    entries.append(entry)
with open(dest+'/metadata.json','w') as out:
    json.dump(entries,out,ensure_ascii=False,indent=2)
    out.write('\n')
os.chmod(dest+'/metadata.json',0o600)
PY
    then rm -rf -- "$dir"; return 1; fi
    printf '%s\n' "$dir"
)
ls_require_write() {
    [ "$(id -u)" = 0 ] || { ls_error '修改网络需要root。'; return 1; }
    [ "$LS_ETC_ROOT" = /etc ] && [ "$LS_SYS_ROOT" = /sys ] || { ls_error '写入模式只允许当前主机的/etc和/sys。'; return 1; }
    local dependency
    for dependency in timeout flock systemd-run systemctl ip /usr/bin/python3; do
        command -v "$dependency" >/dev/null 2>&1 || { ls_error "缺少命令: $dependency"; return 1; }
    done
    ls_exec systemctl show --property=Version --value >/dev/null || { ls_error '需要运行中的systemd以提供独立回滚。'; return 1; }
    if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet; then
        ls_error '容器内不修改共享网络。'; return 1
    fi
    if ls_cloud_init_network_owned; then
        ls_error '检测到 cloud-init 正在管理网络配置；请先确认并解除对应网络托管。'; return 1
    fi
    ls_path_secure "$LS_STATE_ROOT" directory || { ls_error '备份路径所有权/权限不安全。'; return 1; }
}
ls_valid_transaction() {
    local dir=$1
    [[ "$dir" == "$LS_STATE_ROOT"/ls-net-* && "${dir#"$LS_STATE_ROOT"/}" != */* ]] || return 1
    ls_path_secure "$dir" directory && ls_path_secure "$dir/state.json" && ls_path_secure "$dir/engine.sh" &&
        [ ! -L "$dir/lock" ] && [ -f "$dir/lock" ]
}
ls_reload_plan() {
    local state=$1 which=${2:-after} backend iface uuid
    backend=$(ls_python get "$state" backend) || return 1
    iface=$(ls_python get "$state" interface) || return 1
    case "$backend" in
        netplan) ls_exec netplan generate && ls_exec netplan apply ;;
        ifupdown)
            ls_exec ifdown --force "$iface" >&2 || true
            ls_exec ifup --force "$iface" ;;
        networkmanager)
            local -a properties=()
            local data
            uuid=$(ls_python get "$state" nm.uuid) || return 1
            data=$(ls_python nm-args "$state" "$which") || return 1
            mapfile -t properties <<< "$data"
            # Command substitution strips the final empty value; restore it.
            (( ${#properties[@]} % 2 == 0 )) || properties+=('')
            ls_exec nmcli --wait 30 connection modify uuid "$uuid" "${properties[@]}" &&
                ls_exec nmcli --wait 30 connection up uuid "$uuid" ifname "$iface" ;;
        *) return 1 ;;
    esac
}
ls_dns_ready() {
    local backend=$1 target
    [ "$backend" != ifupdown ] || { ls_ifupdown_dns_ready; return; }
    target=$(readlink -f -- "$LS_ETC_ROOT/resolv.conf" 2>/dev/null)
    case "$target" in
        /run/systemd/resolve/stub-resolv.conf|/run/systemd/resolve/resolv.conf)
            ls_exec systemctl is-active --quiet systemd-resolved && command -v resolvectl >/dev/null 2>&1; return ;;
        /run/NetworkManager/resolv.conf)
            ls_exec systemctl is-active --quiet NetworkManager; return ;;
    esac
    if [ -f "$LS_ETC_ROOT/resolv.conf" ] && grep -q '^# Generated by NetworkManager' "$LS_ETC_ROOT/resolv.conf"; then
        ls_exec systemctl is-active --quiet NetworkManager; return
    fi
    ls_error '不能确认系统解析器由所选网络管理器托管；不会覆盖resolv.conf或报告DNS已生效。'
    return 1
}
ls_nm_unchanged() {
    local state=$1 uuid iface data current i
    local -a values=()
    [ "$(ls_python get "$state" backend)" = networkmanager ] || return 0
    iface=$(ls_python get "$state" interface) || return 1
    uuid=$(ls_python get "$state" nm.uuid) || return 1
    [ "$(ls_nm_uuid "$iface")" = "$uuid" ] || { ls_error '活动NM连接已改变，请重新预览。'; return 1; }
    data=$(ls_python nm-args "$state" before) || return 1
    mapfile -t values <<< "$data"
    (( ${#values[@]} % 2 == 0 )) || values+=('')
    for ((i=0;i<${#values[@]};i+=2)); do
        current=$(ls_exec nmcli --escape no -g "${values[i]}" connection show uuid "$uuid") || return 1
        [ "$current" != -- ] || current=''
        [ "$current" = "${values[i+1]}" ] || { ls_error '预览后NM配置被其他程序修改，请重试。'; return 1; }
    done
}
ls_plan_context_ready() {
    local plan=$1 iface expected actual
    iface=$(ls_python get "$plan" interface) || return 1
    expected=$(ls_python get "$plan" backend) || return 1
    actual=$(ls_detect_manager "$iface") || return 1
    [ "$actual" = "$expected" ] || {
        ls_error '网卡管理器已改变，请重新检查当前配置。'; return 1
    }
}
ls_verify_plan() {
    local state=$1 iface backend mode op temp target result=0 attempt ready=0 verify_deadline remaining
    iface=$(ls_python get "$state" interface) || return 1
    backend=$(ls_python get "$state" backend) || return 1
    mode=$(ls_python get "$state" dns_mode) || return 1
    op=$(ls_python get "$state" operation) || return 1
    temp=$(mktemp -d) || return 1
    if [ "$op" = static ] || [ "$op" = dhcp ]; then
        # Give DHCP and slow static reconfiguration time to settle, while
        # never extending the transaction's shared command deadline.
        verify_deadline=$((SECONDS+60))
        if [ "${LS_COMMAND_DEADLINE:-0}" -gt 0 ] &&
           [ "$LS_COMMAND_DEADLINE" -lt "$verify_deadline" ]; then
            verify_deadline=$LS_COMMAND_DEADLINE
        fi
        for ((attempt=0; attempt<60; attempt++)); do
            [ "$SECONDS" -lt "$verify_deadline" ] || break
            ls_exec ip -4 -j address show dev "$iface" >"$temp/addresses" &&
                ls_exec ip -4 -j route show default dev "$iface" >"$temp/routes" || break
            if ls_python verify-address "$state" "$temp/addresses" "$temp/routes" 2>"$temp/verify-error"; then ready=1; break; fi
            remaining=$((verify_deadline-SECONDS))
            [ "$remaining" -gt 0 ] || break
            sleep 1
        done
        if [ "$ready" = 0 ]; then cat "$temp/verify-error" 2>/dev/null >&2; result=1; fi
    fi
    if [ "$mode" = manual ] && [ "$result" = 0 ]; then
        target=$(readlink -f -- "$LS_ETC_ROOT/resolv.conf" 2>/dev/null)
        case "$target" in
            /run/systemd/resolve/stub-resolv.conf|/run/systemd/resolve/resolv.conf)
                ls_exec resolvectl dns "$iface" >"$temp/dns" || result=1 ;;
            *)
                if [ "$backend" = networkmanager ] || [ "$target" = /run/NetworkManager/resolv.conf ] ||
                   grep -q '^# Generated by NetworkManager' "$LS_ETC_ROOT/resolv.conf" 2>/dev/null; then
                    ls_exec nmcli --escape no -g IP4.DNS,IP6.DNS device show "$iface" >"$temp/dns" || result=1
                else cat -- "$LS_ETC_ROOT/resolv.conf" >"$temp/dns" || result=1; fi ;;
        esac
        if [ "$result" = 0 ]; then ls_python verify-dns "$state" "$temp/dns" || result=1; fi
    fi
    rm -rf -- "$temp"
    return "$result"
}
ls_cancel_timer() { ls_exec systemctl stop "$(basename -- "$1").timer" >/dev/null 2>&1 || true; }
ls_rollback_transaction() (
    local dir=$1 status
    ls_valid_transaction "$dir" || { ls_error '备份路径或权限无效。'; return 1; }
    exec 9>>"$dir/lock" && flock -x 9 || return 1
    status=$(ls_python get "$dir/state.json" status) || return 1
    case "$status" in pending|rollback-failed) ;; *) return 0;; esac
    if ls_python write "$dir/state.json" original && ls_reload_plan "$dir/state.json" before >>"$dir/apply.log" 2>&1; then
        ls_python status "$dir/state.json" rolled-back || return 1
        ls_cancel_timer "$dir"
        ls_info "已恢复网络备份: $dir"
    else
        ls_python status "$dir/state.json" rollback-failed
        ls_error "自动恢复未完成，请通过本地控制台查看 $dir/apply.log 并重新运行恢复。"
        return 1
    fi
)
ls_keep_transaction() (
    local dir=$1
    ls_valid_transaction "$dir" || return 1
    exec 9>>"$dir/lock" && flock -x 9 || return 1
    [ "$(ls_python get "$dir/state.json" status)" = pending ] || { ls_error '此事务已回滚或已结束，不能再保留。'; return 1; }
    ls_python status "$dir/state.json" committed || return 1
    ls_cancel_timer "$dir"
    ls_info "已保留新配置，备份: $dir"
)
ls_start_transaction() (
    local plan=$1 dir pending path status LS_COMMAND_DEADLINE=0
    ls_require_write || return 1
    umask 077
    mkdir -p -- "$LS_STATE_ROOT" || return 1
    [ ! -L "$LS_STATE_ROOT/.lock" ] || return 1
    exec 8>>"$LS_STATE_ROOT/.lock" && flock -n 8 || { ls_error '已有网络操作正在执行。'; return 1; }
    for pending in "$LS_STATE_ROOT"/ls-net-*/state.json; do
        [ -f "$pending" ] || continue
        ls_path_secure "$pending" || return 1
        status=$(ls_python get "$pending" status) || { ls_error "无法读取网络事务: $pending"; return 1; }
        case "$status" in
            committed|rolled-back|not-applied) ;;
            *) ls_error "存在未结束或未知的事务: $(dirname -- "$pending")"; return 1;;
        esac
    done
    ls_plan_context_ready "$plan" || return 1
    # Refuse unsafe original files before constructing a root recovery worker.
    while IFS= read -r path; do
        [ -z "$path" ] || ls_path_secure "$path" || return 1
    done < <(/usr/bin/python3 -c 'import json,sys; [print(x["path"]) for x in json.load(open(sys.argv[1])).get("files",[])]' "$plan")
    dir=$(mktemp -d "$LS_STATE_ROOT/ls-net-XXXXXXXX") || return 1
    cp -- "$LS_SCRIPT_PATH" "$dir/engine.sh" && chmod 700 "$dir/engine.sh" || return 1
    : >"$dir/lock" || return 1
    exec 9>>"$dir/lock" && flock -x 9 || return 1
    ls_python snapshot "$plan" "$dir" || return 1
    if ! ls_nm_unchanged "$dir/state.json"; then
        ls_python status "$dir/state.json" not-applied; return 1
    fi
    if [ "$(ls_python get "$dir/state.json" dns_mode)" = manual ] &&
       ! ls_dns_ready "$(ls_python get "$dir/state.json" backend)"; then
        ls_python status "$dir/state.json" not-applied; return 1
    fi
    # This timer is owned by systemd and survives loss of this terminal/SSH.
    if ! ls_exec systemd-run --quiet --unit="$(basename -- "$dir")" --on-active=180s --timer-property=AccuracySec=1s \
        --property=Type=oneshot /bin/bash "$dir/engine.sh" --internal-rollback "$dir" ||
       ! ls_exec systemctl is-active --quiet "$(basename -- "$dir").timer"; then
        ls_python status "$dir/state.json" not-applied
        ls_cancel_timer "$dir"
        ls_error '无法启动独立回滚计时器，未更改配置。'; return 1
    fi
    # Serialize apply against a timer that fires while a slow command is running.
    [ "$(ls_python get "$dir/state.json" status)" = pending ] || { ls_error '事务已结束，停止应用。'; return 1; }
    LS_COMMAND_DEADLINE=$((SECONDS+120))
    if ! ls_python write "$dir/state.json" content || ! ls_reload_plan "$dir/state.json" after >>"$dir/apply.log" 2>&1 ||
       ! ls_verify_plan "$dir/state.json" >>"$dir/apply.log" 2>&1; then
        flock -u 9
        LS_COMMAND_DEADLINE=0
        ls_error "配置应用失败，正在恢复；日志: $dir/apply.log"
        ls_rollback_transaction "$dir" || true
        return 1
    fi
    flock -u 9
    printf '%s\n' "$dir"
)
ls_apply_plan() {
    local plan=$1 answer dir
    ls_python preview "$plan" || return 1
    ls_info '网络会暂时重载；请保留本地控制台。180秒未确认将恢复，Netplan可能重载所有接口。'
    read -rp '输入 APPLY 应用（其他输入取消）: ' answer || return 1
    [ "$answer" = APPLY ] || return 0
    dir=$(ls_start_transaction "$plan") || return 1
    ls_info "新配置已尝试应用。请从新地址测试连接。也可在新终端执行: sudo bash $dir/engine.sh --keep $dir"
    read -rt 60 -p '确认连接可用后输入 KEEP 保留（60秒内，其他输入立即恢复）: ' answer || answer=''
    printf '\n' >&2
    if [ "$answer" = KEEP ]; then ls_keep_transaction "$dir"
    elif [ "$(ls_python get "$dir/state.json" status)" = committed ]; then ls_info '已在其他终端确认保留。'
    else ls_rollback_transaction "$dir"; return 1; fi
}

ls_status() {
    printf '\n=== 本地网络状态 ===\n'
    ls_exec ip -br address
    ls_exec ip -4 route
    ls_exec ip -6 route
    printf '\nDNS（仅查看，不改写resolv.conf）:\n'
    if command -v resolvectl >/dev/null 2>&1; then ls_exec resolvectl status || true; fi
    [ ! -r "$LS_ETC_ROOT/resolv.conf" ] || cat -- "$LS_ETC_ROOT/resolv.conf"
    printf '\n网卡管理服务:\n'
    ls_exec systemctl is-active NetworkManager systemd-networkd networking 2>/dev/null || true
}
ls_diagnose() {
    local gateway domain
    ls_status
    printf '\n=== 网络分层诊断 ===\n'
    gateway=$(ls_exec ip -4 route show default | awk '/via/ {print $3;exit}')
    if [ -n "$gateway" ] && command -v ping >/dev/null 2>&1; then
        if ls_exec ping -n -c 2 -W 2 "$gateway"; then ls_info '网关ICMP正常。'; else ls_info '网关未响应ICMP；也可能是禁Ping。'; fi
    else ls_info '无IPv4默认网关或缺少ping；内网隔离服务器可无默认路由。'; fi
    read -rp '测试解析的域名（留空跳过，支持内网域名）: ' domain || domain=''
    if [ -n "$domain" ]; then
        if [[ "$domain" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$ ]]; then ls_exec getent ahosts "$domain" || ls_error '解析失败，请检查内网DNS/域名。'
        else ls_error '域名格式无效。'; fi
    fi
    printf '\n邻居/ARP状态:\n'; ls_exec ip neigh show
    printf '\n监听端口:\n'; if command -v ss >/dev/null 2>&1; then ls_exec ss -lntu; fi
}
ls_report() {
    local file
    ls_path_secure "$LS_STATE_ROOT" directory || return 1
    (umask 077; mkdir -p -- "$LS_STATE_ROOT/reports") || return 1
    ls_path_secure "$LS_STATE_ROOT/reports" directory || return 1
    file=$(mktemp "$LS_STATE_ROOT/reports/network-XXXXXXXX.txt") || return 1
    { date -Is; ls_quick_check || true; ls_health; ls_identity_time_status; ls_status;
      printf '\n失败服务:\n'; ls_failed_services;
      printf '\n邻居状态:\n'; ls_exec ip neigh; printf '\n监听端口:\n'; ls_exec ss -lntu; } >"$file" 2>&1
    chmod 600 -- "$file"; ls_info "报告已保存（含内网地址）: $file"
}
ls_select_interface() {
    local iface recommended
    ls_exec ip -br link >&2
    recommended=$(ls_exec ip -4 route show default | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
    read -rp "网卡名称（默认 ${recommended:-无}）: " iface || return 1
    iface=${iface:-$recommended}
    ls_interface_safe "$iface" || { ls_error '网卡不受支持或名称无效。'; return 1; }
    printf '%s\n' "$iface"
}
ls_configure() {
    local op=$1 iface backend cidr='' gw='' dns='' mode=manual choice plan
    ls_require_write || return 1
    iface=$(ls_select_interface) || return 1
    backend=$(ls_detect_manager "$iface") || return 1
    if [ "$op" = static ]; then
        read -rp 'IPv4/CIDR（如192.168.1.20/24）: ' cidr || return 1
        read -rp '网关（留空表示不配置此接口的IPv4默认路由）: ' gw || return 1
    fi
    if [ "$op" != dns ]; then
        read -rp 'DNS模式：1手动 2保留现有 3自动（仅DHCP） [1]: ' choice || return 1
        case "${choice:-1}" in 1) mode=manual;;2) mode=keep;;3) mode=auto;;*) return 1;;esac
    fi
    if [ "$mode" = manual ]; then read -rp 'DNS地址（支持内网DNS/IPv6，用空格分隔）: ' dns || return 1; fi
    ls_validate_input "$op" "$cidr" "$gw" "$dns" "$mode" || return 1
    plan=$(mktemp) || return 1
    local result=1
    case "$backend" in
        netplan) ls_plan_netplan "$iface" "$op" "$cidr" "$gw" "$dns" "$mode" "$plan" ;;
        ifupdown) ls_plan_ifupdown "$iface" "$op" "$cidr" "$gw" "$dns" "$mode" "$plan" ;;
        networkmanager) ls_plan_nm "$iface" "$op" "$cidr" "$gw" "$dns" "$mode" "$plan" ;;
    esac && { ls_apply_plan "$plan"; result=$?; }
    rm -f -- "$plan"
    return "$result"
}
ls_backups() {
    local state status choice plan selected i=0
    local -a dirs=()
    ls_require_write || return 1
    for state in "$LS_STATE_ROOT"/ls-net-*/state.json; do
        [ -f "$state" ] || continue
        status=$(ls_python get "$state" status) || continue
        dirs+=("$(dirname -- "$state")"); i=$((i+1))
        printf '[%s] %s (%s)\n' "$i" "${dirs[-1]}" "$status"
    done
    [ "$i" -gt 0 ] || { ls_info '暂无备份。'; return 0; }
    read -rp '选择编号（留空返回）: ' choice || return 0
    [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && ((choice<=i)) || return 0
    selected=${dirs[choice-1]}
    ls_valid_transaction "$selected" || return 1
    status=$(ls_python get "$selected/state.json" status) || return 1
    if [ "$status" = pending ] || [ "$status" = rollback-failed ]; then
        read -rp '输入 KEEP 保留待确认配置；输入 RESTORE 恢复原配置: ' choice || return 0
        case "$choice" in KEEP) ls_keep_transaction "$selected";; RESTORE) ls_rollback_transaction "$selected";; esac
        return
    fi
    plan=$(mktemp) || return 1
    if ls_python restore-plan "$selected/state.json" "$plan"; then
        # Re-read current NM values so a failed restoration restores today's profile.
        if [ "$(ls_python get "$plan" backend)" = networkmanager ]; then
            ls_error 'NM历史配置请查看备份并重新配置；不自动覆盖后来修改的连接。'
        else ls_apply_plan "$plan"; fi
    fi
    rm -f -- "$plan"
}
ls_network_rates() {
    local dev="$LS_PROC_ROOT/net/dev" uptime="$LS_PROC_ROOT/uptime" first start finish
    if [ ! -r "$dev" ] || [ ! -r "$uptime" ] || ! read -r start _ < "$uptime" || ! first=$(<"$dev"); then
        ls_error '无法读取网卡计数器或系统运行时间。'; return 1
    fi
    ls_info '正在采样网卡流量，约需 1 秒…'
    ls_exec sleep 1 || return 1
    if ! read -r finish _ < "$uptime" || [[ ! "$start" =~ ^[0-9]+([.][0-9]+)?$ || ! "$finish" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        ls_error '系统运行时间不可用。'; return 1
    fi
    # Compare by interface name, never by row number. Bridges and veth may count the same traffic.
    LC_ALL=C ls_exec awk -v start="$start" -v finish="$finish" '
        function size(bytes, u) {
            for (u=1; bytes>=1024 && u<7; u++) bytes/=1024
            return sprintf(u==1 ? "%.0f %s" : "%.2f %s", bytes, unit[u])
        }
        BEGIN {
            split("B KiB MiB GiB TiB PiB EiB", unit)
            elapsed=finish-start
            if (elapsed<=0) exit 1
            printf "\n=== 网卡流量（采样 %.2f 秒，含回环和虚拟接口）===\n", elapsed
            print "网卡                     下行          上行    累计接收    累计发送"
        }
        !sub(/:/, " ") || NF!=17 || $1 !~ /^[[:graph:]]+$/ || length($1)>15 { next }
        {
            for (i=2; i<=NF; i++) if ($i !~ /^[0-9]+$/) next
            if (FILENAME=="-") { rx[$1]=$2; tx[$1]=$10; next }
            down=up="--"; note=""
            if (!($1 in rx)) note="  新增接口，待测"
            else if ($2<rx[$1] || $10<tx[$1]) note="  计数回退，待测"
            else {
                down=size(($2-rx[$1])/elapsed) "/s"
                up=size(($10-tx[$1])/elapsed) "/s"
            }
            printf "%-15s %13s %13s %11s %11s%s\n", $1, down, up, size($2), size($10), note
            if ($4 || $5 || $12 || $13)
                printf "  累计丢包（收/发）：%s/%s  累计错误（收/发）：%s/%s\n", $5, $13, $4, $12
            delete rx[$1]; count++
        }
        END {
            for (name in rx) print name "  采样期间接口消失"
            if (!count) exit 1
        }
    ' - "$dev" <<< "$first" || { ls_error '无法计算网卡速率，请稍后重试。'; return 1; }
}

# Local server service and journal tools; commands use the shared timeout wrapper.
ls_service_unit_valid() {
    local unit=${1:-}
    [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*\.service$ ]] && (( ${#unit} <= 255 ))
}
ls_service_units() {
    local listing unit state rest
    listing=$(ls_exec systemctl list-unit-files --type=service --no-legend --no-pager) || {
        ls_error '无法读取已安装服务列表。'; return 1
    }
    while read -r unit state rest; do
        ls_service_unit_valid "$unit" || continue
        printf '%s\n' "$unit"
    done <<< "$listing"
    return 0
}
ls_service_installed() {
    local unit=$1 listing entry
    ls_service_unit_valid "$unit" || return 1
    listing=$(ls_service_units) || return 1
    while IFS= read -r entry; do [ "$entry" != "$unit" ] || return 0; done <<< "$listing"
    ls_error '服务不在当前已安装的普通服务列表中。'
    return 1
}
ls_service_select() {
    local listing unit choice i=0
    local -a units=()
    listing=$(ls_service_units) || return 1
    while IFS= read -r unit; do
        [ -n "$unit" ] || continue
        units+=("$unit"); i=$((i+1))
        printf '[%s] %s\n' "$i" "$unit" >&2
    done <<< "$listing"
    [ "$i" -gt 0 ] || { ls_info '没有可选择的普通 .service 单元。'; return 1; }
    read -rp '选择服务编号（留空返回）: ' choice || return 1
    [ -n "$choice" ] || return 1
    [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && ((choice<=i)) || { ls_error '服务编号无效。'; return 1; }
    printf '%s\n' "${units[choice-1]}"
}
ls_service_critical() {
    # These services can interrupt administration, shared storage or networking.
    case "${1,,}" in
        ssh*.service|dropbear*.service|mosh*.service|network*.service|systemd*.service|dbus*.service|polkit*.service|\
        firewall*.service|fail2ban*.service|ufw*.service|nftables*.service|iptables*.service|ip6tables*.service|netfilter*.service|\
        docker*.service|containerd*.service|podman*.service|kube*.service|libvirt*.service|pve*.service|\
        remote-fs*.service|nfs*.service|rpc*.service|iscsi*.service|open-iscsi*.service|multipath*.service|autofs*.service|smb*.service|samba*.service|winbind*.service|\
        wpa_supplicant*.service|iwd*.service|connman*.service|dhcpcd*.service|dhclient*.service|wicked*.service|\
        openvpn*.service|wg-quick*.service|tailscale*.service|zerotier*.service|warp-svc.service|\
        display-manager.service|gdm*.service|lightdm*.service|sddm*.service|user*.service|\
        getty*.service|console*.service|serial-getty*.service|emergency.service|rescue.service|reboot.service|poweroff.service|halt.service|shutdown.service|kexec.service) return 0;;
    esac
    return 1
}
ls_service_write_target() {
    local unit=$1 canonical load
    ls_service_installed "$unit" || return 1
    canonical=$(ls_exec systemctl show --property=Id --value -- "$unit") || return 1
    ls_service_unit_valid "$canonical" || { ls_error '服务标识不是普通 .service 单元。'; return 1; }
    if ls_service_critical "$unit" || ls_service_critical "$canonical"; then
        ls_error '连接、存储或系统关键服务仅允许查看，请使用对应的专用管理入口。'; return 1
    fi
    load=$(ls_exec systemctl show --property=LoadState --value -- "$canonical") || return 1
    [ "$load" = loaded ] || { ls_error '服务未正常加载或已被屏蔽，停止操作。'; return 1; }
    printf '%s\n' "$canonical"
}
ls_service_status() {
    ls_service_installed "$1" || return 1
    ls_exec systemctl status --no-pager --full -- "$1"
}
ls_service_logs() {
    ls_service_installed "$1" || return 1
    ls_exec journalctl --unit="$1" --lines=100 --no-pager --output=short-iso
}
ls_service_restart() (
    local unit=$1 canonical current
    ls_admin_ready || return 1
    ls_admin_lock || return 1
    canonical=$(ls_service_write_target "$unit") || return 1
    ls_confirm RESTART "将重启 $canonical，相关应用会短暂中断。" || { ls_info '已取消重启。'; return 0; }
    current=$(ls_service_write_target "$unit") || return 1
    [ "$current" = "$canonical" ] || { ls_error '确认期间服务标识改变，停止重启。'; return 1; }
    if ls_exec systemctl restart -- "$canonical" && ls_exec systemctl is-active --quiet -- "$canonical"; then
        ls_info "服务正在运行: $canonical"
    else
        ls_error "重启失败或服务未保持运行: $canonical；以下为最近日志。"
        ls_service_logs "$canonical" || true
        return 1
    fi
)
ls_service_enable() (
    local unit=$1 canonical current state
    ls_admin_ready || return 1
    ls_admin_lock || return 1
    canonical=$(ls_service_write_target "$unit") || return 1
    state=$(ls_exec systemctl show --property=UnitFileState --value -- "$canonical") || return 1
    case "$state" in
        enabled) ls_info "已经配置开机自启: $canonical"; return 0;;
        disabled|enabled-runtime|linked|linked-runtime) ;;
        *) ls_error '此服务没有可直接启用的持久安装状态，请使用其专用管理入口。'; return 1;;
    esac
    ls_confirm ENABLE "将为 $canonical 设置开机自启（不立即启动）。" || { ls_info '已取消开机自启设置。'; return 0; }
    current=$(ls_service_write_target "$unit") || return 1
    [ "$current" = "$canonical" ] || { ls_error '确认期间服务标识改变，停止设置。'; return 1; }
    if ls_exec systemctl enable -- "$canonical"; then
        state=$(ls_exec systemctl is-enabled -- "$canonical") || state=''
        if [ "$state" = enabled ]; then ls_info "已设置开机自启: $canonical"; return 0; fi
    fi
    ls_error "开机自启设置失败，未确认持久启用状态: $canonical"
    return 1
)
ls_service_actions() {
    local unit=$1 choice
    ls_service_installed "$unit" || return 1
    while true; do
        printf '\n=== 服务: %s ===\n' "$unit"
        echo ' [1] 查看状态'
        echo ' [2] 查看最近100行日志'
        echo ' [3] 重启服务（需确认）'
        echo ' [4] 设置开机自启（需确认）'
        echo ' [q] 返回'
        read -rp '请选择: ' choice || return 0
        case "$choice" in
            1) ls_service_status "$unit" || true;;
            2) ls_service_logs "$unit" || ls_error '无法读取服务日志。';;
            3) ls_service_restart "$unit" || true;;
            4) ls_service_enable "$unit" || true;;
            q|Q) return 0;;
            *) ls_error '无效选择。';;
        esac
    done
}
ls_failed_services() {
    ls_exec systemctl --failed --type=service --no-legend --no-pager --plain || { ls_error '无法读取失败服务。'; return 1; }
}
ls_services_menu() {
    local choice unit
    while true; do
        printf '\n=== 本地服务管理 ===\n'
        echo ' [1] 查看失败服务'
        echo ' [2] 从已安装服务中选择：状态 / 日志 / 重启 / 开机自启'
        echo ' [q] 返回'
        read -rp '请选择: ' choice || return 0
        case "$choice" in
            1) ls_failed_services || true;;
            2) if unit=$(ls_service_select); then ls_service_actions "$unit" || true; fi;;
            q|Q) return 0;;
            *) ls_error '无效选择。';;
        esac
    done
}
ls_logs_menu() {
    local choice
    while true; do
        printf '\n=== 系统日志诊断 ===\n'
        echo ' [1] 本次启动的警告与错误（最近150行）'
        echo ' [2] 上次启动日志（最近150行）'
        echo ' [3] 日志磁盘占用'
        echo ' [q] 返回'
        read -rp '请选择: ' choice || return 0
        case "$choice" in
            1) ls_exec journalctl --boot=0 --priority=warning --lines=150 --no-pager --output=short-iso || ls_error '无法读取当前启动日志。';;
            2) ls_exec journalctl --boot=-1 --lines=150 --no-pager --output=short-iso || ls_error '上次启动日志不可用；系统可能未保存持久日志。';;
            3) ls_exec journalctl --disk-usage --no-pager || ls_error '无法读取日志占用。';;
            q|Q) return 0;;
            *) ls_error '无效选择。';;
        esac
    done
}

# Tally findings in the caller's scope so that the menu and --check share one verdict.
ls_check_line() {
    case "$1" in
        关注) alerts=$((alerts+1));;
        未查) missing=$((missing+1));;
    esac
    printf '[%s] %s\n' "$1" "$2"
}
ls_check_resources() {
    local key value unit rest cores=0 load='' total='' avail='' detail permille
    if [ -r "$LS_PROC_ROOT/stat" ]; then
        while read -r key rest; do
            [[ "$key" =~ ^cpu[0-9]+$ ]] && cores=$((cores+1))
        done <"$LS_PROC_ROOT/stat"
    fi
    if [ -r "$LS_PROC_ROOT/loadavg" ]; then read -r _ load rest <"$LS_PROC_ROOT/loadavg" || load=''; fi
    if ((cores==0)) || [[ ! "$load" =~ ^[0-9]{1,9}([.][0-9]{1,4})?$ ]]; then
        ls_check_line 未查 '无法读取 5 分钟负载或在线 CPU 数。'
    else
        detail="5 分钟负载 $load / $cores 个逻辑 CPU"
        if ((10#${load%%.*} >= cores)); then
            ls_check_line 关注 "$detail → [15] 查看进程，同时留意磁盘 I/O 等待。"
        else ls_check_line 正常 "$detail"; fi
    fi
    if [ -r "$LS_PROC_ROOT/meminfo" ]; then
        while read -r key value unit rest; do
            [[ "$value" =~ ^[0-9]{1,15}$ && "$unit" == kB ]] || continue
            case "$key" in
                MemTotal:) total=$((10#$value));;
                MemAvailable:) avail=$((10#$value));;
            esac
        done <"$LS_PROC_ROOT/meminfo"
    fi
    if [[ -z "$total" || -z "$avail" ]] || ((total==0 || avail>total)); then
        ls_check_line 未查 '无法确认可用内存。'
    else
        permille=$((avail*1000/total))
        detail="可用内存 $((avail/1024)) / $((total/1024)) MiB（$((permille/10)).$((permille%10))%）"
        if ((avail*10 <= total)); then ls_check_line 关注 "$detail → [15] 查看常驻内存排行。"
        else ls_check_line 正常 "$detail"; fi
    fi
}
ls_check_filesystems() {
    local listing used inode target detail incomplete=0 seen=0
    listing=$(ls_exec df -l -x squashfs -x iso9660 -x tmpfs -x devtmpfs --output=pcent,ipcent,target 2>/dev/null) || incomplete=1
    while read -r used inode target; do
        [ "$used" != 'Use%' ] || continue
        if [[ ! "$used" =~ ^[0-9]{1,5}%$ || ! "$inode" =~ ^([0-9]{1,5}%|-)$ || "$target" != /* ]]; then
            incomplete=1; continue
        fi
        seen=1
        target=${target//[[:cntrl:]]/?}
        detail="$target  空间 $used  inode ${inode/-/不提供}"
        if [ "$inode" != - ] && ((10#${inode%\%} >= 90)); then
            ls_check_line 关注 "$detail → [17] 按 i 查看 inode 排行。"
        elif ((10#${used%\%} >= 90)); then
            ls_check_line 关注 "$detail → [17] 查看目录占用。"
        else ls_check_line 正常 "$detail"; fi
    done <<< "$listing"
    if ((incomplete || !seen)); then ls_check_line 未查 '本地文件系统数据不完整，请用 [8] 核对。'; fi
}
ls_quick_check() {
    local -x LC_ALL=C
    local LS_COMMAND_DEADLINE=$((SECONDS+10)) alerts=0 missing=0 services unit rest names='' count=0
    printf '\n=== 本机一键巡检 ===\n'
    ls_check_resources
    ls_check_filesystems
    if services=$(ls_failed_services 2>/dev/null); then
        while read -r unit rest; do
            [ -n "$unit" ] || continue
            count=$((count+1))
            if ((count<=3)); then names+=" ${unit//[[:cntrl:]]/?}"; fi
        done <<< "$services"
        if ((count)); then ls_check_line 关注 "$count 个失败服务：$names → [11] 查看详情。"
        else ls_check_line 正常 '没有失败的 systemd 服务。'; fi
    else ls_check_line 未查 '无法读取 systemd 服务状态。'; fi
    if [ -f "$LS_RUN_ROOT/reboot-required" ]; then
        ls_check_line 关注 '系统标记了需要重启，请安排维护时间。'
    fi
    printf '巡检完成：%d 项需关注，%d 项未查。\n' "$alerts" "$missing"
    ((missing==0)) || return 2
    ((alerts==0)) || return 1
    return 0
}

# Read-only local hardware/resource inspection; all external commands use ls_exec.
ls_health_available() { command -v "$1" >/dev/null 2>&1; }
ls_health_command() {
    local label=$1
    shift
    if ! ls_health_available "$1"; then
        ls_info "缺少 $1，跳过${label}。"; return 1
    fi
    if ls_exec "$@"; then return 0; fi
    ls_info "${label}读取失败，可能受权限、容器或设备支持限制。"
    return 1
}
ls_thermal() {
    local zone sensor raw digits value sign found=0
    printf '\n温度传感器（系统 thermal zone，可能不只 CPU）:\n'
    for zone in "$LS_SYS_ROOT"/class/thermal/thermal_zone*; do
        [ -r "$zone/temp" ] || continue
        raw=''; IFS= read -r raw <"$zone/temp" || [ -n "$raw" ] || continue
        [[ "$raw" =~ ^-?[0-9]{1,6}$ ]] || continue
        digits=${raw#-}; value=$((10#$digits)); sign=''
        if [[ "$raw" = -* ]]; then
            [ "$value" -le 100000 ] || continue
            sign='-'
        else [ "$value" -le 250000 ] || continue; fi
        sensor=''
        if [ -r "$zone/type" ]; then IFS= read -r sensor <"$zone/type" || true; fi
        [[ "$sensor" =~ ^[A-Za-z0-9_.:+-]{1,80}$ ]] || sensor=${zone##*/}
        printf '  %s: %s%d.%d °C\n' "$sensor" "$sign" "$((value/1000))" "$((value%1000/100))"
        found=1
    done
    [ "$found" = 1 ] || ls_info '未发现可读温度传感器；虚拟机或部分硬件可能不提供。'
    return 0
}
ls_local_capacity() {
    printf '\n本地文件系统容量:\n'
    ls_health_command '文件系统容量' df -hT -l || true
    printf '\n本地文件系统 inode 使用量:\n'
    ls_health_command 'inode 使用量' df -i -l || true
}
ls_block_overview() {
    printf '\n磁盘、分区和挂载点:\n'
    ls_health_available lsblk || { ls_info '缺少 lsblk，跳过块设备信息。'; return 0; }
    # MOUNTPOINT is retained as a fallback for older util-linux releases.
    ls_exec lsblk --output NAME,TYPE,SIZE,FSTYPE,MOUNTPOINTS ||
        ls_health_command '块设备信息' lsblk --output NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT || true
}
ls_health() {
    local proc_root=${LS_PROC_ROOT:-/proc} key value model='' cores=0 load1 load5 load15 rest
    printf '\n=== 系统资源与温度 ===\n'
    ls_health_command '系统内核' uname -srmo || true
    ls_health_command '运行时间和负载' uptime || true
    if [ -r "$proc_root/cpuinfo" ]; then
        while IFS=: read -r key value; do
            key=${key//[[:space:]]/}
            [ "$key" != processor ] || cores=$((cores+1))
            if [ -z "$model" ] && { [ "$key" = modelname ] || [ "$key" = Hardware ]; }; then
                model=${value#"${value%%[![:space:]]*}"}
            fi
        done <"$proc_root/cpuinfo"
    fi
    [ -z "$model" ] || printf 'CPU: %s\n' "$model"
    if [ "$cores" -gt 0 ]; then printf '逻辑 CPU 数: %s\n' "$cores"
    else ls_health_command '在线 CPU 数' getconf _NPROCESSORS_ONLN || true; fi
    if [ -r "$proc_root/loadavg" ]; then
        read -r load1 load5 load15 rest <"$proc_root/loadavg" || true
        printf '1 / 5 / 15 分钟平均负载: %s / %s / %s\n' "${load1:-未知}" "${load5:-未知}" "${load15:-未知}"
    fi
    printf '\n内存和 Swap:\n'
    ls_health_command '内存信息' free -h || true
    ls_local_capacity
    ls_block_overview
    ls_thermal
}
ls_disk_node_valid() {
    [[ "$1" =~ ^/dev/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ -b "$1" ] && [ ! -L "$1" ]
}
ls_smart_status() {
    local device=$1 code=0
    ls_exec smartctl -H -A -- "$device" || code=$?
    # smartctl returns a bit mask; a health warning is not a command-line failure.
    case "$code" in 124|137|143)
        ls_error "SMART 读取未完成（退出码 $code）；请结合上面的输出检查。"; return 1;;
    esac
    if ((code & 7)); then
        ls_error "SMART 读取失败或设备不支持（状态码 $code）；可能需要 root、直通权限或专用控制器参数。"; return 1
    fi
    if ((code & 24)); then
        ls_error "SMART 报告健康或当前属性告警（状态码 $code），请检查上面的设备报告并备份数据。"; return 1
    fi
    if ((code & 224)); then
        ls_info "SMART 存在历史属性或错误/自检记录告警（状态码 $code），请查看设备报告。"
    else ls_info '已完成 SMART 健康与属性读取；单次检查不能排除所有硬件故障。'; fi
    return 0
}
ls_storage() {
    local listing device type extra choice selected found=0
    local -a disks=()
    printf '\n=== 磁盘与挂载检查 ===\n'
    ls_block_overview
    printf '\n已挂载的实际文件系统:\n'
    ls_health_command '挂载信息' findmnt --real --output SOURCE,TARGET,FSTYPE,OPTIONS || true
    ls_local_capacity
    if ! ls_health_available smartctl; then
        ls_info '未安装 smartctl，跳过 SMART 健康检查；安装 smartmontools 后可使用本项。'; return 0
    fi
    ls_health_available lsblk || { ls_info '缺少 lsblk，无法确认可读设备。'; return 0; }
    listing=$(ls_exec lsblk -dn -o PATH,TYPE) || { ls_error '无法枚举磁盘，取消 SMART 读取。'; return 1; }
    while read -r device type extra; do
        [ "$type" = disk ] && [ -z "$extra" ] || continue
        ls_disk_node_valid "$device" || continue
        disks+=("$device")
    done <<<"$listing"
    [ "${#disks[@]}" -gt 0 ] || { ls_info '未发现可读取的独立磁盘设备；虚拟机或 RAID 可能不提供直接 SMART。'; return 0; }
    printf '\n读取 SMART 健康与属性（不启动自检）:\n'
    for device in "${!disks[@]}"; do printf ' [%s] %s\n' "$((device+1))" "${disks[device]}"; done
    read -rp '选择磁盘编号（留空返回，读取可能唤醒休眠磁盘）: ' choice || return 0
    [ -n "$choice" ] || return 0
    [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && ((choice<=${#disks[@]})) || { ls_error '无效磁盘编号。'; return 1; }
    selected=${disks[choice-1]}
    # Re-read after user input to reject disappeared or reclassified devices.
    listing=$(ls_exec lsblk -dn -o PATH,TYPE) || return 1
    while read -r device type extra; do
        if [ "$device" = "$selected" ] && [ "$type" = disk ] && [ -z "$extra" ]; then found=1; break; fi
    done <<<"$listing"
    [ "$found" = 1 ] && ls_disk_node_valid "$selected" || { ls_error '磁盘设备已变化，请重新检查。'; return 1; }
    ls_smart_status "$selected"
}

ls_process_top() {
    ls_health_available /usr/bin/python3 || { ls_info '未安装 python3，跳过进程排行。'; return 0; }
    ls_info '正在采样可见进程，约需 1 秒…'
    if ! ls_exec /usr/bin/python3 -I -S - "$LS_PROC_ROOT" <<'PY'
import os, sys, time
from pathlib import Path

root = Path(sys.argv[1])
hz = os.sysconf('SC_CLK_TCK')
page_mib = os.sysconf('SC_PAGE_SIZE') / 1048576

def snapshot():
    rows = {}
    for entry in root.iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            # comm may contain spaces, closing parentheses and even newlines.
            raw = (entry / 'stat').read_bytes()
            when = time.monotonic()
            prefix, rest = raw.split(b' (', 1)
            comm, tail = rest.rsplit(b') ', 1)
            fields = tail.split()  # starts at field 3; read fields 14, 15, 22, 24
            pid = int(prefix)
            user, system, start, rss = (int(fields[i]) for i in (11, 12, 19, 21))
            if str(pid) != entry.name or pid == os.getpid() or min(user, system, start, rss) < 0:
                continue
            name = ''.join(c if c.isprintable() else '?' for c in comm.decode('utf-8', 'replace'))
            rows[pid, start] = (when, user + system, rss, name[:32] or '?')
        except (OSError, ValueError, IndexError):
            continue  # exited, inaccessible or incomplete
    return rows

def show(title, unit, rows, empty):
    print(f'\n=== {title} ===')
    if not rows:
        print(empty)
        return
    print(f'{"PID":>8}  {unit:>10}  进程名')
    for value, pid, name in sorted(rows, key=lambda r: (-r[0], r[1]))[:5]:
        print(f'{pid:8d}  {value:10.1f}  {name}')

try:
    before = snapshot()
    time.sleep(1)
    after = snapshot()
except OSError:
    sys.exit('无法读取进程目录。')
if not after:
    sys.exit('没有可读取的进程统计。')

cpu, memory = [], []
for (pid, start), (when, ticks, rss, name) in after.items():
    if rss:
        memory.append((rss * page_mib, pid, name))
    prev = before.get((pid, start))  # PID reuse must not produce a CPU spike.
    if prev and when > prev[0] and ticks > prev[1]:
        cpu.append((100 * (ticks - prev[1]) / hz / (when - prev[0]), pid, name))
show('CPU 占用前 5（单个逻辑核满载为 100%，多线程可超过 100%）', 'CPU %', cpu, '采样期间未检测到可比较的 CPU 增量。')
show('常驻内存前 5（共享页可能重复计入）', 'RSS MiB', memory, '未检测到常驻内存。')
PY
    then
        ls_error '进程采样失败，请检查 /proc 挂载及读取权限。'
        return 1
    fi
}

# Host identity and clock helpers; all system changes pass through ls_exec.
ls_identity_python() {
    /usr/bin/python3 - "$LS_ETC_ROOT" "$@" <<'PY'
import sys, os, re, json, pathlib, stat, tempfile, difflib
etc, action, *args = sys.argv[1:]
etc = os.path.abspath(etc)
def die(message): raise ValueError(message)
def canonical(name):
    name=name.lower()
    labels=name.split('.')
    if len(name)>64 or not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',p) for p in labels):
        die('主机名须为1至64个字母/数字/连字符或合法点分名称；每段不能以连字符开头或结尾')
    if name in ('localhost','localhost.localdomain') or not any(c.isalpha() for c in name):
        die('请使用包含字母的专用主机名，不能使用localhost或IP地址')
    return name
def safe(path):
    p=pathlib.Path(path)
    for parent in (p,*p.parents):
        if parent.is_symlink(): die('配置路径包含符号链接: '+str(parent))
    if p.exists() and not p.is_file(): die('配置路径不是普通文件: '+str(p))
def read(path):
    safe(path)
    if not os.path.exists(path): return ''
    if os.path.getsize(path)>1024*1024: die('配置文件超过1MiB，停止编辑')
    return pathlib.Path(path).read_text()
def record(path,content):
    original=read(path); exists=os.path.exists(path)
    info=os.stat(path) if exists else None
    return dict(path=path,original=original,content=content,exists=exists,
                mode=stat.S_IMODE(info.st_mode) if info else 0o644,
                uid=info.st_uid if info else os.geteuid(),gid=info.st_gid if info else os.getegid())
def write(path,data):
    fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path),prefix='.local-server-host-')
    try:
        with os.fdopen(fd,'w') as out:
            json.dump(data,out,ensure_ascii=False,indent=2); out.write('\n')
            out.flush(); os.fsync(out.fileno())
        os.chmod(tmp,0o600); os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
try:
    if action=='validate': print(canonical(args[0]))
    elif action=='plan':
        out,name,old_static,old_transient=args
        name=canonical(name)
        old_file=read(etc+'/hostname').strip()
        old_names={n.casefold() for n in (old_static,old_transient,old_file) if n and n.casefold() not in ('localhost','localhost.localdomain')}
        original=read(etc+'/hosts'); rows=[]; changed=False; local_rows=0
        for row in original.splitlines(keepends=True):
            body=row.split('#',1)[0]; fields=body.split()
            names={item.casefold() for item in fields[1:]}
            if len(fields)>1 and name in names and fields[0]!='127.0.1.1':
                die('新主机名已被hosts中的其他地址使用，请先处理该记录')
            if fields and fields[0]=='127.0.1.1':
                local_rows+=1
                if local_rows>1: die('hosts包含多个127.0.1.1记录，请先合并后再修改主机名')
                if not old_names.intersection(names) and name not in names:
                    die('现有127.0.1.1记录与当前主机名不同，请先确认并处理该记录')
                new_names=[]
                for item in fields[1:]:
                    candidate=name if item.casefold() in old_names or item.casefold()==name else item
                    if candidate!=name or name not in new_names: new_names.append(candidate)
                if new_names!=fields[1:]:
                    newline=row[len(row.rstrip('\r\n')):]
                    lead=re.match(r'^[ \t]*',body).group()
                    comment=' #'+row.split('#',1)[1].rstrip('\r\n') if '#' in row else ''
                    row=lead+'127.0.1.1\t'+' '.join(new_names)+comment+newline
                changed=True
            rows.append(row)
        content=''.join(rows)
        if not changed and not any((line.split('#',1)[0].split()[:2]==['127.0.1.1',name]) for line in original.splitlines()):
            content+=('' if not content or content.endswith('\n') else '\n')+'127.0.1.1\t'+name+'\n'
        write(out,dict(name=name,static_before=old_static,transient_before=old_transient,
                       files=[record(etc+'/hostname',name+'\n'),record(etc+'/hosts',content)]))
    elif action=='preview':
        data=json.load(open(args[0])); print('新主机名: '+data['name'])
        for item in data['files']:
            print(''.join(difflib.unified_diff(item['original'].splitlines(True),item['content'].splitlines(True),
                                              fromfile=item['path']+' (当前)',tofile=item['path']+' (计划)')))
    elif action in ('check','apply','restore'):
        data=json.load(open(args[0]))
        for item in data['files']:
            if item['path'] not in (etc+'/hostname',etc+'/hosts'): die('主机名备份路径不正确')
            safe(item['path'])
        if action=='check':
            for item in data['files']:
                if os.path.exists(item['path'])!=item['exists'] or read(item['path'])!=item['original']:
                    die('预览后配置已被其他程序修改，请重新操作')
                if item['exists']:
                    info=os.stat(item['path'])
                    if (stat.S_IMODE(info.st_mode),info.st_uid,info.st_gid)!=(item['mode'],item['uid'],item['gid']):
                        die('预览后配置所有权或权限已改变')
        else:
            for item in data['files']:
                path=item['path']
                if action=='restore' and not item['exists']:
                    if os.path.exists(path): os.unlink(path)
                    continue
                fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path),prefix='.local-server-host-')
                try:
                    with os.fdopen(fd,'w') as out:
                        out.write(item['original' if action=='restore' else 'content']); out.flush(); os.fsync(out.fileno())
                    os.chmod(tmp,item['mode'])
                    if os.geteuid()==0: os.chown(tmp,item['uid'],item['gid'])
                    os.replace(tmp,path)
                finally:
                    if os.path.exists(tmp): os.unlink(tmp)
    else: die('未知主机名内部操作')
except Exception as error:
    print('[FAIL] '+str(error),file=sys.stderr); sys.exit(1)
PY
}
ls_identity_paths_safe() {
    local path
    for path in "$LS_ETC_ROOT/hostname" "$LS_ETC_ROOT/hosts"; do
        if [ -e "$path" ] || [ -L "$path" ]; then ls_path_secure "$path" || return 1
        else ls_path_secure "$(dirname -- "$path")" directory || return 1; fi
    done
}
ls_cloud_init_service_manages() {
    local unit
    for unit in cloud-init-local.service cloud-init.service cloud-config.service cloud-final.service; do
        ls_exec systemctl is-active --quiet "$unit" >/dev/null 2>&1 && return 0
        ls_exec systemctl is-enabled --quiet "$unit" >/dev/null 2>&1 && return 0
    done
    return 1
}
ls_cloud_init_config_value() {
    local key=$1 root="${LS_CLOUD_CONFIG_ROOT:-$LS_ETC_ROOT/cloud}"
    case "$key" in preserve_hostname|manage_resolv_conf) ;; *) return 2 ;; esac
    /usr/bin/python3 - "$root" "$key" <<'PY'
import glob, os, sys
root, key = sys.argv[1:]
try:
    import yaml
except Exception:
    print('unknown')
    raise SystemExit(0)
if os.path.islink(root) or (os.path.lexists(root) and not os.path.isdir(root)):
    print('unknown')
    raise SystemExit(0)
files = []
base = os.path.join(root, 'cloud.cfg')
if os.path.lexists(base): files.append(base)
dropin_dir = os.path.join(root, 'cloud.cfg.d')
if os.path.islink(dropin_dir) or (os.path.lexists(dropin_dir) and not os.path.isdir(dropin_dir)):
    print('unknown')
    raise SystemExit(0)
files.extend(sorted(glob.glob(os.path.join(dropin_dir, '*.cfg'))))
value = 'unset'
class UniqueLoader(yaml.SafeLoader): pass
def mapping(loader, node, deep=False):
    result = {}
    for k, v in node.value:
        key_obj = loader.construct_object(k, deep=deep)
        if key_obj in result: raise ValueError('duplicate YAML key')
        result[key_obj] = loader.construct_object(v, deep=deep)
    return result
UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
for path in files:
    try:
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) > 1024*1024:
            raise ValueError('unsafe cloud-init config')
        with open(path, encoding='utf-8') as stream: data = yaml.load(stream, Loader=UniqueLoader)
        if data is None: continue
        if not isinstance(data, dict): raise ValueError('invalid cloud-init config')
        if key in data:
            if type(data[key]) is not bool: raise ValueError('non-boolean cloud-init setting')
            value = 'true' if data[key] else 'false'
    except Exception:
        value = 'unknown'
        break
print(value)
PY
}
ls_cloud_init_network_config() {
    local root="${LS_CLOUD_CONFIG_ROOT:-$LS_ETC_ROOT/cloud}" runtime="${LS_CLOUD_RUNTIME_CONFIG:-/run/cloud-init/network-config.json}" instance="${LS_CLOUD_INSTANCE_CONFIG:-/var/lib/cloud/instance/network-config.json}"
    /usr/bin/python3 - "$root" "$runtime" "$instance" <<'PY'
import glob, json, os, sys
root, runtime, instance = sys.argv[1:]
try:
    import yaml
except Exception:
    print('unknown')
    raise SystemExit(0)
if os.path.islink(root) or (os.path.lexists(root) and not os.path.isdir(root)):
    print('unknown')
    raise SystemExit(0)
files = []
base = os.path.join(root, 'cloud.cfg')
if os.path.lexists(base): files.append(base)
dropin_dir = os.path.join(root, 'cloud.cfg.d')
if os.path.islink(dropin_dir) or (os.path.lexists(dropin_dir) and not os.path.isdir(dropin_dir)):
    print('unknown')
    raise SystemExit(0)
files.extend(sorted(glob.glob(os.path.join(dropin_dir, '*.cfg'))))
configured = disabled = False
class UniqueLoader(yaml.SafeLoader): pass
def mapping(loader, node, deep=False):
    result = {}
    for k, v in node.value:
        key_obj = loader.construct_object(k, deep=deep)
        if key_obj in result: raise ValueError('duplicate YAML key')
        result[key_obj] = loader.construct_object(v, deep=deep)
    return result
UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
for path in files:
    try:
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) > 1024*1024:
            raise ValueError('unsafe cloud-init config')
        with open(path, encoding='utf-8') as stream: data = yaml.load(stream, Loader=UniqueLoader)
        if data is None: continue
        if not isinstance(data, dict): raise ValueError('invalid cloud-init config')
        network = data.get('network')
        if network in (None, {}): continue
        if isinstance(network, dict) and network == {'config': 'disabled'}:
            disabled = True
        else:
            configured = True
    except Exception:
        print('unknown')
        raise SystemExit(0)
if configured:
    print('configured')
    raise SystemExit(0)
if disabled:
    print('disabled')
    raise SystemExit(0)
runtime_configured = False
for path in (runtime, instance):
    try:
        if not os.path.lexists(path): continue
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) > 1024*1024:
            raise ValueError('unsafe runtime network config')
        with open(path, encoding='utf-8') as stream: value = json.load(stream)
        if value in (None, {}): continue
        if isinstance(value, dict) and value == {'config': 'disabled'}: continue
        runtime_configured = True
    except Exception:
        print('unknown')
        raise SystemExit(0)
print('configured' if runtime_configured else 'absent')
PY
}
ls_cloud_init_network_owned() {
    local status
    ls_cloud_init_service_manages || return 1
    status=$(ls_cloud_init_network_config) || return 0
    case "$status" in configured|unknown) return 0;; disabled|absent) return 1;; *) return 0;; esac
}
ls_hostname_cloud_owned() {
    local preserve
    ls_cloud_init_service_manages || return 1
    preserve=$(ls_cloud_init_config_value preserve_hostname) || return 0
    case "$preserve" in true) return 1;; false|unset|unknown) return 0;; *) return 0;; esac
}
ls_set_hostname() (
    local desired=${1:-"--prompt"} old_static old_transient work backup state failed=0
    ls_admin_ready && ls_admin_lock || return 1
    if ls_hostname_cloud_owned; then
        ls_error '发现cloud-init配置，主机名可能在启动时被重写；请先由管理员解除主机名托管。'; return 1
    fi
    ls_identity_paths_safe || { ls_error 'hostname/hosts的路径、权限或所有权不安全。'; return 1; }
    old_static=$(ls_exec hostnamectl --static) && old_transient=$(ls_exec hostnamectl --transient) || return 1
    printf '当前静态主机名: %s；运行主机名: %s\n' "${old_static:-未设置}" "${old_transient:-未设置}"
    if [ "$desired" = --prompt ]; then read -rp '新主机名（如nas01或nas01.home.example）: ' desired || return 1; fi
    desired=$(ls_identity_python validate "$desired") || return 1
    if [ "$desired" = "$old_static" ] && [ "$desired" = "$old_transient" ]; then ls_info '主机名已经一致。'; return 0; fi
    work=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work"' EXIT
    ls_identity_python plan "$work/plan.json" "$desired" "$old_static" "$old_transient" &&
        ls_identity_python preview "$work/plan.json" || return 1
    ls_info '修改主机名不会自动更新路由器DNS、证书或其他设备保存的名称。'
    ls_confirm HOSTNAME '修改主机名并维护本机hosts记录' || return 0
    ls_identity_paths_safe && ls_identity_python check "$work/plan.json" || return 1
    [ "$(ls_exec hostnamectl --static)" = "$old_static" ] &&
        [ "$(ls_exec hostnamectl --transient)" = "$old_transient" ] || { ls_error '运行主机名已改变，请重试。'; return 1; }
    backup=$(ls_admin_backup hostname "$LS_ETC_ROOT/hostname" "$LS_ETC_ROOT/hosts") || return 1
    ls_path_secure "$backup" directory || return 1
    state="$backup/hostname-state.json"
    (umask 077; cp -- "$work/plan.json" "$state") || return 1
    if ls_exec hostnamectl --static --transient set-hostname "$desired" &&
       ls_identity_python apply "$state" &&
       [ "$(ls_exec hostnamectl --static)" = "$desired" ] &&
       [ "$(ls_exec hostnamectl --transient)" = "$desired" ]; then
        ls_info "主机名已更新；备份: $backup"; return 0
    fi
    ls_error '主机名修改未通过验证，正在恢复。'
    ls_exec hostnamectl --static set-hostname "$old_static" || failed=1
    ls_exec hostnamectl --transient set-hostname "$old_transient" || failed=1
    ls_identity_python restore "$state" || failed=1
    [ "$(ls_exec hostnamectl --static)" = "$old_static" ] &&
        [ "$(ls_exec hostnamectl --transient)" = "$old_transient" ] || failed=1
    if [ "$failed" = 0 ]; then ls_info "已恢复原主机名和配置；备份: $backup"
    else ls_error "主机名恢复未完成，请检查本地控制台；备份: $backup"; fi
    return 1
)
ls_set_timezone() (
    local desired=${1:-"--prompt"} original zones
    ls_admin_ready && ls_admin_lock || return 1
    original=$(ls_exec timedatectl show --property=Timezone --value) && zones=$(ls_exec timedatectl list-timezones) || return 1
    printf '当前时区: %s\n' "$original"
    if [ "$desired" = --prompt ]; then read -rp '新时区（如Asia/Shanghai、UTC；菜单可查看完整列表）: ' desired || return 1; fi
    if ! grep -Fxq -- "$desired" <<< "$zones" || [[ "$desired" == *$'\n'* || -z "$desired" ]]; then
        ls_error '该时区不在系统时区列表中。'; return 1
    fi
    if ! grep -Fxq -- "$original" <<< "$zones" || [ -z "$original" ]; then ls_error '无法确定可恢复的原时区。'; return 1; fi
    [ "$desired" != "$original" ] || { ls_info '时区已经一致。'; return 0; }
    ls_confirm TIMEZONE "将时区改为 $desired" || return 0
    [ "$(ls_exec timedatectl show --property=Timezone --value)" = "$original" ] || { ls_error '时区已被其他程序改变，请重试。'; return 1; }
    if ls_exec timedatectl set-timezone "$desired" && [ "$(ls_exec timedatectl show --property=Timezone --value)" = "$desired" ]; then
        ls_info "时区已设置为 $desired；系统时间戳保持原值。"; return 0
    fi
    ls_error '时区修改未通过验证，正在恢复。'
    if ls_exec timedatectl set-timezone "$original" && [ "$(ls_exec timedatectl show --property=Timezone --value)" = "$original" ]; then ls_info "已恢复原时区: $original"
    else ls_error "时区恢复失败，请在本地控制台设置原时区: $original"; fi
    return 1
)
ls_enable_ntp() (
    local can enabled synced
    ls_admin_ready && ls_admin_lock || return 1
    can=$(ls_exec timedatectl show --property=CanNTP --value) &&
        enabled=$(ls_exec timedatectl show --property=NTP --value) || return 1
    case "$enabled" in yes|true) ;; no|false)
        case "$can" in yes|true) ;; *) ls_error '系统没有可由timedatectl管理的校时服务，请先安装并配置适用的NTP客户端。'; return 1;; esac
        ls_confirm NTP '启用已有的自动校时服务' || return 0
        if ! ls_exec timedatectl set-ntp true; then
            ls_error '启用自动校时失败，请检查校时服务状态。'; return 1
        fi
        enabled=$(ls_exec timedatectl show --property=NTP --value) || return 1
        case "$enabled" in yes|true) ;; *) ls_error '校时服务未报告启用成功，请检查服务状态。'; return 1;; esac ;;
        *) ls_error '无法确定当前NTP状态，停止修改。'; return 1;;
    esac
    synced=$(ls_exec timedatectl show --property=NTPSynchronized --value) || return 1
    case "$synced" in yes|true) ls_info '自动校时已启用，系统报告时间已同步。';;
        *) ls_info '自动校时已启用，当前尚未确认同步；请检查内网/公网NTP可达性并稍后查看状态。';; esac
)
ls_identity_time_status() {
    printf '\n=== 主机名称 ===\n'; ls_exec hostnamectl status || true
    printf '\n=== 时区与时间同步 ===\n'; ls_exec timedatectl status || true
}
ls_identity_time_menu() {
    local choice
    while true; do
        printf '\n=== 主机名、时区与自动校时 ===\n'
        echo ' [1] 查看主机名、时区和同步状态'
        echo ' [2] 修改主机名并维护本机hosts记录'
        echo ' [3] 设置时区'
        echo ' [4] 查看系统可用时区'
        echo ' [5] 启用已有的自动校时服务'
        echo ' [q] 返回'
        read -rp '请选择: ' choice || return 0
        case "$choice" in 1) ls_identity_time_status;;2) ls_set_hostname --prompt;;3) ls_set_timezone --prompt;;
            4) ls_exec timedatectl list-timezones;;5) ls_enable_ntp;;q|Q) return 0;;*) ls_error '无效选择。';; esac
    done
}

# Return the printable report followed by one drill-down path per row. NUL
# framing keeps names containing tabs, newlines or shell syntax intact.
ls_space_rows() {
    local rc=0
    ls_exec /usr/bin/python3 -I -S -X utf8 - "$1" "$2" <<'PY' || rc=$?
import heapq, os, stat, subprocess, sys

inodes = sys.argv[2] == 'inodes'

def size(value):
    if inodes: return '%d inode' % value
    for unit in ('B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'):
        if value < 1024 or unit == 'EiB':
            return ('%d B' % value) if unit == 'B' else ('%.1f %s' % (value, unit))
        value /= 1024

def records(stream):
    # Keep only the current block and the largest ten entries in memory.
    tail = b''
    for chunk in iter(lambda: stream.read(65536), b''):
        parts = (tail + chunk).split(b'\0')
        tail = parts.pop()
        for part in parts:
            count, name = part.split(b'\t', 1)
            if name == b'.':
                totals.append(int(count))
            elif name.startswith(b'./'):
                yield int(count), os.fsdecode(name[2:])

try:
    # Enter each component without following links, including on re-selection.
    os.chdir('/')
    for part in sys.argv[1].split('/'):
        if not part: continue
        fd = os.open(part, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW)
        os.fchdir(fd)
        os.close(fd)
    root = os.getcwd()
    totals = []
    metric = '--inodes' if inodes else '-B1'
    with subprocess.Popen(['/usr/bin/du', '-x', '-P', '-a', metric, '-d1', '-0', '--', '.'],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as du:
        rows = heapq.nlargest(10, records(du.stdout))
    if not totals: raise OSError
except (OSError, ValueError):
    sys.exit(1)

report = ['目录 %r  |  同文件系统占用 %s' % (root, size(totals[0]))]
paths = []
incomplete = du.returncode != 0
for rank, (count, name) in enumerate(rows, 1):
    try:
        mode = os.lstat(name).st_mode
        kind = '目录' if stat.S_ISDIR(mode) else '链接' if stat.S_ISLNK(mode) else '文件'
    except OSError:
        incomplete = True
        kind = '未知'
    report.append(' [%2d] %10s  %s  %r' % (rank, size(count), kind, name))
    paths.append(os.path.join(root, name) if kind == '目录' else '')
if not rows: report.append('  没有可列出的条目。')
if incomplete: report.append('[!] 统计不完整，部分路径无法读取或已发生变化。')
sys.stdout.buffer.write(os.fsencode('\0'.join(['\n'.join(report)] + paths) + '\0'))
PY
    case "$rc" in
        0) return 0;;
        124|137) ls_error '目录统计超时，请缩小到更具体的子目录。';;
        *) ls_error '无法统计目录。请检查路径和权限，路径中不能包含符号链接。';;
    esac
    return 1
}

ls_space_menu() {
    local path choice metric=bytes
    local -a rows
    if [ ! -x /usr/bin/python3 ] || [ ! -x /usr/bin/du ]; then
        ls_info '目录排行需要 python3 和 GNU du，已跳过。'
        return 0
    fi
    printf '\n=== 目录空间排行 · 前 10 项（含隐藏项，不跟随符号链接）===\n'
    IFS= read -rp '目录绝对路径（如 /var，留空返回）: ' path || return 0
    [ -n "$path" ] || return 0
    [[ "$path" = /* ]] || { ls_error '请输入绝对路径。'; return 1; }
    while true; do
        mapfile -d '' -t rows < <(ls_space_rows "$path" "$metric")
        (( ${#rows[@]} > 0 )) || return 1
        printf '\n%s\n' "${rows[0]}"
        (( ${#rows[@]} > 1 )) || return 0
        read -rp '输入目录编号继续查看，i 切换空间 / inode 排行（留空返回）: ' choice || return 0
        case "$choice" in
            ''|q|Q) return 0;;
            i|I)
                if [ "$metric" = bytes ]; then metric=inodes; else metric=bytes; fi
                continue;;
        esac
        if [[ ! "$choice" =~ ^([1-9]|10)$ ]] || [ -z "${rows[choice]:-}" ]; then
            ls_error '请选择列表中的目录编号。'
            return 1
        fi
        path=${rows[choice]}
    done
}

ls_port_validate() {
    /usr/bin/python3 - "$@" <<'PY'
import sys, ipaddress, re
try:
    host,port=sys.argv[1:]
    if not re.fullmatch(r'[0-9]{1,5}',port) or not 1<=int(port)<=65535:
        raise ValueError('端口必须是1到65535的整数')
    try:
        ip=ipaddress.ip_address(host)
        if ip.is_multicast or ip.is_unspecified or '%' in host:
            raise ValueError('需要明确的单播IP，不支持带scope的IPv6')
    except ValueError:
        domain=host[:-1] if host.endswith('.') else host
        if len(domain)>253 or not domain or ':' in host or '%' in host or re.fullmatch(r'[0-9.]+',host):
            raise ValueError('请输入有效IP或域名，不包含URL或路径')
        if any(not re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?',label) for label in domain.split('.')):
            raise ValueError('请输入有效IP或域名，不包含URL或路径')
except Exception as e:
    print('[FAIL] '+str(e),file=sys.stderr); sys.exit(1)
PY
}
ls_tcp_probe() (
    local host=$1 port=$2 LS_COMMAND_DEADLINE=$((SECONDS+12))
    ls_port_validate "$host" "$port" || return 1
    ls_exec /usr/bin/python3 - "$host" "$port" <<'PY'
import sys,socket,time
host,port=sys.argv[1:]; started=time.monotonic(); seen=set(); errors=[]
try:
    addresses=socket.getaddrinfo(host,int(port),type=socket.SOCK_STREAM)
except OSError as e:
    print('域名/IP解析失败: '+str(e)); sys.exit(1)
for family,kind,proto,_,addr in addresses:
    if addr in seen: continue
    seen.add(addr)
    remaining=8-(time.monotonic()-started)
    if remaining<=0 or len(seen)>8: break
    try:
        with socket.socket(family,kind,proto) as conn:
            conn.settimeout(min(2,remaining)); conn.connect(addr)
        print('TCP连接成功: %s:%s → %s，%.0f毫秒'%(host,port,addr[0],(time.monotonic()-started)*1000))
        print('此结果仅验证TCP连接，未验证应用协议、认证或TLS证书。')
        sys.exit(0)
    except OSError as e:
        errors.append('%s: %s'%(addr[0],e))
print('TCP连接未成功（拒绝、超时或网络不可达）:')
for error in errors: print('  '+error)
sys.exit(1)
PY
)
ls_port_menu() {
    local host port result
    read -rp '目标IP或域名（可填本机/内网地址，不含http://）: ' host || return 0
    read -rp 'TCP端口（如22 / 443 / 445）: ' port || return 0
    result=0
    ls_tcp_probe "$host" "$port" || result=$?
    [ "$result" != 124 ] && [ "$result" != 137 ] || ls_error '解析或连接超时，请检查DNS与目标网络。'
    return "$result"
}
local_server_main() {
    export LC_ALL=C
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    local choice
    while true; do
        printf '\n=== 本地服务器管理 ===\n'
        echo ' ── 快速排查（只读） ──'
        echo ' [14] 一键巡检              [15] CPU / 内存进程排行'
        echo ' [16] 网卡上下行速率        [17] 目录空间排行'
        echo ' ── 网络与备份 ──'
        echo ' [1] 网络/IP/DNS状态'
        echo ' [2] 配置静态IPv4、网关和DNS'
        echo ' [3] 恢复DHCP自动获取IPv4'
        echo ' [4] 仅修改DNS（支持内网解析服务器）'
        echo ' [5] 网关、域名解析、邻居与监听端口诊断'
        echo ' [6] 保存私有系统与网络诊断报告'
        echo ' [7] 查看备份 / 恢复 / 确认待保留配置'
        echo ' ── 系统与服务 ──'
        echo ' [8] 系统资源、温度与磁盘容量'
        echo ' [9] 磁盘、挂载与SMART健康检查'
        echo ' [10] 主机名、时区与自动校时'
        echo ' [11] 本地服务：状态 / 日志 / 重启 / 开机自启'
        echo ' [12] 系统日志与启动异常诊断'
        echo ' [13] 指定主机TCP端口连通测试'
        echo ' [q] 返回'
        read -rp '请选择: ' choice || return 0
        case "$choice" in
            1) ls_status;;2) ls_configure static;;3) ls_configure dhcp;;4) ls_configure dns;;
            5) ls_diagnose;;6) [ "$(id -u)" = 0 ] && ls_report || ls_error '保存报告需要root。';;
            7) ls_backups;;8) ls_health;;9) ls_storage;;10) ls_identity_time_menu;;
            11) ls_services_menu;;12) ls_logs_menu;;13) ls_port_menu;;
            14) ls_quick_check || true;;15) ls_process_top || true;;
            16) ls_network_rates || true;;17) ls_space_menu || true;;
            q|Q) return 0;;*) ls_error '无效选择。';;
        esac
        if [[ -t 0 && -t 1 && "$choice" =~ ^1[456]$ ]]; then
            read -rp '按回车返回本地服务器菜单…' _ || return 0
        fi
    done
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        --check)
            [ "$#" -eq 1 ] || { ls_error '用法: bash local-server.sh --check'; exit 2; }
            ls_quick_check ;;
        --internal-rollback|--keep)
            [ "$(id -u)" = 0 ] || exit 1
            # The private worker must recover the same state root after SSH loss.
            LS_STATE_ROOT=$(dirname -- "${2:-/invalid}")
            if [ "$1" = --keep ]; then ls_keep_transaction "${2:-}"; else ls_rollback_transaction "${2:-}"; fi ;;
        '') local_server_main;;
        *) ls_error '用法: bash local-server.sh [--check]'; exit 2;;
    esac
fi
