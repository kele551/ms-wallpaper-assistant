# -*- coding: utf-8 -*-
"""可选错误上报 v2——脱敏后 POST 到共享错误库，默认开启、用户可一键关闭。

v2 在 v1（9 字段白名单）基础上补齐开源社区通行做法：
  1. 指纹分组：fingerprint = 归一化栈帧函数名链 + 异常类型 + 归一化事件名，
     同一根因归一个指纹（Sentry Issue Grouping 的同款思路）。
  2. 跨进程崩溃兜底：sys.excepthook / threading.excepthook / 运行标记，
     上次非正常退出 → 下次启动补发一条 kind=crash。
  3. 离线队列：发送失败进本地 JSONL，按 1/5/30/120/600 秒退避重发，上限 50 条。
  4. 远端总开关：error_report_switch 表（公开只读）写 enabled=false 即全量停发。
  5. 会话心跳：每次运行一条 kind=session 记录，用来算"无错误会话率"。
  6. 面包屑：最近 20 个动作码（换台/起播/下载…），只存枚举码，不含片名 URL。
  7. 分级限频：同指纹 60 秒 1 条 + 全局每分钟 ≤10 条，防灌爆免费层。

设计红线（与 v1 一致）：
  * 只发白名单字段，`_scrub()` 先过正则：URL / 本地路径 / IP / 邮箱 / token 一律占位。
  * 端点无管理凭据：只带 publishable key；PAT / service_role / secret 绝不进客户端。
  * 失败静默：任何异常都吞掉，只更新本机状态，绝不影响业务链路。
  * 兼容旧库：若服务端还没有 v2 新列（返回 PGRST204 / column ... does not exist），
    自动降级为 9 字段发送并把能力记在本机，24 小时后再探一次；不会因此丢上报。

配置文件（可选，放本机运行目录或数据目录，不进 git）：错误上报.local.json
  {"启用": false}                                      ← 关闭上报
  {"启用": true, "supabase_url": "...", "anon_key": "..."}  ← 自填覆盖
"""
import atexit
import hashlib
import json
import os
import platform
import queue
import re
import sys
import threading
import time
import uuid

# 内置公共配置（publishable key，配合 RLS 只写不可读，可公开）
_BUILTIN_URL = 'https://llemyzdbfxwzpnmwviwy.supabase.co'
_BUILTIN_KEY = 'sb_publishable_tuepS2QT3eMYlKPq1KRWvg_uBv925I2'
_TABLE = 'errors'
_SWITCH_TABLE = 'error_report_switch'
_PROJECT = 'wallpaper'          # 各项目复制后只改这一行

# 只发这些字段（白名单）；任何其它字段一律丢弃
_FIELDS_V1 = ('project', 'report_id', 'event', 'exc_type', 'stack_tail',
              'version', 'build_id', 'provider', 'day')
_FIELDS_V2 = _FIELDS_V1 + ('fingerprint', 'kind', 'severity', 'session_id',
                           'os', 'arch', 'breadcrumbs', 'device',
                           'diag_mode', 'diag_elapsed_s', 'diag_timeout_s', 'diag_fallback')

# 脱敏正则：命中即替换为占位，绝不外发原文
_RE_URL = re.compile(r'https?://[^\s\'"<>]+', re.I)
_RE_WINPATH = re.compile(r'[A-Za-z]:[\\/][^\s\'"<>]+')
_RE_UNIXPATH = re.compile(r'(?<![\w])/(?:Users|home|root|tmp|var|etc)/[^\s\'"<>]+')
_RE_IP = re.compile(r'\b(?:\d{1,3}\.){3}\d{1,3}\b')
_RE_EMAIL = re.compile(r'[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}')
_RE_TOKEN = re.compile(r'(?i)(token|key|secret|auth|bearer|password|passwd)[=: ]+[A-Za-z0-9._\-]{6,}')

_CFG_NAME = '错误上报.local.json'
_EVENT_NAME = '上报事件.jsonl'   # PowerShell 侧（core.ps1）append 的事件，本模块接管发出去
_QUEUE_NAME = '上报队列-main.jsonl'
_PREVIEW_NAME = '上报预览-main.json'
_STATUS_NAME = '上报状态-main.json'
_MARK_TMPL = '运行标记-%s.json'
_CAP_NAME = '上报能力.json'
_SWITCH_NAME = '远端开关.json'

# 会话心跳的四个事件名。旧库降级后九字段里没有 kind，只能靠事件名兜底识别；
# 老版本积压在 上报队列-<role>.jsonl 里的条目也是靠这一条拦住（2026-12-17）。
_SESSION_EVENTS = ('退出:正常', '退出:异常', '上次关机未收尾', '上次未正常收尾')
_EVENT_TTL = 60          # 同指纹 60 秒内只发一条
_RATE_MAX = 10           # 全局每分钟最多 10 条
_QUEUE_MAX = 50
_BACKOFF = (1, 5, 30, 120, 600)
_SWITCH_TTL = 6 * 3600   # 远端开关本地缓存 6 小时
_CAP_TTL = 24 * 3600     # 旧库降级后 24 小时再探一次 v2 字段

_lock = threading.Lock()
_cfg = None
_cfg_loaded = False
_base = ''
_cache_dir = ''
_version = ''
_build_id = ''
_provider = ''
_role = 'main'
_session_id = ''
_started_at = 0
_last = {'ok': None, 'msg': '未初始化', 'ts': 0}
_sent = {}               # fingerprint -> ts
_rate = {'win': 0, 'n': 0}
_queue = []
_preview = {}
_schema_v2 = None        # None=未知; True=新库; False=旧库
_device_cache = ''       # 本机匿名指纹（懒算，见 _device_id）
_device_col = True       # 库里有没有 device 列；服务端报缺列后置 False
_cap_checked = 0.0
_worker = None
_stopping = False
_hooks_installed = False
_crashed = False
_breadcrumbs = []
_orig_excepthook = None
_orig_thread_hook = None


