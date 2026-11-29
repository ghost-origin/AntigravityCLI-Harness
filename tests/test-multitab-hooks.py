import datetime
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PY = sys.executable
HOOK = str(REPO_ROOT / 'scripts' / 'hooks' / 'auto-compact-hook.py')
CHECK = str(REPO_ROOT / 'scripts' / 'hooks' / 'check-context.py')

passed = 0
failed = 0


def check(cond: bool, msg: str):
    global passed, failed
    if cond:
        passed += 1
        print(f'[PASS] {msg}')
    else:
        failed += 1
        print(f'[FAIL] {msg}')


def write_transcript(path: pathlib.Path, tokens: int, checkpoints: int = 0, eof_error: bool = False):
    lines = []
    for i in range(checkpoints):
        lines.append(json.dumps({'type': 'CHECKPOINT', 'created_at': f'2026-11-24T00:0{i}:00Z'}))
    lines.append(json.dumps({
        'type': 'PLANNER_RESPONSE',
        'input_tokens': tokens,
        'cache_read_tokens': 0,
        'output_tokens': 200,
        'created_at': '2026-11-24T01:00:00Z',
    }))
    if eof_error:
        lines.append(json.dumps({
            'type': 'ERROR_MESSAGE',
            'error': 'stream reading error: unexpected EOF',
            'created_at': '2026-11-24T01:01:00Z',
        }))
    path.write_text('\n'.join(lines) + '\n', encoding='utf-8')


def run_hook(payload: dict, hroot: pathlib.Path, dry_run: bool = False) -> dict:
    env = os.environ.copy()
    env['GEMINI_HARNESS_ROOT'] = str(hroot)
    env['AUTO_COMPACT_HOOK_DRY_RUN'] = '1' if dry_run else '0'
    proc = subprocess.run(
        [PY, '-B', HOOK],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        env=env,
        check=True,
    )
    return json.loads(proc.stdout.strip() or '{}')


