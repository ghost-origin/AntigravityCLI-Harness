import datetime
import importlib.util
import json
import os
import pathlib
import re
import subprocess
import sys

sys.dont_write_bytecode = True

DEFAULT_HARNESS_ROOT = str(pathlib.Path(__file__).resolve().parent.parent.parent)
HARNESS_ROOT = pathlib.Path(os.environ.get('GEMINI_HARNESS_ROOT', DEFAULT_HARNESS_ROOT))
_CONFIG_DIR = HARNESS_ROOT / 'Config'
if str(_CONFIG_DIR) not in sys.path:
    sys.path.insert(0, str(_CONFIG_DIR))
try:
    import config_loader as _cfg_loader
    HARNESS_CFG = _cfg_loader.load_config(str(HARNESS_ROOT))
except Exception:
    HARNESS_CFG = {}

def _cfg_int(section: str, key: str, default: int) -> int:
    try:
        v = HARNESS_CFG.get(section, {}).get(key, '')
        if v:
            return int(v)
    except (TypeError, ValueError):
        pass
    return default


def _cfg_str(section: str, key: str, default: str) -> str:
    v = HARNESS_CFG.get(section, {}).get(key, '')
    return v if v else default


def _cfg_bool(section: str, key: str, default: bool) -> bool:
    v = str(HARNESS_CFG.get(section, {}).get(key, '')).strip().lower()
    if v in ('1', 'true', 'yes', 'on'):
        return True
    if v in ('0', 'false', 'no', 'off'):
        return False
    return default


WARN_TOKENS = int(os.environ.get('AUTO_COMPACT_WARN_TOKENS', str(_cfg_int('thresholds', 'warn_tokens', 400000))))
TRIGGER_TOKENS = int(os.environ.get('AUTO_COMPACT_TRIGGER_TOKENS', str(_cfg_int('thresholds', 'trigger_tokens', 450000))))
EOF_COMPACT_TOKENS = int(os.environ.get('AUTO_COMPACT_EOF_TOKENS', str(_cfg_int('thresholds', 'eof_compact_tokens', 150000))))
COOLDOWN_SECONDS = int(os.environ.get('AUTO_COMPACT_COOLDOWN_SECONDS', str(_cfg_int('thresholds', 'cooldown_seconds', 180))))

QUOTA_RESUME_ENABLED = os.environ.get('AGY_QUOTA_RESUME_ENABLED', '1' if _cfg_bool('quota', 'enabled', True) else '0').strip().lower() not in ('0', 'false', 'no', 'off')
QUOTA_BUFFER_SECONDS = int(os.environ.get('AGY_QUOTA_BUFFER_SECONDS', str(_cfg_int('quota', 'buffer_seconds', 120))))
QUOTA_MAX_WAIT_MINUTES = int(os.environ.get('AGY_QUOTA_MAX_WAIT_MINUTES', str(_cfg_int('quota', 'max_wait_minutes', 360))))
QUOTA_RESUME_PROMPT = os.environ.get('AGY_QUOTA_RESUME_PROMPT', _cfg_str('quota', 'resume_prompt', 'continue the current work'))


def cfg_path(section: str, key: str, fallback: pathlib.Path) -> pathlib.Path:
    v = HARNESS_CFG.get(section, {}).get(key, '')
    return pathlib.Path(v) if v else fallback

EOF_RE = re.compile(r'unexpected\s+eof|stream\s+reading\s+error|\beof\b|stream\s+closed', re.IGNORECASE)
QUOTA_EXHAUSTED_RE = re.compile(
    r'RESOURCE_EXHAUSTED|QUOTA_EXHAUSTED|quota[\s_-]*exhausted|exceeded.*quota|quota.*exceeded|'
    r'usage\s+limit|5[- ]?hour.*(?:limit|quota)|rate[\s_-]*limit.*(?:exceeded|reached)|'
    r'HTTP\s*429|\bstatus(?:_code)?[\s:=]*429\b|\bcode\s*429\b',
    re.IGNORECASE,
)

BREAKDOWN_DIRECTIVE = (
    'Break down the remaining task into smaller, decoupled pieces, run a brief planning pass, '
    'and write a concise Markdown plan file (e.g. scratch/BREAKDOWN_PLAN.md) before resuming execution '
    'so each turn stays small and avoids another EOF.'
)

EOF_RESUME_PROMPT = (
    'EOF recovery: context has been compacted. Now break down the remaining task into smaller pieces, '
    'do a planning pass, and write a brief Markdown plan file before continuing.'
)


def load_check_module():
    mod_path = pathlib.Path(__file__).resolve().parent / 'check-context.py'
    spec = importlib.util.spec_from_file_location('check_context_mod', mod_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def trace_log(hroot: pathlib.Path, msg: str):
    try:
        lp = cfg_path('hooks', 'trace_log', hroot / 'logs' / 'hook_trace.log')
        lp.parent.mkdir(parents=True, exist_ok=True)
        ts = datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')
        with lp.open('a', encoding='utf-8') as f:
            f.write(f'{ts} {msg}\n')
    except Exception:
        pass


def load_state(path: pathlib.Path) -> dict:
    try:
        if path.is_file():
            return json.loads(path.read_text(encoding='utf-8-sig'))
    except Exception:
        pass
    return {}


def save_state(path: pathlib.Path, data: dict):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding='utf-8')
    except Exception:
        pass