# --------------------------------------------------------------------------- 基础

def _scrub(s):
    """把任意文本里的敏感信息抹掉，再截断——发的是类型/形态，不是原文。"""
    s = str(s or '')
    s = _RE_TOKEN.sub(r'\g<1>=***', s)
    s = _RE_URL.sub('[URL]', s)
    s = _RE_WINPATH.sub('[PATH]', s)
    s = _RE_UNIXPATH.sub('[PATH]', s)
    s = _RE_EMAIL.sub('[EMAIL]', s)
    s = _RE_IP.sub('[IP]', s)
    return s[:500]


def _config_path(base, cache_dir):
    for d in (base, cache_dir):
        if not d:
            continue
        p = os.path.join(d, _CFG_NAME)
        if os.path.isfile(p):
            return p
    return None


def _valid_url(url):
    return bool(re.match(r'^https://[A-Za-z0-9.\-]+\.supabase\.co$',
                         str(url or '').strip().rstrip('/')))


def _load(base, cache_dir):
    """默认用内置配置（开启）；local.json 可关闭或覆盖。"""
    global _cfg, _cfg_loaded
    if _cfg_loaded:
        return _cfg
    _cfg_loaded = True
    p = _config_path(base, cache_dir)
    if p:
        try:
            with open(p, encoding='utf-8-sig') as f:
                c = json.load(f)
            if not c.get('启用', True):
                _cfg = None
                return None
            url = str(c.get('supabase_url') or '').strip().rstrip('/')
            key = str(c.get('anon_key') or '').strip()
            if url and key and _valid_url(url):
                _cfg = {
                    'url': url + '/rest/v1/' + str(c.get('表名') or _TABLE).strip(),
                    'key': key,
                    'project': str(c.get('项目名') or _PROJECT).strip()[:40],
                }
                return _cfg
        except Exception:
            pass
    _cfg = {
        'url': _BUILTIN_URL + '/rest/v1/' + _TABLE,
        'key': _BUILTIN_KEY,
        'project': _PROJECT,
    }
    return _cfg


def _base_url(cfg):
    """从 .../rest/v1/errors 推出 https://xxx.supabase.co"""
    try:
        return cfg['url'].split('/rest/v1/')[0]
    except Exception:
        return _BUILTIN_URL


def _dir():
    return _cache_dir or _base or ''


def _wjson(name, obj):
    d = _dir()
    if not d:
        return
    try:
        p = os.path.join(d, name)
        tmp = p + '.tmp'
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(obj, f, ensure_ascii=False)
        os.replace(tmp, p)
    except Exception:
        pass


def _rjson(name, default=None):
    d = _dir()
    if not d:
        return default
    try:
        with open(os.path.join(d, name), encoding='utf-8-sig') as f:
            return json.load(f)
    except Exception:
        return default


# --------------------------------------------------------------------------- 指纹

_RE_FILE_IN = re.compile(r'File "([^"]+)", line (\d+), in (\S+)')


def _fingerprint(event, exc_type, stack):
    """同一根因给同一个指纹：只看函数名链 + 异常类型 + 归一化事件名。

    路径、行号、内存地址、动态数字一律抹掉，避免同一个 bug 因换台/换片碎成一堆。
    """
    funcs = []
    for _f, _ln, fn in _RE_FILE_IN.findall(stack or ''):
        fn = re.sub(r'[<>\s]', '', fn)
        if fn:
            funcs.append(fn)
    funcs = funcs[-8:]
    ev = re.sub(r'\d+', '#', str(event or ''))
    ev = re.sub(r'[\'"][^\'"]{0,60}[\'"]', '"#"', ev)
    raw = '|'.join([_PROJECT, str(exc_type or ''), '>'.join(funcs), ev[:60]])
    return hashlib.sha1(raw.encode('utf-8', 'ignore')).hexdigest()[:16]


# --------------------------------------------------------------------------- 面包屑

def breadcrumb(code, ok=True):
    """记一个动作码，只留枚举形态（换台/起播/下载…），不含片名与 URL。"""
    try:
        c = re.sub(r'[^a-zA-Z0-9_.:\-]', '', str(code or ''))[:24]
        if not c:
            return
        with _lock:
            _breadcrumbs.append(c if ok else c + '!')
            del _breadcrumbs[:-20]
    except Exception:
        pass


def _breadcrumb_str():
    with _lock:
        return '>'.join(_breadcrumbs[-10:])[:300]


# --------------------------------------------------------------------------- 远端开关

_switch_refreshing = False


def _switch_refresh(cfg):
    """后台刷新远端开关，绝不阻塞启动/业务线程。"""
    global _switch_refreshing
    with _lock:
        if _switch_refreshing or not cfg:
            return
        _switch_refreshing = True
    try:
        import urllib.request
        q = '%s/rest/v1/%s?select=enabled&project=eq.%s' % (
            _base_url(cfg), _SWITCH_TABLE, cfg['project'])
        req = urllib.request.Request(q, headers={
            'apikey': cfg['key'], 'Authorization': 'Bearer ' + cfg['key'],
            'User-Agent': 'ErrorReport/2.0'})
        with urllib.request.urlopen(req, timeout=4) as r:
            rows = json.loads(r.read().decode('utf-8'))
        val = bool(rows[0].get('enabled', True)) if rows else True
        _wjson(_SWITCH_NAME, {'ts': time.time(), 'enabled': val})
    except Exception:
        pass          # 网络不通/表还没建 → 沿用上次结论（没有就按开启）
    finally:
        with _lock:
            _switch_refreshing = False


