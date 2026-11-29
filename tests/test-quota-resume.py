#!/usr/bin/env python3
"""Unit tests for 5-hour quota auto-resume hook, reset time parser, and /statusline bridge."""
from __future__ import annotations

import datetime
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
HOOK_SCRIPT = REPO_ROOT / 'scripts' / 'hooks' / 'auto-compact-hook.py'
STATUSLINE_SCRIPT = REPO_ROOT / 'scripts' / 'statusline' / 'quota-statusline.py'

passed = 0
failed = 0


def check(cond: bool, msg: str) -> None:
    global passed, failed
    if cond:
        passed += 1
        print(f'[PASS] {msg}')
    else:
        failed += 1
        print(f'[FAIL] {msg}')


def run_hook(payload: dict, env: dict) -> dict:
    proc = subprocess.run(
        [sys.executable, '-B', str(HOOK_SCRIPT)],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        env=env,
        timeout=15,
    )
    if proc.returncode != 0:
        raise RuntimeError(f'hook exited {proc.returncode}: {proc.stderr}')
    return json.loads(proc.stdout.strip() or '{}')


def main() -> int:
    spec = importlib.util.spec_from_file_location('hook_mod', HOOK_SCRIPT)
    hook_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hook_mod)

    now = datetime.datetime(2026, 11, 29, 15, 0, 0, tzinfo=datetime.timezone.utc)

    # T1: Parser tests across ISO, seconds, relative EN/ZH, clock, and weekly cap guard
    dt_iso, tag_iso = hook_mod.parse_quota_reset_time('RESOURCE_EXHAUSTED resetTime: 2026-11-29T17:30:00Z', now_utc=now)
    check(dt_iso == datetime.datetime(2026, 11, 29, 17, 30, 0, tzinfo=datetime.timezone.utc) and tag_iso == 'iso', 'T1a: ISO-8601 UTC reset timestamp parsed')

    dt_sec, tag_sec = hook_mod.parse_quota_reset_time('quota error reset_in_seconds=5400', now_utc=now)
    check(dt_sec == now + datetime.timedelta(seconds=5400) and tag_sec == 'seconds', 'T1b: reset_in_seconds parsed')

    dt_en, tag_en = hook_mod.parse_quota_reset_time('5-hour limit reached, resets in 2h 15m 30s', now_utc=now)
    check(dt_en == now + datetime.timedelta(hours=2, minutes=15, seconds=30) and tag_en == 'relative', 'T1c: English relative countdown parsed')

    dt_zh, tag_zh = hook_mod.parse_quota_reset_time('已达5小时限额，2小时15分钟后重置', now_utc=now)
    check(dt_zh == now + datetime.timedelta(hours=2, minutes=15) and tag_zh == 'relative', 'T1d: Chinese relative countdown parsed')

    dt_wk, tag_wk = hook_mod.parse_quota_reset_time('weekly limit reached, resets in 144h', now_utc=now, max_wait_minutes=360)
    check(dt_wk is None and tag_wk == 'exceeds_max_wait', 'T1e: 144h weekly cap cleanly rejected as exceeds_max_wait')

    real_usage_sample = (
        'GEMINI MODELS\n'
        '  Weekly Limit Remaining\n'
        '    [====] 42.88%\n'
        '    Refreshes in 3d 15h 22m\n'
        '  Five Hour Limit Remaining\n'
        '    [==] 0.00%\n'
        '    Refreshes in 1h 52m\n'
    )
    dt_u5, tag_u5 = hook_mod.parse_quota_reset_time(real_usage_sample, now_utc=now, max_wait_minutes=360)
    check(dt_u5 == now + datetime.timedelta(hours=1, minutes=52) and tag_u5 == 'five_hour_relative', 'T1f: real /usage layout skips Weekly (3d 15h 22m) and extracts Five Hour (1h 52m)')

    with tempfile.TemporaryDirectory(prefix='agy_quota_test_') as td:
        root = pathlib.Path(td)
        (root / 'logs' / 'watchdogs').mkdir(parents=True, exist_ok=True)
        (root / 'tmp' / 'quota_timers').mkdir(parents=True, exist_ok=True)

        conv_a = '11111111-aaaa-4aaa-8aaa-111111111111'
        conv_b = '22222222-bbbb-4bbb-8bbb-222222222222'
        tr_a = root / 'tr_a.jsonl'
        tr_b = root / 'tr_b.jsonl'
        tr_a.write_text('{"type":"USER_INPUT","content":"long task"}\n', encoding='utf-8')
        tr_b.write_text('{"type":"USER_INPUT","content":"task b"}\n', encoding='utf-8')

        # T2: Official /statusline bridge persists structured JSON without any visual/OCR step
        sl_reset = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=95)).replace(microsecond=0)
        sl_payload = {
            'session_id': conv_b,
            'model': {'id': 'gemini-4-neon-high', 'display_name': 'Gemini 4'},
            'context_window': {'used_percentage': 42, 'context_window_size': 1048576},
            'quota': {
                'gemini-5h': {
                    'remaining_fraction': 0.0,
                    'reset_time': sl_reset.isoformat(),
                    'reset_in_seconds': 5700,
                }
            },
        }
        sl_env = os.environ.copy()
        sl_env['AGY_QUOTA_STATUS_DIR'] = str(root / 'logs' / 'watchdogs')
        sl_proc = subprocess.run(
            [sys.executable, '-B', str(STATUSLINE_SCRIPT)],
            input=json.dumps(sl_payload),
            text=True,
            capture_output=True,
            env=sl_env,
            timeout=10,
        )
        q_file_b = root / 'logs' / 'watchdogs' / f'quota_{conv_b}.json'
        check(sl_proc.returncode == 0 and q_file_b.is_file() and 'gemini-5h 0%' in sl_proc.stdout, 'T2: /statusline bridge persisted quota JSON and printed compact status line')

        base_env = os.environ.copy()
        base_env['GEMINI_HARNESS_ROOT'] = str(root)
        base_env['AGY_QUOTA_BUFFER_SECONDS'] = '120'
        base_env['AGY_QUOTA_RESUME_PROMPT'] = 'continue the current work'

        # T3: Stop hook with ERROR + RESOURCE_EXHAUSTED + reset timestamp -> schedules reset_at + 120s
        err_reset = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=60)).replace(microsecond=0)
        out_a = run_hook({
            'hookEventName': 'Stop',
            'conversationId': conv_a,
            'transcriptPath': str(tr_a),
            'terminationReason': 'ERROR',
            'error': f'RESOURCE_EXHAUSTED: 5-hour quota limit reached, resets at {err_reset.isoformat()}',
        }, base_env)
        timer_a = root / 'tmp' / 'quota_timers' / f'{conv_a}.json'
        t_a = json.loads(timer_a.read_text(encoding='utf-8')) if timer_a.is_file() else {}
        diff_a = (hook_mod.parse_iso_utc(t_a.get('fire_at', '')) - hook_mod.parse_iso_utc(t_a.get('reset_at', ''))).total_seconds() if t_a.get('fire_at') else -1
        check(out_a.get('decision') == 'allow' and t_a.get('status') == 'scheduled' and diff_a == 120 and t_a.get('resume_prompt') == 'continue the current work',
              'T3: Stop hook parsed error reset time and scheduled fire_at = reset_at + 120s with exact prompt')

        # T4: Stop hook with quota error (no timestamp in error) pulls exact reset_time from /statusline JSON
        out_b = run_hook({
            'hookEventName': 'Stop',
            'conversationId': conv_b,
            'transcriptPath': str(tr_b),
            'terminationReason': 'ERROR',
            'error': 'HTTP 429 RESOURCE_EXHAUSTED: quota exhausted',
        }, base_env)
        timer_b = root / 'tmp' / 'quota_timers' / f'{conv_b}.json'
        t_b = json.loads(timer_b.read_text(encoding='utf-8')) if timer_b.is_file() else {}
        diff_b = (hook_mod.parse_iso_utc(t_b.get('fire_at', '')) - hook_mod.parse_iso_utc(t_b.get('reset_at', ''))).total_seconds() if t_b.get('fire_at') else -1
        check(out_b.get('decision') == 'allow' and t_b.get('status') == 'scheduled' and 'statusline:gemini-5h' in t_b.get('source', '') and diff_b == 120,
              'T4: Stop hook pulled exact reset_time from /statusline JSON cache and scheduled +120s')

        # T5: Stop hook with quota error and NO error/statusline timestamp writes pending_probe for watchdog
        conv_c = '33333333-cccc-4ccc-8ccc-333333333333'
        tr_c = root / 'tr_c.jsonl'
        tr_c.write_text('{"type":"USER_INPUT","content":"task c"}\n', encoding='utf-8')
        (root / 'logs' / 'watchdogs' / 'quota_status.json').unlink(missing_ok=True)
        run_hook({
            'hookEventName': 'Stop',
            'conversationId': conv_c,
            'transcriptPath': str(tr_c),
            'terminationReason': 'ERROR',
            'error': 'RESOURCE_EXHAUSTED: 5-hour usage limit reached',
        }, base_env)
        timer_c = root / 'tmp' / 'quota_timers' / f'{conv_c}.json'
        t_c = json.loads(timer_c.read_text(encoding='utf-8')) if timer_c.is_file() else {}
        check(t_c.get('status') == 'pending_probe', 'T5: Stop hook without reset time wrote status=pending_probe for watchdog console probe')

        # T6: Normal completion (NO_TOOL_CALL) NEVER schedules a quota timer even if error field mentions quota
        conv_d = '44444444-dddd-4ddd-8ddd-444444444444'
        tr_d = root / 'tr_d.jsonl'
        tr_d.write_text('{"type":"USER_INPUT","content":"done"}\n', encoding='utf-8')
        run_hook({
            'hookEventName': 'Stop',
            'conversationId': conv_d,
            'transcriptPath': str(tr_d),
            'terminationReason': 'NO_TOOL_CALL',
            'error': '',
        }, base_env)
        check(not (root / 'tmp' / 'quota_timers' / f'{conv_d}.json').exists(), 'T6: normal NO_TOOL_CALL completion does NOT schedule quota timer')

    print(f'=== QUOTA RESUME HOOK TESTS SUMMARY: PASS={passed} FAIL={failed} ===')
    return 1 if failed > 0 else 0


if __name__ == '__main__':
    raise SystemExit(main())