def sanitize_conv_id(conv_id: str) -> str:
    if not conv_id:
        return ''
    return re.sub(r'[^0-9A-Za-z._-]+', '_', str(conv_id).strip())


def watchdog_registry_dir(hroot: pathlib.Path) -> pathlib.Path:
    return cfg_path('watchdog', 'registry_dir', hroot / 'logs' / 'watchdogs')


def persist_conv_binding(hroot: pathlib.Path, conv_id: str, agy_pid: int):
    if not conv_id or agy_pid <= 0:
        return
    try:
        rdir = watchdog_registry_dir(hroot)
        rdir.mkdir(parents=True, exist_ok=True)
        bfile = rdir / f'conv_{sanitize_conv_id(conv_id)}.json'
        tmp_f = rdir / f'conv_{sanitize_conv_id(conv_id)}.tmp.{os.getpid()}'
        data = {
            'conversation_id': conv_id,
            'agy_pid': int(agy_pid),
            'updated_at': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'source': 'hook',
        }
        tmp_f.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding='utf-8')
        os.replace(tmp_f, bfile)
    except Exception:
        pass


def compact_request_path(hroot: pathlib.Path) -> pathlib.Path:
    return cfg_path('compact', 'request_file', hroot / 'tmp' / 'compact_request.json')


def compact_request_dir(hroot: pathlib.Path) -> pathlib.Path:
    return cfg_path('compact', 'request_dir', hroot / 'tmp' / 'compact_requests')


def compact_request_path_for_conv(hroot: pathlib.Path, conv_id: str) -> pathlib.Path:
    if conv_id:
        return compact_request_dir(hroot) / f'{sanitize_conv_id(conv_id)}.json'
    return compact_request_path(hroot)


def _request_belongs_to_conv(req_file: pathlib.Path, conv_id: str, is_per_conv_file: bool, active_watchdogs_count: int = 0) -> bool:
    try:
        data = json.loads(req_file.read_text(encoding='utf-8-sig'))
        if not isinstance(data, dict):
            return False
        req_conv = str(data.get('conversation_id', '')).strip()
        if not conv_id:
            return True
        if req_conv:
            return req_conv == conv_id
        # Unaddressed request (no conversation_id field): allow for per-conv file or single-session legacy compatibility
        return is_per_conv_file or active_watchdogs_count <= 1
    except Exception:
        return False


def find_compact_request_for_conv(hroot: pathlib.Path, conv_id: str = '', active_watchdogs_count: int = 0):
    if conv_id:
        per_conv = compact_request_path_for_conv(hroot, conv_id)
        if per_conv.is_file() and _request_belongs_to_conv(per_conv, conv_id, True, active_watchdogs_count):
            return per_conv
    legacy = compact_request_path(hroot)
    if legacy.is_file() and _request_belongs_to_conv(legacy, conv_id, False, active_watchdogs_count):
        return legacy
    return None


def compact_processing_active(hroot: pathlib.Path, conv_id: str = '') -> bool:
    try:
        if conv_id:
            per_conv = compact_request_path_for_conv(hroot, conv_id)
            if per_conv.parent.is_dir():
                for p in per_conv.parent.glob(per_conv.name + '.processing.*'):
                    if p.is_file():
                        return True
        req_p = compact_request_path(hroot)
        if req_p.parent.is_dir():
            for p in req_p.parent.glob(req_p.name + '.processing.*'):
                if not p.is_file():
                    continue
                if not conv_id:
                    return True
                try:
                    data = json.loads(p.read_text(encoding='utf-8-sig'))
                    req_conv = str(data.get('conversation_id', '')).strip() if isinstance(data, dict) else ''
                    if not req_conv or req_conv == conv_id:
                        return True
                except Exception:
                    return True
    except Exception:
        pass
    return False


STALE_REQUEST_TTL_SECONDS = int(os.environ.get('AUTO_COMPACT_REQUEST_TTL_SECONDS', '600'))


def _is_request_stale(req_file: pathlib.Path, watchdog_alive: bool = True) -> bool:
    try:
        now = datetime.datetime.now(datetime.timezone.utc)
        data = json.loads(req_file.read_text(encoding='utf-8-sig'))
        if not isinstance(data, dict):
            return True
        ts_raw = str(data.get('stopped_at') or data.get('created_at') or '')
        age = None
        if ts_raw:
            try:
                if ts_raw.endswith('Z'):
                    ts_raw = ts_raw[:-1] + '+00:00'
                dt = datetime.datetime.fromisoformat(ts_raw)
                age = (now - dt.astimezone(datetime.timezone.utc)).total_seconds()
            except Exception:
                age = None
        if age is None:
            age = now.timestamp() - req_file.stat().st_mtime
        if age > STALE_REQUEST_TTL_SECONDS:
            return True
        # If Stop already stamped dispatch_ready but watchdog is NOT alive, don't stay stuck forever
        if data.get('dispatch_ready') is True and not watchdog_alive and age > 60:
            return True
        return False
    except Exception:
        return True