def _switch_enabled(cfg):
    """远端总开关：命中缓存直接返回；过期则后台刷新，本次沿用旧值。"""
    if not cfg:
        return True
    cached = _rjson(_SWITCH_NAME, None)
    fresh = isinstance(cached, dict) and time.time() - float(cached.get('ts') or 0) < _SWITCH_TTL
    if not fresh:
        try:
            threading.Thread(target=_switch_refresh, args=(dict(cfg),), daemon=True).start()
        except Exception:
            pass
    if isinstance(cached, dict):
        return bool(cached.get('enabled', True))
    return True


# --------------------------------------------------------------------------- 队列

def _load_queue():
    global _queue
    rows = _rjson(_QUEUE_NAME, None)
    if isinstance(rows, list):
        _queue = [x for x in rows if isinstance(x, dict) and isinstance(x.get('row'), dict)][-_QUEUE_MAX:]
    # 队列文件是 JSON 行数组，读不出来就当空


def _save_queue():
    with _lock:
        data = list(_queue)
    _wjson(_QUEUE_NAME, data[-_QUEUE_MAX:])


def _is_session(item, row):
    """一条队列条目是不是会话心跳。

    优先用入队的 meta kind；缺 meta 时看未裁剪的 kind；两者都没有（老版本积压
    在盘上队列里的九字段条目）才按事件名认。
    """
    k = (item or {}).get('kind') or (row or {}).get('kind')
    if k:
        return k == 'session'
    return (row or {}).get('event') in _SESSION_EVENTS


def _enqueue(row, delay=0, kind=''):
    """kind 只在内存里当元数据用，绝不发给服务端。

    2026-12-17 踩到的坑：旧库降级时 row 会被裁成 v1 九字段，kind 已被裁掉，
    worker 里再按 row.get('kind')=='session' 判断永远不成立，会话心跳就带着
    空 fingerprint / 空 severity 发出去，服务端 kind 落到默认值 error —— 每天
    上百条假错误。所以判断依据要在入队时单独留一份。
    """
    global _queue
    with _lock:
        item = {'row': row, 'tries': 0, 'next': time.time() + delay}
        if kind:
            item['kind'] = kind
        _queue.append(item)
        if len(_queue) > _QUEUE_MAX:
            del _queue[:len(_queue) - _QUEUE_MAX]
    _ensure_worker()


_host_cache = ''            # 机器名（原样，最长 32）
_os_cache = ''              # 系统一句话，例如 Windows 11 Pro 24H2 (26200)
_env_cache = None           # 环境快照，见 _env_facts()


def _host_name():
    """机器名：COMPUTERNAME / gethostname。用于认出是哪台机器在报，不含用户名。"""
    global _host_cache
    if _host_cache:
        return _host_cache
    v = ''
    try:
        v = os.environ.get('COMPUTERNAME') or os.environ.get('HOSTNAME') or ''
    except Exception:
        pass
    if not v:
        try:
            v = platform.node() or ''
        except Exception:
            pass
    _host_cache = ' '.join(str(v).split())[:32]
    return _host_cache


def _os_name():
    """系统一句话：Windows 取 ProductName + DisplayVersion + Build（Win11 按 build 纠正名字），
    Linux 取 /etc/os-release 的 PRETTY_NAME。只有版本信息，不含用户名或许可证。"""
    global _os_cache
    if _os_cache:
        return _os_cache
    v = ''
    try:
        if platform.system() == 'Windows':
            import winreg
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,
                                r'SOFTWARE\Microsoft\Windows NT\CurrentVersion') as k:
                def _q(n):
                    try:
                        return str(winreg.QueryValueEx(k, n)[0])
                    except Exception:
                        return ''
                name = _q('ProductName')
                disp = _q('DisplayVersion')
                build = _q('CurrentBuildNumber')
            if build.isdigit() and int(build) >= 22000 and name.startswith('Windows 10'):
                name = 'Windows 11' + name[len('Windows 10'):]
            v = ' '.join(p for p in (name, disp) if p)
            if build:
                v += ' (%s)' % build
        elif platform.system() == 'Linux':
            for f in ('/etc/os-release', '/usr/lib/os-release'):
                try:
                    with open(f, 'r', encoding='utf-8', errors='replace') as fh:
                        for line in fh:
                            if line.startswith('PRETTY_NAME='):
                                v = line.split('=', 1)[1].strip().strip('"')
                                break
                    if v:
                        break
                except Exception:
                    continue
        else:
            v = platform.platform()
    except Exception:
        pass
    if not v:
        try:
            v = platform.platform()
        except Exception:
            v = ''
    _os_cache = ' '.join(str(v).split())[:64]
    return _os_cache