def run_check(conv_id: str, tpath: pathlib.Path, hroot: pathlib.Path) -> dict:
    proc = subprocess.run(
        [PY, '-B', CHECK, '--conversation-id', conv_id, '--transcript', str(tpath), '--harness-root', str(hroot)],
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(proc.stdout.strip())


def main():
    tmp = pathlib.Path(tempfile.mkdtemp(prefix='multitab_hook_test_'))
    try:
        hroot = tmp / 'harness'
        for sub in ('logs/watchdogs', 'tmp/compact_requests', 'tmp/eof_signals'):
            (hroot / sub).mkdir(parents=True, exist_ok=True)

        tr_a = tmp / 'tr_a.jsonl'
        tr_b = tmp / 'tr_b.jsonl'
        now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()

        # Register two live watchdogs (current test PID simulates live process)
        (hroot / 'logs' / 'watchdogs' / 'wd_101.json').write_text(json.dumps({
            'pid': os.getpid(),
            'agy_pid': 55501,
            'conversation_id': 'conv-alpha',
            'heartbeat_at': now_iso,
        }), encoding='utf-8')
        (hroot / 'logs' / 'watchdogs' / 'wd_102.json').write_text(json.dumps({
            'pid': 999999,
            'agy_pid': 55502,
            'conversation_id': 'conv-beta',
            'heartbeat_at': now_iso,
        }), encoding='utf-8')

        # T1: Per-conv watchdog discovery in check-context.py
        write_transcript(tr_a, 120000)
        write_transcript(tr_b, 120000)
        ctx_a = run_check('conv-alpha', tr_a, hroot)
        ctx_b = run_check('conv-beta', tr_b, hroot)
        check(
            ctx_a['watchdog_heartbeat_present'] is True and ctx_a['target_agy_pid'] == 55501,
            'T1a: conv-alpha resolves its own live watchdog and target_agy_pid=55501',
        )
        check(
            ctx_b['watchdog_heartbeat_present'] is False and ctx_b['watchdog_status'] == 'other_conversation_only',
            'T1b: conv-beta does NOT inherit conv-alpha watchdog when its own watchdog is dead',
        )

        # T2: Legacy compact_request.json belonging to conv-alpha MUST NOT be stamped by conv-beta Stop
        write_transcript(tr_a, 460000)
        write_transcript(tr_b, 460000)
        legacy_req = hroot / 'tmp' / 'compact_request.json'
        legacy_req.write_text(json.dumps({
            'request_id': 'req-alpha-legacy',
            'conversation_id': 'conv-alpha',
            'command': '/compact',
            'created_at': now_iso,
        }), encoding='utf-8')

        out_b_pre = run_hook({'hookEventName': 'PreInvocation', 'conversationId': 'conv-beta', 'transcriptPath': str(tr_b)}, hroot)
        msg_b = out_b_pre.get('injectSteps', [{}])[0].get('systemMessage', {}).get('systemMessage', '')
        check('AUTO-COMPACT MANDATORY' in msg_b, 'T2a: conv-beta PreInvocation is NOT silenced by conv-alpha pending request')

        out_b_stop = run_hook({
            'hookEventName': 'Stop', 'conversationId': 'conv-beta', 'transcriptPath': str(tr_b),
            'terminationReason': 'NO_TOOL_CALL', 'continuationActive': False,
        }, hroot)
        req_after_b = json.loads(legacy_req.read_text(encoding='utf-8'))
        check(
            req_after_b.get('dispatch_ready') is not True and out_b_stop.get('decision') == 'continue',
            'T2b: conv-beta Stop MUST NOT stamp dispatch_ready on conv-alpha legacy compact_request.json',
        )

        out_a_stop = run_hook({
            'hookEventName': 'Stop', 'conversationId': 'conv-alpha', 'transcriptPath': str(tr_a),
            'terminationReason': 'NO_TOOL_CALL', 'continuationActive': False,
        }, hroot)
        req_after_a = json.loads(legacy_req.read_text(encoding='utf-8'))
        check(
            out_a_stop.get('decision') == 'allow'
            and req_after_a.get('dispatch_ready') is True
            and req_after_a.get('target_pid') == 55501,
            'T2c: conv-alpha Stop stamps dispatch_ready=True and target_pid=55501 on its own legacy request',
        )
        legacy_req.unlink()

        # T3: Concurrent EOF >=150k on both conv-alpha and conv-beta write isolated per-conv request files
        write_transcript(tr_a, 210000)
        write_transcript(tr_b, 220000)
        run_hook({
            'hookEventName': 'Stop', 'conversationId': 'conv-alpha', 'transcriptPath': str(tr_a),
            'terminationReason': 'ERROR', 'error': 'stream reading error: unexpected EOF',
        }, hroot, dry_run=False)
        run_hook({
            'hookEventName': 'Stop', 'conversationId': 'conv-beta', 'transcriptPath': str(tr_b),
            'terminationReason': 'ERROR', 'error': 'stream reading error: unexpected EOF',
        }, hroot, dry_run=False)
        ra = hroot / 'tmp' / 'compact_requests' / 'conv-alpha.json'
        rb = hroot / 'tmp' / 'compact_requests' / 'conv-beta.json'
        check(
            ra.is_file() and rb.is_file()
            and json.loads(ra.read_text(encoding='utf-8'))['conversation_id'] == 'conv-alpha'
            and json.loads(rb.read_text(encoding='utf-8'))['conversation_id'] == 'conv-beta',
            'T3: concurrent EOF >=150k writes separate compact_requests/<conv>.json without overwriting',
        )
        ra.unlink()
        rb.unlink()

        # T4: Per-conversation EOF signal isolation (conv-beta clearing EOF leaves conv-alpha intact)
        (hroot / 'tmp' / 'eof_signals' / 'conv-alpha.json').write_text(json.dumps({
            'signal_id': 'eof-a1', 'conversation_id': 'conv-alpha', 'detected_at': now_iso,
        }), encoding='utf-8')
        (hroot / 'tmp' / 'eof_signals' / 'conv-beta.json').write_text(json.dumps({
            'signal_id': 'eof-b1', 'conversation_id': 'conv-beta', 'detected_at': now_iso,
        }), encoding='utf-8')
        write_transcript(tr_b, 90000)
        out_b_eof = run_hook({'hookEventName': 'PreInvocation', 'conversationId': 'conv-beta', 'transcriptPath': str(tr_b)}, hroot)
        check(
            'BREAKDOWN ONLY' in out_b_eof.get('injectSteps', [{}])[0].get('systemMessage', {}).get('systemMessage', '')
            and not (hroot / 'tmp' / 'eof_signals' / 'conv-beta.json').exists()
            and (hroot / 'tmp' / 'eof_signals' / 'conv-alpha.json').is_file(),
            'T4: conv-beta consumes & clears ONLY its own EOF signal, leaving conv-alpha signal intact',
        )

        # T5: Per-conversation cooldown isolation
        (hroot / 'logs' / 'auto_compact_state.json').write_text(json.dumps({
            'last_compact_at': now_iso,
            'last_conversation_id': 'conv-alpha',
            'conversations': {'conv-alpha': {'last_compact_at': now_iso}},
        }), encoding='utf-8')
        c_a = run_check('conv-alpha', tr_a, hroot)
        c_b = run_check('conv-beta', tr_b, hroot)
        check(
            c_a['cooldown_remaining_seconds'] > 0 and c_b['cooldown_remaining_seconds'] == 0,
            'T5: conv-alpha cooldown does NOT block conv-beta',
        )

        # T6: Duplicate EOF banner suppression (wd signal then transcript error in same checkpoint)
        write_transcript(tr_a, 200000, checkpoints=1, eof_error=True)
        (hroot / 'logs' / 'auto_compact_state.json').unlink()
        out_dup1 = run_hook({'hookEventName': 'PreInvocation', 'conversationId': 'conv-gamma', 'transcriptPath': str(tr_a)}, hroot)
        out_dup2 = run_hook({'hookEventName': 'PreInvocation', 'conversationId': 'conv-gamma', 'transcriptPath': str(tr_a)}, hroot)
        check(
            'COMPACT THEN BREAKDOWN' in out_dup1.get('injectSteps', [{}])[0].get('systemMessage', {}).get('systemMessage', '')
            and out_dup2 == {},
            'T6: EOF >=150k banner does not double-fire within the same checkpoint',
        )

        print(f'=== MULTITAB HOOK TESTS SUMMARY: PASS={passed} FAIL={failed} ===')
        if failed > 0:
            sys.exit(1)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    main()