def prune_stale_compact_request(
    hroot: pathlib.Path,
    conv_id: str = '',
    watchdog_alive: bool = True,
    active_watchdogs_count: int = 0,
) -> bool:
    req_file = find_compact_request_for_conv(hroot, conv_id=conv_id, active_watchdogs_count=active_watchdogs_count)
    if not req_file or not req_file.is_file() or compact_processing_active(hroot, conv_id=conv_id):
        return False
    if _is_request_stale(req_file, watchdog_alive=watchdog_alive):
        try:
            req_file.unlink()
            trace_log(hroot, f'Pruned stale {req_file.name} (conv={conv_id} watchdog_alive={watchdog_alive})')
            return True
        except Exception:
            pass
    return False


def compact_in_flight(
    hroot: pathlib.Path,
    conv_id: str = '',
    watchdog_alive: bool = True,
    active_watchdogs_count: int = 0,
) -> bool:
    prune_stale_compact_request(
        hroot, conv_id=conv_id, watchdog_alive=watchdog_alive, active_watchdogs_count=active_watchdogs_count
    )
    return (
        find_compact_request_for_conv(hroot, conv_id=conv_id, active_watchdogs_count=active_watchdogs_count) is not None
        or compact_processing_active(hroot, conv_id=conv_id)
    )


def mark_compact_request_ready(
    hroot: pathlib.Path,
    conv_id: str = '',
    target_pid: int = 0,
    active_watchdogs_count: int = 0,
) -> bool:
    req_file = find_compact_request_for_conv(hroot, conv_id=conv_id, active_watchdogs_count=active_watchdogs_count)
    if not req_file or not req_file.is_file() or compact_processing_active(hroot, conv_id=conv_id):
        return False
    try:
        data = json.loads(req_file.read_text(encoding='utf-8-sig'))
        if not isinstance(data, dict):
            return False
        if conv_id and not str(data.get('conversation_id', '')).strip():
            data['conversation_id'] = conv_id
        if target_pid > 0 and not int(data.get('target_pid', 0) or 0):
            data['target_pid'] = int(target_pid)
        data['dispatch_ready'] = True
        data['stopped_at'] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        req_file.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding='utf-8')
        return True
    except Exception:
        return False


def write_ready_compact_request(
    hroot: pathlib.Path,
    conv_id: str,
    transcript_path: str,
    tokens: int,
    reason: str,
    resume_prompt: str,
    target_pid: int = 0,
) -> bool:
    req_file = compact_request_path_for_conv(hroot, conv_id)
    try:
        req_file.parent.mkdir(parents=True, exist_ok=True)
        now_utc = datetime.datetime.now(datetime.timezone.utc)
        req_id = 'hookcmp-' + now_utc.strftime('%Y%m%d_%H%M%S')
        payload = {
            'request_id': req_id,
            'conversation_id': conv_id,
            'transcript_path': transcript_path,
            'command': '/compact',
            'resume_prompt': resume_prompt,
            'reason': reason,
            'current_tokens': tokens,
            'delay_seconds': 2,
            'enter_count': 1,
            'char_delay_ms': 0,
            'dispatch_ready': True,
            'created_at': now_utc.isoformat(),
            'stopped_at': now_utc.isoformat(),
        }
        if target_pid > 0:
            payload['target_pid'] = int(target_pid)
        req_file.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding='utf-8')
        return True
    except Exception:
        return False


def clear_eof_signal(hroot: pathlib.Path, conv_id: str = ''):
    try:
        if conv_id:
            sig_dir = cfg_path('watchdog', 'eof_signal_dir', hroot / 'tmp' / 'eof_signals')
            per_p = sig_dir / f'{sanitize_conv_id(conv_id)}.json'
            if per_p.is_file():
                per_p.unlink()
        p = cfg_path('watchdog', 'eof_signal_file', hroot / 'tmp' / 'eof_signal.json')
        if p.is_file():
            if not conv_id:
                p.unlink()
            else:
                try:
                    data = json.loads(p.read_text(encoding='utf-8-sig'))
                    sig_conv = str(data.get('conversation_id', '')).strip() if isinstance(data, dict) else ''
                    if not sig_conv or sig_conv == conv_id:
                        p.unlink()
                except Exception:
                    pass
    except Exception:
        pass


def make_system_msg(text: str) -> dict:
    return {'injectSteps': [{'systemMessage': {'systemMessage': text}}]}