def _env_facts():
    """一次算清的运行环境（进程内缓存）。

    一张上报单要能直接回答：哪台机器、什么系统、有没有 WebView2 / .NET、
    屏幕多大、什么语言时区、是不是管理员、开机多久、系统有没有挂代理。
    只读本机注册表和系统 API，每一项都单独 try，任何一项失败都不影响上报。
    """
    global _env_cache
    if _env_cache is not None:
        return _env_cache
    f = {'host': _host_name(), 'os_name': _os_name(), 'ps_ver': '', 'dotnet': '',
         'webview2': '', 'screen': '', 'tz': '', 'ui_lang': '', 'admin': '',
         'boot_s': 0, 'proxy': ''}
    if platform.system() == 'Windows':
        try:
            import winreg

            def _r(root, path, name):
                try:
                    with winreg.OpenKey(root, path, 0, winreg.KEY_READ) as k:
                        return winreg.QueryValueEx(k, name)[0]
                except Exception:
                    return None

            psv = _r(winreg.HKEY_LOCAL_MACHINE,
                     r'SOFTWARE\Microsoft\PowerShell\3\PowerShellEngine', 'PowerShellVersion')
            if psv:
                f['ps_ver'] = str(psv)[:16]
            rel = _r(winreg.HKEY_LOCAL_MACHINE,
                     r'SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full', 'Release')
            if isinstance(rel, int):
                if rel >= 533320:
                    v = '4.8.1'
                elif rel >= 528040:
                    v = '4.8'
                elif rel >= 461808:
                    v = '4.7.2'
                elif rel >= 461308:
                    v = '4.7.1'
                elif rel >= 460798:
                    v = '4.7'
                elif rel >= 394802:
                    v = '4.6.2'
                else:
                    v = '4.6-'
                f['dotnet'] = v
            wv = None
            for rk, pth in (
                (winreg.HKEY_LOCAL_MACHINE,
                 r'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'),
                (winreg.HKEY_LOCAL_MACHINE,
                 r'SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'),
                (winreg.HKEY_CURRENT_USER,
                 r'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')):
                wv = _r(rk, pth, 'pv')
                if wv:
                    break
            f['webview2'] = str(wv)[:24] if wv else 'none'
            tzn = _r(winreg.HKEY_LOCAL_MACHINE,
                     r'SYSTEM\CurrentControlSet\Control\TimeZoneInformation', 'TimeZoneKeyName')
            if tzn:
                f['tz'] = str(tzn)[:40]
            pe = _r(winreg.HKEY_CURRENT_USER,
                    r'Software\Microsoft\Windows\CurrentVersion\Internet Settings', 'ProxyEnable')
            psvr = _r(winreg.HKEY_CURRENT_USER,
                      r'Software\Microsoft\Windows\CurrentVersion\Internet Settings', 'ProxyServer')
            if pe == 1:
                f['proxy'] = str(psvr)[:40] if psvr else 'on'
            else:
                f['proxy'] = 'off'
        except Exception:
            pass
        try:
            import ctypes
        except Exception:
            ctypes = None
        if ctypes is not None:
            try:
                u = ctypes.windll.user32
                f['screen'] = '%dx%d' % (u.GetSystemMetrics(0), u.GetSystemMetrics(1))
                try:
                    dpi = ctypes.windll.shcore.GetDpiForSystem()
                except Exception:
                    dpi = u.GetDpiForSystem()
                if dpi:
                    f['screen'] += '@%d%%' % int(round(dpi * 100.0 / 96))
            except Exception:
                pass
            try:
                f['admin'] = '1' if ctypes.windll.shell32.IsUserAnAdmin() else '0'
            except Exception:
                pass
            try:
                f['boot_s'] = int(ctypes.windll.kernel32.GetTickCount64() // 1000)
            except Exception:
                pass
            try:
                lid = int(ctypes.windll.kernel32.GetUserDefaultUILanguage()) & 0xFFFF
                f['ui_lang'] = {0x0804: 'zh-CN', 0x0409: 'en-US', 0x0404: 'zh-TW',
                                0x0411: 'ja-JP', 0x0412: 'ko-KR'}.get(lid, '%04X' % lid)
            except Exception:
                pass
    else:
        try:
            with open('/proc/uptime', 'r') as fh:
                f['boot_s'] = int(float(fh.read().split()[0]))
        except Exception:
            pass
        try:
            f['tz'] = (time.tzname[0] if time.tzname else '')[:40]
        except Exception:
            pass
    _env_cache = f
    return f


def _device_id():
    """本机匿名指纹：机器名 + 系统 MachineGuid 加盐取 hash，只发 12 位十六进制。

    用途是分发给多人后能把上报按设备分开，同时不暴露机器名、用户名或任何原文；
    同一台机器在同一盐下永远算出同一个值，跨项目一致（2026-12-19 用户「加」）。
    """
    global _device_cache
    if _device_cache:
        return _device_cache
    parts = []
    try:
        parts.append(platform.node() or '')
    except Exception:
        pass
    try:
        if platform.system() == 'Windows':
            import winreg
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE,
                                r'SOFTWARE\Microsoft\Cryptography') as k:
                parts.append(str(winreg.QueryValueEx(k, 'MachineGuid')[0]))
        else:
            for f in ('/etc/machine-id', '/var/lib/dbus/machine-id'):
                try:
                    with open(f, 'r', encoding='utf-8', errors='replace') as fh:
                        v = fh.read().strip()
                    if v:
                        parts.append(v)
                        break
                except Exception:
                    continue
    except Exception:
        pass
    raw = 'bw-err-v1|' + '|'.join(p for p in parts if p)
    _device_cache = hashlib.sha256(raw.encode('utf-8', 'replace')).hexdigest()[:12]
    return _device_cache


def _missing_col(detail):
    """从 PostgREST 的 400 里抠出到底哪个列不存在（拿不到就空串）。"""
    m = re.search(r"['\"]([A-Za-z_][A-Za-z0-9_]*)['\"]\s+column", detail or '')
    if m:
        return m.group(1)
    m = re.search(r'column\s+["\']?([A-Za-z_][A-Za-z0-9_]*)', detail or '')
    return m.group(1) if m else ''


