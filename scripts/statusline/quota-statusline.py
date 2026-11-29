#!/usr/bin/env python3
"""Antigravity CLI /statusline telemetry bridge.

Reads the official Antigravity CLI statusLine JSON payload from stdin,
atomically persists quota reset metadata to logs/watchdogs/quota_status.json
(and per-session quota_<conv_id>.json when available) for watchdog/hook use,
and prints a concise status line on stdout.
"""
from __future__ import annotations

import datetime
import json
import os
import pathlib
import re
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
CFG_DIR = REPO_ROOT / 'Config'
if str(CFG_DIR) not in sys.path:
    sys.path.insert(0, str(CFG_DIR))

try:
    import config_loader as _cfg_loader
    HARNESS_CFG = _cfg_loader.load_config(str(REPO_ROOT))
except Exception:
    HARNESS_CFG = {}


def sanitize_id(raw: str) -> str:
    return re.sub(r'[^0-9A-Za-z._-]+', '_', str(raw or '').strip())


def resolve_status_dir() -> pathlib.Path:
    env_dir = os.environ.get('AGY_QUOTA_STATUS_DIR', '').strip()
    if env_dir:
        return pathlib.Path(env_dir)
    v = HARNESS_CFG.get('quota', {}).get('status_dir', '')
    return pathlib.Path(v) if v else (REPO_ROOT / 'logs' / 'watchdogs')


def pick_primary_5h_bucket(quota: dict, model_id: str) -> tuple[str, dict | None]:
    if not isinstance(quota, dict) or not quota:
        return '', None
    ml = (model_id or '').lower()
    is_3p = any(k in ml for k in ('claude', 'gpt', 'o1', 'o3', 'sonnet', 'opus'))
    preferred = ['3p-5h', 'gemini-5h'] if is_3p else ['gemini-5h', '3p-5h']
    for key in preferred:
        val = quota.get(key)
        if isinstance(val, dict) and not val.get('disabled'):
            return key, val
    for key, val in quota.items():
        if isinstance(val, dict) and not val.get('disabled') and '5h' in key.lower():
            return key, val
    for key, val in quota.items():
        if isinstance(val, dict) and not val.get('disabled'):
            return key, val
    return '', None


def format_duration(seconds: int) -> str:
    if seconds <= 0:
        return '0m'
    h = seconds // 3600
    m = (seconds % 3600) // 60
    if h > 0:
        return f'{h}h{m:02d}m'
    return f'{m}m'


def atomic_write_json(path: pathlib.Path, obj: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(path.suffix + f'.tmp.{os.getpid()}')
        tmp.write_text(json.dumps(obj, ensure_ascii=False, indent=2), encoding='utf-8')
        tmp.replace(path)
    except Exception:
        pass


def main() -> int:
    raw = sys.stdin.read().strip()
    if not raw:
        return 0
    try:
        payload = json.loads(raw)
    except Exception:
        return 0
    if not isinstance(payload, dict):
        return 0

    now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()
    conv_id = str(
        payload.get('conversation_id')
        or payload.get('conversationId')
        or payload.get('session_id')
        or payload.get('sessionId')
        or ''
    ).strip()

    model_obj = payload.get('model')
    if isinstance(model_obj, dict):
        model_id = str(model_obj.get('id') or model_obj.get('name') or '')
        model_label = str(model_obj.get('display_name') or model_id or '')
    else:
        model_id = str(model_obj or payload.get('modelName') or '')
        model_label = model_id

    quota = payload.get('quota') if isinstance(payload.get('quota'), dict) else {}
    ctx = payload.get('context_window') if isinstance(payload.get('context_window'), dict) else {}

    snapshot = {
        'updated_at': now_iso,
        'conversation_id': conv_id,
        'model': model_id,
        'quota': quota,
        'context_window': {
            'used_percentage': ctx.get('used_percentage'),
            'context_window_size': ctx.get('context_window_size'),
        },
    }
    status_dir = resolve_status_dir()
    atomic_write_json(status_dir / 'quota_status.json', snapshot)
    if conv_id:
        atomic_write_json(status_dir / f'quota_{sanitize_id(conv_id)}.json', snapshot)

    parts = []
    if model_label:
        parts.append(model_label)
    used_pct = ctx.get('used_percentage')
    if isinstance(used_pct, (int, float)):
        parts.append(f'ctx {used_pct:.0f}%')
    bname, bucket = pick_primary_5h_bucket(quota, model_id)
    if isinstance(bucket, dict):
        rem = bucket.get('remaining_fraction')
        rem_s = f'{rem * 100:.0f}%' if isinstance(rem, (int, float)) else '?'
        reset_sec = bucket.get('reset_in_seconds')
        if isinstance(reset_sec, (int, float)) and reset_sec > 0:
            parts.append(f'{bname} {rem_s} ({format_duration(int(reset_sec))})')
        else:
            parts.append(f'{bname} {rem_s}')
    if parts:
        print(' | '.join(parts))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