def parse_iso_utc(raw: str) -> datetime.datetime | None:
    s = str(raw or '').strip()
    if not s:
        return None
    if s.endswith('Z') or s.endswith('z'):
        s = s[:-1] + '+00:00'
    try:
        dt = datetime.datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.datetime.now().astimezone().tzinfo)
        return dt.astimezone(datetime.timezone.utc)
    except Exception:
        return None


def parse_quota_reset_time(
    text: str,
    now_utc: datetime.datetime | None = None,
    max_wait_minutes: int = 360,
) -> tuple[datetime.datetime | None, str]:
    """Parse quota reset UTC timestamp from error or CLI output text.

    Returns (reset_utc, status_tag) where status_tag is one of:
    'iso', 'seconds', 'relative', 'clock', 'exceeds_max_wait', or ''.
    """
    if not text:
        return None, ''
    now = now_utc or datetime.datetime.now(datetime.timezone.utc)
    max_sec = max(60, int(max_wait_minutes) * 60)

    def _validate(candidate: datetime.datetime | None, tag: str) -> tuple[datetime.datetime | None, str]:
        if candidate is None:
            return None, ''
        delta = (candidate - now).total_seconds()
        if delta < -60:
            return None, ''
        if delta < 0:
            return now, tag
        if delta > max_sec:
            return None, 'exceeds_max_wait'
        return candidate, tag

    # 0. Prioritize explicit "Five Hour Limit" section (agy /usage prints Weekly Limit before Five Hour Limit)
    m_5h = re.search(
        r'Five\s+Hour\s+Limit[\s\S]{0,260}?(?:refreshes?|resets?)\s+in[^\n\r\d]{0,20}'
        r'(?:(?P<d>\d+)\s*(?:days?|d|天)\s*)?'
        r'(?:(?P<h>\d+)\s*(?:hours?|hrs?|h|小时)\s*)?'
        r'(?:(?P<m>\d+)\s*(?:minutes?|mins?|m|分钟|分)\s*)?'
        r'(?:(?P<s>\d+)\s*(?:seconds?|secs?|s|秒))?',
        text,
        re.IGNORECASE,
    )
    if m_5h and any(m_5h.group(k) for k in ('d', 'h', 'm', 's')):
        total = (
            int(m_5h.group('d') or 0) * 86400
            + int(m_5h.group('h') or 0) * 3600
            + int(m_5h.group('m') or 0) * 60
            + int(m_5h.group('s') or 0)
        )
        if total > 0:
            return _validate(now + datetime.timedelta(seconds=total), 'five_hour_relative')

    # 1. Explicit ISO-8601 timestamp
    m_iso = re.search(
        r'(?:reset[_\s-]*time|resets?\s+at|refreshes?\s+at|until|after|retry[_\s-]*at|重置时间)?[\s:=("\']*'
        r'(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))',
        text,
        re.IGNORECASE,
    )
    if m_iso:
        dt = parse_iso_utc(m_iso.group(1).replace(' ', 'T'))
        res, tag = _validate(dt, 'iso')
        if res is not None or tag == 'exceeds_max_wait':
            return res, tag

    # 2. Explicit reset_in_seconds / retry_after
    m_sec = re.search(
        r'(?:reset_in_seconds|retry[_-]?after|resetInSeconds)["\'\s:=]+(\d+)',
        text,
        re.IGNORECASE,
    )
    if m_sec:
        secs = int(m_sec.group(1))
        return _validate(now + datetime.timedelta(seconds=secs), 'seconds')

    # 3. Relative duration across all matches (English & Chinese; supports "Refreshes in" / "Resets in" + days)
    rel_pat = re.compile(
        r'(?:refreshes?\s+in|resets?\s+in|try\s+again\s+in|retry\s+in|available\s+in|wait|重置倒计时)[^\n\r\d]{0,20}'
        r'(?:(?P<d>\d+)\s*(?:days?|d|天)\s*)?'
        r'(?:(?P<h>\d+)\s*(?:hours?|hrs?|h|小时)\s*)?'
        r'(?:(?P<m>\d+)\s*(?:minutes?|mins?|m|分钟|分)\s*)?'
        r'(?:(?P<s>\d+)\s*(?:seconds?|secs?|s|秒))?',
        re.IGNORECASE,
    )
    saw_exceed = False
    for m_rel in rel_pat.finditer(text):
        if any(m_rel.group(k) for k in ('d', 'h', 'm', 's')):
            total = (
                int(m_rel.group('d') or 0) * 86400
                + int(m_rel.group('h') or 0) * 3600
                + int(m_rel.group('m') or 0) * 60
                + int(m_rel.group('s') or 0)
            )
            if total > 0:
                res, tag = _validate(now + datetime.timedelta(seconds=total), 'relative')
                if res is not None:
                    return res, tag
                if tag == 'exceeds_max_wait':
                    saw_exceed = True
    if saw_exceed:
        return None, 'exceeds_max_wait'

    # Chinese suffix form: "2小时15分钟后重置"
    m_zh = re.search(
        r'(?:(?P<h>\d+)\s*小时\s*)?(?:(?P<m>\d+)\s*分钟?\s*)?(?:(?P<s>\d+)\s*秒\s*)?后\s*(?:重置|恢复)',
        text,
    )
    if m_zh and any(m_zh.group(k) for k in ('h', 'm', 's')):
        total = int(m_zh.group('h') or 0) * 3600 + int(m_zh.group('m') or 0) * 60 + int(m_zh.group('s') or 0)
        if total > 0:
            return _validate(now + datetime.timedelta(seconds=total), 'relative')

    # 4. Local clock time ("resets at 04:15", "resets at 4:15 PM", "重置时间 04:15")
    m_clk = re.search(
        r'(?:resets?\s+at|available\s+at|重置时间|恢复时间)[\s:：]*'
        r'(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(AM|PM)?',
        text,
        re.IGNORECASE,
    )
    if m_clk:
        hh = int(m_clk.group(1))
        mm = int(m_clk.group(2))
        ss = int(m_clk.group(3) or 0)
        ampm = (m_clk.group(4) or '').upper()
        if ampm == 'PM' and hh < 12:
            hh += 12
        elif ampm == 'AM' and hh == 12:
            hh = 0
        if 0 <= hh <= 23 and 0 <= mm <= 59 and 0 <= ss <= 59:
            local_now = now.astimezone()
            cand_local = local_now.replace(hour=hh, minute=mm, second=ss, microsecond=0)
            if (cand_local - local_now).total_seconds() < -60:
                cand_local += datetime.timedelta(days=1)
            return _validate(cand_local.astimezone(datetime.timezone.utc), 'clock')

    return None, ''