def _send(row):
    """发一条。返回 (ok, msg, 缺列, 服务端原话)。缺列说明服务端少列。"""
    cfg = _load(_base, _cache_dir)
    if not cfg:
        return False, '用户已关闭上报', False, ''
    body = json.dumps(row, ensure_ascii=False).encode('utf-8')
    import urllib.request
    import urllib.error
    req = urllib.request.Request(
        cfg['url'], data=body, method='POST',
        headers={
            'apikey': cfg['key'],
            'Authorization': 'Bearer ' + cfg['key'],
            'Content-Type': 'application/json',
            'Prefer': 'return=minimal',
            'User-Agent': 'ErrorReport/2.0',
        })
    try:
        with urllib.request.urlopen(req, timeout=8) as r:
            code = r.getcode()
        return 200 <= code < 300, 'HTTP %d' % code, False, ''
    except urllib.error.HTTPError as e:
        detail = ''
        try:
            detail = e.read().decode('utf-8', 'ignore')[:300]
        except Exception:
            pass
        missing = ('PGRST204' in detail) or ('column' in detail and 'does not exist' in detail)
        return False, 'HTTP %d%s' % (e.code, ' 缺列' if missing else ''), missing, detail
    except Exception as e:
        return False, '上报失败(已忽略): %s' % type(e).__name__, False, ''