def read_statusline_quota_reset(
    hroot: pathlib.Path,
    conv_id: str,
    model_name: str = '',
    now_utc: datetime.datetime | None = None,
    max_wait_minutes: int = 360,
) -> tuple[datetime.datetime | None, str]:
    now = now_utc or datetime.datetime.now(datetime.timezone.utc)
    max_sec = max(60, int(max_wait_minutes) * 60)
    status_dir = cfg_path('quota', 'status_dir', hroot / 'logs' / 'watchdogs')
    candidates = []
    if conv_id:
        candidates.append(status_dir / f'quota_{sanitize_conv_id(conv_id)}.json')
    candidates.append(status_dir / 'quota_status.json')

    for fp in candidates:
        if not fp.is_file():
            continue
        try:
            data = json.loads(fp.read_text(encoding='utf-8-sig'))
        except Exception:
            continue
        if not isinstance(data, dict):
            continue
        updated_dt = parse_iso_utc(str(data.get('updated_at', '')))
        if updated_dt and (now - updated_dt).total_seconds() > 21600:
            continue
        quota = data.get('quota')
        if not isinstance(quota, dict) or not quota:
            continue
        ml = (model_name or str(data.get('model', ''))).lower()
        is_3p = any(k in ml for k in ('claude', 'gpt', 'o1', 'o3', 'sonnet', 'opus'))
        order = ['3p-5h', 'gemini-5h', '3p-weekly', 'gemini-weekly'] if is_3p else ['gemini-5h', '3p-5h', 'gemini-weekly', '3p-weekly']
        # Prioritize exhausted buckets first, then preferred 5h bucket
        ordered_keys = [k for k in order if k in quota] + [k for k in quota.keys() if k not in order]
        exhausted = [
            k for k in ordered_keys
            if isinstance(quota.get(k), dict)
            and not quota[k].get('disabled')
            and isinstance(quota[k].get('remaining_fraction'), (int, float))
            and float(quota[k]['remaining_fraction']) <= 0.001
        ]
        pick_keys = exhausted + [k for k in ordered_keys if k not in exhausted]
        for k in pick_keys:
            b = quota.get(k)
            if not isinstance(b, dict) or b.get('disabled'):
                continue
            dt = parse_iso_utc(str(b.get('reset_time', '')))
            if dt is None and isinstance(b.get('reset_in_seconds'), (int, float)) and updated_dt is not None:
                dt = updated_dt + datetime.timedelta(seconds=int(b['reset_in_seconds']))
            if dt is None:
                continue
            delta = (dt - now).total_seconds()
            if delta < -60:
                continue
            if delta > max_sec:
                return None, 'exceeds_max_wait'
            if delta < 0:
                dt = now
            return dt, f'statusline:{k}'
    return None, ''


def quota_timer_path_for_conv(hroot: pathlib.Path, conv_id: str) -> pathlib.Path:
    tdir = cfg_path('quota', 'timer_dir', hroot / 'tmp' / 'quota_timers')
    name = f'{sanitize_conv_id(conv_id)}.json' if conv_id else 'default.json'
    return tdir / name


def write_quota_timer(
    hroot: pathlib.Path,
    conv_id: str,
    target_pid: int,
    reset_at: datetime.datetime | None,
    source: str,
    error_text: str,
    resume_prompt: str,
    buffer_seconds: int,
) -> bool:
    fp = quota_timer_path_for_conv(hroot, conv_id)
    try:
        fp.parent.mkdir(parents=True, exist_ok=True)
        now_utc = datetime.datetime.now(datetime.timezone.utc)
        payload = {
            'timer_id': 'quota-' + now_utc.strftime('%Y%m%d_%H%M%S'),
            'conversation_id': conv_id,
            'target_pid': int(target_pid or 0),
            'detected_at': now_utc.isoformat(),
            'buffer_seconds': int(buffer_seconds),
            'resume_prompt': resume_prompt,
            'source': source,
            'error_excerpt': str(error_text or '')[:300],
            'status': 'scheduled' if reset_at is not None else 'pending_probe',
        }
        if reset_at is not None:
            fire_at = reset_at + datetime.timedelta(seconds=int(buffer_seconds))
            payload['reset_at'] = reset_at.astimezone(datetime.timezone.utc).isoformat()
            payload['fire_at'] = fire_at.astimezone(datetime.timezone.utc).isoformat()
        tmp = fp.with_suffix(fp.suffix + f'.tmp.{os.getpid()}')
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding='utf-8')
        tmp.replace(fp)
        return True
    except Exception:
        return False


def handle_pre_invocation(payload: dict, ctx: dict, cstate: dict, hroot: pathlib.Path) -> dict:
    tokens = int(ctx.get('current_tokens', 0))
    cp_count = int(ctx.get('checkpoint_count', 0))
    steps = int(ctx.get('steps_since_compact', 0))
    cooldown = int(ctx.get('cooldown_remaining_seconds', 0))
    conv_id = str(payload.get('conversationId') or ctx.get('conversation_id', ''))

    # 1. Post-EOF compaction completed -> Step 2: remind model to break down & write brief .md plan
    pending_cp = cstate.get('pending_eof_breakdown_after_cp')
    if pending_cp is not None and cp_count > int(pending_cp):
        cstate.pop('pending_eof_breakdown_after_cp', None)
        clear_eof_signal(hroot, conv_id=conv_id)
        return make_system_msg(
            f'[EOF RECOVERY - STEP 2] Compaction after unexpected EOF is complete (now {tokens:,} tokens). '
            + BREAKDOWN_DIRECTIVE
        )

    # 2. Fresh EOF detected via transcript or watchdog eof_signal
    eof_key = ''
    if ctx.get('watchdog_eof_active'):
        eof_key = 'wd:' + str(ctx.get('watchdog_eof_id', ''))
    elif ctx.get('last_eof_step_idx', -1) >= 0:
        eof_key = f'tr:{cp_count}:{ctx["last_eof_step_idx"]}'

    if eof_key and cstate.get('last_eof_key') != eof_key:
        cstate['last_eof_key'] = eof_key
        if tokens < EOF_COMPACT_TOKENS:
            clear_eof_signal(hroot, conv_id=conv_id)
            return make_system_msg(
                f'[EOF RECOVERY - BREAKDOWN ONLY] Unexpected EOF detected at {tokens:,} tokens '
                f'(< {EOF_COMPACT_TOKENS:,}; do NOT compact). ' + BREAKDOWN_DIRECTIVE
            )
        elif cooldown == 0:
            already_notified = (cstate.get('pending_eof_breakdown_after_cp') == cp_count)
            cstate['pending_eof_breakdown_after_cp'] = cp_count
            clear_eof_signal(hroot, conv_id=conv_id)
            if already_notified:
                return {}
            return make_system_msg(
                f'[EOF RECOVERY - COMPACT THEN BREAKDOWN] Unexpected EOF detected at {tokens:,} tokens '
                f'(>= {EOF_COMPACT_TOKENS:,}). Step 1: Save current progress and immediately execute the '
                f'auto-compact skill, then end your turn. Step 2 (after compaction): '
                + BREAKDOWN_DIRECTIVE
            )

    # 3. Normal token bands (<warn silent; warn..trigger throttled advisory; >=trigger mandatory)
    wd_alive = bool(ctx.get('watchdog_heartbeat_present', False))
    active_wds = int(ctx.get('active_watchdogs_count', 0))
    if (
        tokens < WARN_TOKENS
        or cooldown > 0
        or compact_in_flight(hroot, conv_id=conv_id, watchdog_alive=wd_alive, active_watchdogs_count=active_wds)
    ):
        return {}

    if tokens >= TRIGGER_TOKENS:
        last_step = int(cstate.get('last_urgent_step', -999))
        if steps - last_step >= 2 or cstate.get('last_urgent_cp') != cp_count:
            cstate['last_urgent_step'] = steps
            cstate['last_urgent_cp'] = cp_count
            return make_system_msg(
                f'[AUTO-COMPACT MANDATORY] Context reached {tokens:,} tokens (>= {TRIGGER_TOKENS:,} hard limit). '
                'Finish the current atomic write, update your disk checkpoint, immediately run the auto-compact '
                'skill, and end your turn.'
            )
        return {}

    # warn <= tokens < trigger
    last_warn_step = int(cstate.get('last_warn_step', -999))
    if steps - last_warn_step >= 8 or cstate.get('last_warn_cp') != cp_count:
        cstate['last_warn_step'] = steps
        cstate['last_warn_cp'] = cp_count
        return make_system_msg(
            f'[AUTO-COMPACT ADVISORY] Context is {tokens:,} tokens ({WARN_TOKENS:,}-{TRIGGER_TOKENS:,} band). '
            'Complete the current milestone, persist checkpoint, then run the auto-compact skill.'
        )
    return {}