def _worker_loop():
    global _last, _device_col
    while not _stopping:
        item = None
        now = time.time()
        with _lock:
            for i, it in enumerate(_queue):
                if it.get('next', 0) <= now:
                    item = _queue.pop(i)
                    break
        if item is None:
            time.sleep(0.2)
            continue
        # 全局限频（队列重发同样受约束，防断网后一次性灌爆）
        win = int(now // 60)
        with _lock:
            if win != _rate['win']:
                _rate.update(win=win, n=0)
            if _rate['n'] >= _RATE_MAX:
                _queue.append(item)
                time.sleep(1.0)
                continue
            _rate['n'] += 1
        raw = item['row']
        # 旧库降级：只留 v1 字段。会话心跳（关机/正常退出/未正常收尾）在旧库里会变成
        # 一条看不出是会话的 error 行，只会把错误榜灌满，旧库直接不发。
        if _schema_v2 is False:
            if _is_session(item, raw):
                continue
            row = {k: v for k, v in raw.items() if k in _FIELDS_V1}
        else:
            row = dict(raw)
        ok, msg, missing, detail = _send(row)
        if missing and _schema_v2 is not False:
            col = _missing_col(detail)
            # 库里还没建 device 列：剥掉这列照发，并记住不再带，绝不因此丢整条。
            if col in ('device', 'host', 'os_name') or (not col and any(c in detail for c in ('device', 'host', 'os_name'))):
                if col in ('', 'device'):
                    _device_col = False
                item['row'] = {k: v for k, v in raw.items() if k != (col or 'device')}
                item['tries'] += 1
                item['next'] = time.time() + 2
                with _lock:
                    _queue.append(item)
                continue
            # 只差诊断扩展列（diag_*）时，v2 核心列其实都在 —— 去掉这几列照发，
            # 绝不因为库里没建 diag_* 就把整台机器永久降级成 9 字段（那样指纹/kind 全丢）。
            if col.startswith('diag_') or ('diag' in detail and col):
                item['row'] = {k: v for k, v in raw.items() if not k.startswith('diag_')}
                item['tries'] += 1
                item['next'] = time.time() + 2
                with _lock:
                    _queue.append(item)
                continue
            _set_capability(False)
            item['row'] = {k: v for k, v in raw.items() if k in _FIELDS_V1}
            item['tries'] += 1
            item['next'] = time.time() + 2
            with _lock:
                _queue.append(item)
            continue
        if ok and _schema_v2 is None and ('kind' in row):
            _set_capability(True)
        if ok:
            with _lock:
                _last = {'ok': True, 'msg': msg, 'ts': int(time.time())}
            _wjson(_STATUS_NAME, dict(_last))
        else:
            item['tries'] = int(item.get('tries', 0)) + 1
            with _lock:
                _last = {'ok': False, 'msg': '%s 待重试' % msg, 'ts': int(time.time())}
            _wjson(_STATUS_NAME, dict(_last))
            if item['tries'] > len(_BACKOFF):
                with _lock:
                    _last = {'ok': False, 'msg': msg, 'ts': int(time.time())}
                _wjson(_STATUS_NAME, dict(_last))
                continue          # 超过重试上限，丢弃
            item['next'] = time.time() + _BACKOFF[min(item['tries'] - 1, len(_BACKOFF) - 1)]
            with _lock:
                _queue.append(item)
            _save_queue()
    _save_queue()


def _ensure_worker():
    global _worker
    with _lock:
        if _worker is not None and _worker.is_alive():
            return
        _worker = threading.Thread(target=_worker_loop, name='ErrorReportWorker', daemon=True)
        _worker.start()


def _set_capability(v):
    global _schema_v2, _cap_checked
    _schema_v2 = v
    _cap_checked = time.time()
    _wjson(_CAP_NAME, {'v2': v, 'ts': _cap_checked})


def _load_capability():
    global _schema_v2, _cap_checked
    d = _rjson(_CAP_NAME, None)
    if isinstance(d, dict) and 'v2' in d:
        _schema_v2 = bool(d.get('v2'))
        _cap_checked = float(d.get('ts') or 0)
        if not _schema_v2 and time.time() - _cap_checked > _CAP_TTL:
            _schema_v2 = None      # 过期了再探一次（可能已经加了列）


# --------------------------------------------------------------------------- 对外 API

def enabled(base, cache_dir):
    """给 /api/diag 显示用：是否开启（不暴露 key）。"""
    return bool(_load(base, cache_dir))


def status():
    with _lock:
        d = dict(_last)
        d['队列'] = len(_queue)
        d['指纹数'] = len(_sent)
        return d


def preview():
    """最近一条将要发送的脱敏行（本地预览，给诊断口展示）。"""
    with _lock:
        return dict(_preview)


def report(event, exc=None, base='', cache_dir='', version='', build_id='',
           provider='', kind='error', severity='error', diag=None):
    """上报一次错误。任何异常都吞掉，只更新本机状态，绝不影响调用方。

    diag: 结构化诊断上下文，键如 diag_mode / diag_elapsed_s / diag_timeout_s /
    diag_fallback，随 row 一起发到服务端，便于按诊断字段筛选/统计。
    """
    global _last, _base, _cache_dir, _version, _build_id, _provider, _preview
    try:
        if base and not _base:
            _base = base
        if cache_dir and not _cache_dir:
            _cache_dir = cache_dir
        if version and not _version:
            _version = version
        if build_id and not _build_id:
            _build_id = build_id
        if provider and not _provider:
            _provider = provider
        cfg = _load(base or _base, cache_dir or _cache_dir)
        if not cfg:
            _last = {'ok': None, 'msg': '用户已关闭上报', 'ts': int(time.time())}
            return False
        if not _switch_enabled(cfg):
            _last = {'ok': None, 'msg': '远端已停用', 'ts': int(time.time())}
            return False
        exc_type = ''
        stack = ''
        if exc is not None:
            try:
                exc_type = type(exc).__name__
                import traceback
                stack = ''.join(traceback.format_exception(
                    type(exc), exc, getattr(exc, '__traceback__', None)))
            except Exception:
                exc_type = 'Exception'
        ev = _scrub(event)[:80]
        et = _scrub(exc_type)[:80]
        fp = _fingerprint(event, exc_type, stack)
        now = time.time()
        with _lock:
            for k in [k for k, t in _sent.items() if now - t >= _EVENT_TTL]:
                _sent.pop(k, None)
            if fp in _sent and now - _sent[fp] < _EVENT_TTL:
                _last = {'ok': None, 'msg': '限频跳过', 'ts': int(now)}
                return False
            _sent[fp] = now
        dg = diag or {}
        row = {
            'project': cfg['project'],
            'report_id': hashlib.sha256((uuid.uuid4().hex + str(time.time())).encode()).hexdigest(),
            'event': ev,
            'exc_type': et,
            'stack_tail': _scrub(stack)[-400:],
            'version': _scrub(_version)[:40],
            'build_id': _scrub(_build_id)[:60],
            'provider': _scrub(_provider)[:40],
            'day': time.strftime('%Y-%m-%d', time.gmtime()),
            'fingerprint': fp,
            'kind': str(kind or 'error')[:16],
            'severity': str(severity or 'error')[:16],
            'session_id': _session_id or '',
            'os': {'Windows': 'windows', 'Linux': 'linux', 'Darwin': 'macos'}.get(
                platform.system(), platform.system().lower()[:12]),
            'arch': (platform.machine() or '').lower()[:16],
            'breadcrumbs': _breadcrumb_str(),
            'diag_mode': _scrub(str(dg.get('mode', '')))[:40],
            'diag_elapsed_s': int(dg.get('elapsed_s', 0)) if dg.get('elapsed_s') is not None else '',
            'diag_timeout_s': int(dg.get('timeout_s', 0)) if dg.get('timeout_s') is not None else '',
            'diag_fallback': str(dg.get('fallback', ''))[:24],
        }
        keep = _FIELDS_V1 if _schema_v2 is False else _FIELDS_V2
        row = {k: v for k, v in row.items() if k in keep}
        if keep is _FIELDS_V2 and _device_col:
            row['device'] = _device_id()
            row.update(_env_facts())
        with _lock:
            _preview = row
        _wjson(_PREVIEW_NAME, row)
        # 旧库降级：会话心跳只发 v2（session/severity/session_id 都在 v2 里）。
        # 降级后九字段发出去会变成一条空字段 error 行，只灌噪声 —— 直接不发。
        if _schema_v2 is False and str(kind or 'error') == 'session':
            with _lock:
                _last = {'ok': None, 'msg': '旧库不发会话心跳', 'ts': int(time.time())}
            return False
        _enqueue(row, kind=str(kind or 'error'))
        return True
    except Exception as e:
        with _lock:
            _last = {'ok': False, 'msg': '上报失败(已忽略): %s' % type(e).__name__,
                     'ts': int(time.time())}
        return False


# --------------------------------------------------------------------------- 生命周期

def _drain_events():
    """把 core.ps1 追加的「上报事件.jsonl」转成正式上报。

    2026-12-19 用户「控制面板打不开不能上传错误应该修复」：core.ps1 是 PowerShell，
    既没有 Python 运行时，也不该在 PS 里存第二份 key。所以它只往数据目录 append 一行
    {"event","detail","kind","severity","ts","pid"}，由这里（复用脱敏/限频/离线退避
    队列）接管发送。先 os.replace 抢占再读：GUI 与守护两个进程同时看到，也只有一方能拿到。
    """
    d = _dir()
    if not d:
        return
    src = os.path.join(d, _EVENT_NAME)
    if not os.path.isfile(src):
        return
    tmp = '%s.take-%d' % (src, os.getpid())
    try:
        os.replace(src, tmp)
    except Exception:
        return
    rows = []
    try:
        with open(tmp, encoding='utf-8') as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                if isinstance(obj, dict):
                    rows.append(obj)
    except Exception:
        pass
    finally:
        try:
            os.remove(tmp)
        except Exception:
            pass
    for r in rows[-20:]:
        try:
            ev = str(r.get('event') or '')[:80]
            if not ev:
                continue
            report(ev, base=d, cache_dir=d,
                   kind=str(r.get('kind') or 'error')[:16],
                   severity=str(r.get('severity') or 'error')[:16],
                   diag={'mode': str(r.get('detail') or '')[:40],
                         'fallback': str(r.get('fallback') or '')[:24]})
        except Exception:
            pass


def _watch_events(interval=5.0):
    """事件看门狗：每 5 秒扫一次「上报事件.jsonl」。异常全吞。"""
    while not _stopping:
        try:
            _drain_events()
        except Exception:
            pass
        time.sleep(interval)


def install(base='', cache_dir='', version='', build_id='', provider='', role='main'):
    """装钩子：崩溃兜底 + 会话心跳 + 队列恢复。可重复调用，只生效一次。"""
    global _base, _cache_dir, _version, _build_id, _provider, _role
    global _session_id, _started_at, _hooks_installed, _orig_excepthook, _orig_thread_hook
    global _QUEUE_NAME, _PREVIEW_NAME, _STATUS_NAME
    try:
        if base:
            _base = base
        if cache_dir:
            _cache_dir = cache_dir
        if version:
            _version = version
        if build_id:
            _build_id = build_id
        if provider:
            _provider = provider
        _role = role or 'main'
        # 同一数据目录可能有两个进程（如壁纸 GUI + 守护）：队列/预览/状态一律带角色后缀，
        # 否则会互相覆盖、丢错误。开关与能力文件是只读缓存，可共享。
        _QUEUE_NAME = '上报队列-%s.jsonl' % _role
        _PREVIEW_NAME = '上报预览-%s.json' % _role
        _STATUS_NAME = '上报状态-%s.json' % _role
        if _hooks_installed:
            return True
        _hooks_installed = True
        _started_at = time.time()
        _session_id = hashlib.sha1(os.urandom(16)).hexdigest()[:12]
        _load_capability()
        _load_queue()
        _detect_last_crash()
        _write_marker(clean=False)
        try:
            import threading as _t
            _orig_thread_hook = _t.excepthook
            _t.excepthook = _thread_hook
        except Exception:
            pass
        try:
            _orig_excepthook = sys.excepthook
            sys.excepthook = _excepthook
        except Exception:
            pass
        try:
            import faulthandler
            d = _dir()
            if d:
                fh = open(os.path.join(d, '崩溃转储.txt'), 'a', encoding='utf-8')
                faulthandler.enable(file=fh, all_threads=True)
        except Exception:
            pass
        atexit.register(shutdown)
        _ensure_worker()
        try:
            threading.Thread(target=_watch_events, name='ReportEventWatch',
                             daemon=True).start()
        except Exception:
            pass
        if enabled(_base, _cache_dir):
            threading.Thread(target=lambda: _switch_enabled(
                _load(_base, _cache_dir) or {}), daemon=True).start()
        return True
    except Exception:
        return False


def _write_marker(clean):
    d = _dir()
    if not d:
        return
    _wjson(_MARK_TMPL % _role, {
        'pid': os.getpid(), 'ts': int(time.time()), 'clean': bool(clean),
        'version': _version, 'session': _session_id,
        'breadcrumbs': _breadcrumb_str(),
    })


def _pid_alive(pid):
    """这个 pid 现在还活着吗（Windows OpenProcess + GetExitCodeProcess，259 = STILL_ACTIVE）。

    2026-12-03 用户「上次异常退出 56 条/天，报成异常就是误报」：
    单文件打包是父+子两个进程共用一个数据目录、同一个角色名，父进程先退时会把
    运行标记写成 clean=true，子进程启动时又写回 clean=false —— 于是「上一次没干净收尾」
    这类记录里混进了大量「其实另一个进程还活着」的假崩溃。这里先问一句 pid 还活着没有。
    """
    try:
        import ctypes
        k = ctypes.windll.kernel32
        h = k.OpenProcess(0x1000, False, int(pid))       # QUERY_LIMITED_INFORMATION
        if not h:
            return False
        code = ctypes.c_ulong(0)
        k.GetExitCodeProcess(h, ctypes.byref(code))
        k.CloseHandle(h)
        return code.value == 259                          # STILL_ACTIVE
    except Exception:
        return False


def _dump_has_crash(ts):
    """崩溃转储.txt 里有没有落在「那次运行期间或之后」的记录（真崩溃的唯一硬证据）。"""
    try:
        p = os.path.join(_cache_dir or _base, '崩溃转储.txt')
        if not os.path.isfile(p):
            return False
        return os.path.getmtime(p) >= float(ts) - 5
    except Exception:
        return False


def _boot_ts():
    """本机这次开机的时刻（epoch 秒）；拿不到返回 0。

    2026-12-02：用来区分「真崩溃」和「关机/重启没收尾」—— 关机时进程被系统直接结束，
    来不及写 clean 标记，旧逻辑一律补发一条 fatal 崩溃，把无错会话率也拉下来了。
    """
    try:
        import ctypes
        k = ctypes.windll.kernel32
        k.GetTickCount64.restype = ctypes.c_ulonglong
        return time.time() - float(k.GetTickCount64()) / 1000.0
    except Exception:
        return 0.0


def _detect_last_crash():
    """上次运行标记没被正常收尾 → 按证据分两种记，别再一律当 fatal 崩溃。

    2026-12-03 用户「上次异常退出 56 条/天，报成异常就是误报」定下的口径：
      · 标记里的进程**还活着** → 同目录还有进程在跑（单文件双进程 / 另一个角色没退），
        标记被覆盖，不算崩溃，什么都不发；
      · 被关机/重启带走 → 记 info「上次关机未收尾」（2026-12-02 已有）；
      · 有真崩溃线索（崩溃转储在标记时间之后有新增，或留下动作序列）→ 记 fatal「上次异常退出」；
      · 剩下那些什么线索都没有的（多半是任务管理器结束进程、用户直接关窗口） →
        记 session/warning「上次未正常收尾」，**不再算崩溃**，不拉低无错会话率。
    """
    d = _rjson(_MARK_TMPL % _role, None)
    if not isinstance(d, dict) or d.get('clean', True):
        return
    ts = float(d.get('ts') or 0)
    age = time.time() - ts
    if age < 30:          # 可能是刚被强杀又立刻重启，太短不算崩溃
        return
    pid = int(d.get('pid') or 0)
    if pid and pid != os.getpid() and _pid_alive(pid):
        return            # 那个进程还在跑，标记不是"没收尾"，是同一个目录里另一个进程写的
    boot = _boot_ts()
    if boot and ts < boot - 5:
        report('上次关机未收尾', base=_base, cache_dir=_cache_dir,
               version=d.get('version') or _version, kind='session', severity='info')
        return
    crumbs = d.get('breadcrumbs')
    global _breadcrumbs
    if isinstance(crumbs, str) and crumbs.strip() and _dump_has_crash(ts):
        _breadcrumbs = [x for x in crumbs.split('>') if x][-20:]
        report('上次异常退出', base=_base, cache_dir=_cache_dir,
               version=d.get('version') or _version, kind='crash', severity='fatal')
        return
    report('上次未正常收尾', base=_base, cache_dir=_cache_dir,
           version=d.get('version') or _version, kind='session', severity='warning')


def _excepthook(exc_type, exc, tb):
    global _crashed
    _crashed = True
    try:
        report('未捕获异常', exc=exc, kind='crash', severity='fatal')
        _write_marker(clean=False)
        _flush(2.0)
    except Exception:
        pass
    if _orig_excepthook:
        _orig_excepthook(exc_type, exc, tb)


def _thread_hook(args):
    global _crashed
    _crashed = True
    try:
        report('线程未捕获异常', exc=args.exc_value, kind='crash', severity='fatal')
    except Exception:
        pass
    if _orig_thread_hook:
        _orig_thread_hook(args)


def _flush(budget=4.0):
    """退出前同步把队列发一遍（不再只等后台线程）。

    2026-12-01 实测两处坑：
    1) 只 sleep 等 worker 发，进程 os._exit 时 worker 卡在 DNS/TLS 握手上被一刀切掉；
    2) 队列里条目带 0.1 秒级退避时间时，退出瞬间"还没到期"就被判成没活干、直接收摊。
    所以这里先停 worker、再把盘上队列并进内存、忽略退避时间逐条同步发完。
    """
    global _stopping, _last
    _stopping = True
    time.sleep(0.35)          # 让可能正在发的那条收尾（成功了会落地，失败会回队列）
    try:
        rows = _rjson(_QUEUE_NAME, None)
        if isinstance(rows, list):
            known = set(x.get('row', {}).get('report_id') for x in _queue)
            for x in rows:
                if isinstance(x, dict) and isinstance(x.get('row'), dict):
                    if _schema_v2 is False and _is_session(x, x['row']):
                        continue      # 老版本积压的会话心跳，旧库降级时不许再发
                    if x['row'].get('report_id') not in known:
                        x['next'] = 0
                        with _lock:
                            _queue.append(x)
    except Exception:
        pass
    deadline = time.time() + budget
    while time.time() < deadline:
        with _lock:
            item = None
            for i, it in enumerate(_queue):
                item = _queue.pop(i)
                break
        if item is None:
            break
        row = item.get('row') or {}
        if _schema_v2 is False:
            if _is_session(item, row):
                continue
            row = {k: v for k, v in row.items() if k in _FIELDS_V1}
        try:
            ok, msg, missing, detail = _send(row)
        except Exception as e:
            ok, msg, missing, detail = False, '上报失败(已忽略): %s' % type(e).__name__, False, ''
        if missing:
            col = _missing_col(detail)
            if (col.startswith('diag_') or 'diag' in detail) and col:
                item['row'] = {k: v for k, v in (item.get('row') or {}).items()
                               if not k.startswith('diag_')}
                item['tries'] = int(item.get('tries', 0)) + 1
                if item['tries'] <= len(_BACKOFF):
                    item['next'] = time.time() + _BACKOFF[min(item['tries'] - 1, len(_BACKOFF) - 1)]
                    with _lock:
                        _queue.append(item)
                continue
            _set_capability(False)
        if ok and _schema_v2 is None and ('kind' in row):
            _set_capability(True)
        if ok:
            with _lock:
                _last = {'ok': True, 'msg': msg, 'ts': int(time.time())}
            _wjson(_STATUS_NAME, dict(_last))
        else:
            item['tries'] = int(item.get('tries', 0)) + 1
            if item['tries'] <= len(_BACKOFF):
                item['next'] = time.time() + _BACKOFF[min(item['tries'] - 1, len(_BACKOFF) - 1)]
                with _lock:
                    _queue.append(item)
            with _lock:
                _last = {'ok': False, 'msg': '%s 待重试' % msg, 'ts': int(time.time())}
            _wjson(_STATUS_NAME, dict(_last))
    _save_queue()


def _on_exit():
    global _stopping
    try:
        report('退出:异常' if _crashed else '退出:正常', base=_base, cache_dir=_cache_dir,
               kind='session', severity='fatal' if _crashed else 'info')
        _write_marker(clean=True)
        _flush(4.0)
    except Exception:
        pass
    _stopping = True


_shutdown_done = False


def shutdown():
    """显式收尾：写会话结束记录 + 尽力冲队列。

    进程用 os._exit(0) 硬退时 atexit 不会执行，必须在退前自己调一次；
    重复调用安全（只生效一次）。
    """
    global _shutdown_done, _stopping
    if _shutdown_done:
        return
    _shutdown_done = True
    _stopping = True          # 先让后台线程停手，最后一条由主线程自己发
    try:
        _on_exit()
    except Exception:
        pass