def handle_stop(payload: dict, ctx: dict, cstate: dict, hroot: pathlib.Path, caller_agy_pid: int = 0) -> dict:
    conv_id = str(payload.get('conversationId') or ctx.get('conversation_id', ''))
    tpath = str(payload.get('transcriptPath') or ctx.get('transcript_path', ''))
    target_pid = int(caller_agy_pid or ctx.get('target_agy_pid', 0) or 0)
    active_wds = int(ctx.get('active_watchdogs_count', 0))
    wd_alive = bool(
        ctx.get('watchdog_heartbeat_present', False)
        or (ctx.get('watchdog_any_live', False) and target_pid > 0)
    )

    # If a compact request for THIS conversation is queued, prune if stale; else stamp dispatch_ready=True + target_pid
    prune_stale_compact_request(hroot, conv_id=conv_id, watchdog_alive=wd_alive, active_watchdogs_count=active_wds)
    req_file = find_compact_request_for_conv(hroot, conv_id=conv_id, active_watchdogs_count=active_wds)
    if req_file and req_file.is_file():
        if os.environ.get('AUTO_COMPACT_HOOK_DRY_RUN') != '1':
            ok = mark_compact_request_ready(
                hroot, conv_id=conv_id, target_pid=target_pid, active_watchdogs_count=active_wds
            )
            trace_log(
                hroot,
                f'Stop saw {req_file.name} (conv={conv_id} target_pid={target_pid}) -> '
                f'mark_compact_request_ready={ok} watchdog_alive={wd_alive}',
            )
        else:
            mark_compact_request_ready(
                hroot, conv_id=conv_id, target_pid=target_pid, active_watchdogs_count=active_wds
            )
            cstate['dry_run_dispatched_pending'] = True
        return {'decision': 'allow'}
    if compact_processing_active(hroot, conv_id=conv_id):
        trace_log(hroot, f'Stop saw compact_processing_active (conv={conv_id}) -> allow')
        return {'decision': 'allow'}

    tokens = int(ctx.get('current_tokens', 0))
    cp_count = int(ctx.get('checkpoint_count', 0))
    cooldown = int(ctx.get('cooldown_remaining_seconds', 0))
    term_reason = str(payload.get('terminationReason', ''))
    err_text = str(payload.get('error', ''))
    cont_active = bool(payload.get('continuationActive', False))
    model_name = str(payload.get('modelName', ''))

    # 0. 5-hour quota exhaustion pause on Stop -> schedule non-blocking reset_time + buffer resume timer
    if QUOTA_RESUME_ENABLED and term_reason == 'ERROR' and bool(QUOTA_EXHAUSTED_RE.search(err_text)):
        quota_key = f'quota:{cp_count}:{ctx.get("total_steps", 0)}'
        if cstate.get('last_stop_quota_key') != quota_key:
            cstate['last_stop_quota_key'] = quota_key
            now_utc = datetime.datetime.now(datetime.timezone.utc)
            reset_at, src_tag = parse_quota_reset_time(
                err_text, now_utc=now_utc, max_wait_minutes=QUOTA_MAX_WAIT_MINUTES
            )
            if reset_at is None and src_tag != 'exceeds_max_wait':
                reset_at, src_tag = read_statusline_quota_reset(
                    hroot, conv_id=conv_id, model_name=model_name,
                    now_utc=now_utc, max_wait_minutes=QUOTA_MAX_WAIT_MINUTES,
                )
            if src_tag == 'exceeds_max_wait':
                trace_log(
                    hroot,
                    f'Stop quota exhausted (conv={conv_id}) but reset exceeds max_wait_minutes={QUOTA_MAX_WAIT_MINUTES}; skipping timer',
                )
            else:
                src_label = f'stop_hook_{src_tag}' if src_tag else 'stop_hook_pending_probe'
                ok = write_quota_timer(
                    hroot,
                    conv_id=conv_id,
                    target_pid=target_pid,
                    reset_at=reset_at,
                    source=src_label,
                    error_text=err_text,
                    resume_prompt=QUOTA_RESUME_PROMPT,
                    buffer_seconds=QUOTA_BUFFER_SECONDS,
                )
                trace_log(
                    hroot,
                    f'Stop quota exhausted (conv={conv_id} target_pid={target_pid} src={src_label} '
                    f'reset_at={reset_at.isoformat() if reset_at else "pending_probe"}) -> write_quota_timer={ok}',
                )
        return {'decision': 'allow'}

    # 1. Terminal EOF error on Stop
    is_eof_stop = (term_reason == 'ERROR' and bool(EOF_RE.search(err_text)))
    if is_eof_stop:
        eof_key = f'stop:{cp_count}:{ctx.get("total_steps", 0)}'
        if cstate.get('last_stop_eof_key') != eof_key:
            cstate['last_stop_eof_key'] = eof_key
            if tokens < EOF_COMPACT_TOKENS:
                if not cont_active:
                    clear_eof_signal(hroot, conv_id=conv_id)
                    return {
                        'decision': 'continue',
                        'reason': (
                            f'[EOF RECOVERY - BREAKDOWN ONLY] Turn ended with unexpected EOF at {tokens:,} tokens '
                            f'(< {EOF_COMPACT_TOKENS:,}; skip compaction). ' + BREAKDOWN_DIRECTIVE
                        ),
                    }
            elif cooldown == 0:
                cstate['pending_eof_breakdown_after_cp'] = cp_count
                clear_eof_signal(hroot, conv_id=conv_id)
                if os.environ.get('AUTO_COMPACT_HOOK_DRY_RUN') != '1':
                    ok = write_ready_compact_request(
                        hroot,
                        conv_id,
                        tpath,
                        tokens,
                        'EOF stop hook (>=150k)',
                        EOF_RESUME_PROMPT,
                        target_pid=target_pid,
                    )
                    trace_log(
                        hroot,
                        f'Stop EOF >=150k (conv={conv_id} target_pid={target_pid}) -> write_ready_compact_request={ok}',
                    )
                else:
                    cstate['dry_run_spawned_compact'] = {
                        'at': datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        'tokens': tokens,
                        'target_pid': target_pid,
                        'resume_prompt': EOF_RESUME_PROMPT,
                    }
                return {'decision': 'allow'}

    # 2. Option A hard guardrail: >= trigger limit and agent stopped normally without compacting
    if (
        term_reason == 'NO_TOOL_CALL'
        and tokens >= TRIGGER_TOKENS
        and cooldown == 0
        and not cont_active
        and cstate.get('last_stop_pullback_cp') != cp_count
    ):
        cstate['last_stop_pullback_cp'] = cp_count
        return {
            'decision': 'continue',
            'reason': (
                f'[AUTO-COMPACT MANDATORY GUARD] Context is {tokens:,} tokens (>= {TRIGGER_TOKENS:,} hard limit) '
                'and compaction was not executed before ending the turn. Persist any pending state to a disk '
                'checkpoint and execute the auto-compact skill now, then end your turn.'
            ),
        }

    return {'decision': 'allow'}


def main():
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
        event = str(payload.get('hookEventName', ''))
        conv_id = str(payload.get('conversationId', ''))
        tpath = str(payload.get('transcriptPath', ''))

        chk = load_check_module()
        caller_agy_pid = int(chk.find_ancestor_agy_pid() or 0)
        if conv_id and caller_agy_pid > 0:
            persist_conv_binding(HARNESS_ROOT, conv_id, caller_agy_pid)

        ctx = chk.analyze_context(
            conversation_id=conv_id,
            transcript=tpath,
            warn_tokens=WARN_TOKENS,
            trigger_tokens=TRIGGER_TOKENS,
            eof_compact_tokens=EOF_COMPACT_TOKENS,
            cooldown_seconds=COOLDOWN_SECONDS,
            harness_root=str(HARNESS_ROOT),
        )
        if not ctx.get('ok'):
            print('{}')
            return

        effective_conv = conv_id or str(ctx.get('conversation_id', ''))
        if effective_conv and caller_agy_pid > 0 and effective_conv != conv_id:
            persist_conv_binding(HARNESS_ROOT, effective_conv, caller_agy_pid)

        state_file = cfg_path('hooks', 'state_file', HARNESS_ROOT / 'logs' / 'hook_state.json')
        all_state = load_state(state_file)
        cid_key = effective_conv or 'default'
        cstate = all_state.get(cid_key, {})

        if event == 'PreInvocation':
            out = handle_pre_invocation(payload, ctx, cstate, HARNESS_ROOT)
        elif event == 'Stop':
            out = handle_stop(payload, ctx, cstate, HARNESS_ROOT, caller_agy_pid=caller_agy_pid)
        else:
            out = {}

        all_state[cid_key] = cstate
        save_state(state_file, all_state)
        trace_log(
            HARNESS_ROOT,
            f'event={event} conv={cid_key} agy_pid={caller_agy_pid} tokens={ctx.get("current_tokens")} '
            f'term={payload.get("terminationReason", "")} out={json.dumps(out, ensure_ascii=False)}',
        )
        print(json.dumps(out, ensure_ascii=False))
    except Exception as exc:
        trace_log(HARNESS_ROOT, f'ERROR {type(exc).__name__}: {exc}')
        # Always fail open so hook never blocks Antigravity
        print('{}')


if __name__ == '__main__':
    main()
