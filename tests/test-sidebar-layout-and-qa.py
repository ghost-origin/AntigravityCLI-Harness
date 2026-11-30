import json
import pathlib
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SIDEBAR_DIR = REPO_ROOT / 'scripts' / 'sidebar'
sys.path.insert(0, str(SIDEBAR_DIR))

import console_qa_sync as cqs  # noqa: E402
import sidebar_server as ss  # noqa: E402
import transcript_watcher as tw  # noqa: E402
import window_docker as wd  # noqa: E402


class TestWindowDockerLayouts(unittest.TestCase):
    def test_default_layout_is_right(self):
        docker = wd.WindowDocker()
        self.assertEqual(docker.layout, 'right')

    def test_initial_rects_top_and_right(self):
        work = (0, 0, 1920, 1040)
        term = (200, 320, 1100, 920)

        t_r, s_r = wd.compute_initial_rects(term, work, is_zoomed=False, ratio=0.38, layout='right')
        self.assertEqual(t_r[2], s_r[0])
        self.assertEqual(t_r[1], s_r[1])
        self.assertEqual(t_r[3], s_r[3])

        t_t, s_t = wd.compute_initial_rects(term, work, is_zoomed=False, layout='top', top_ratio=0.40)
        self.assertEqual(s_t[0], t_t[0])
        self.assertEqual(s_t[2], t_t[2])
        self.assertEqual(s_t[3], t_t[1])
        self.assertGreaterEqual(s_t[1], work[1])
        self.assertLessEqual(t_t[3], work[3])

        tz, sz = wd.compute_initial_rects(term, work, is_zoomed=True, layout='top', top_ratio=0.40)
        self.assertEqual(sz[0], work[0])
        self.assertEqual(sz[1], work[1])
        self.assertEqual(sz[2], work[2])
        self.assertEqual(sz[3], tz[1])
        self.assertEqual(tz[3], work[3])

    def test_layout_switch_roundtrip_preserves_bounding_box(self):
        work = (0, 0, 1920, 1040)
        cur_t = (100, 100, 900, 800)
        cur_s = (900, 100, 1400, 800)

        top_t, top_s = wd.compute_layout_switch_rects(cur_t, cur_s, work, target_layout='top')
        self.assertEqual(top_s[0], 100)
        self.assertEqual(top_s[1], 100)
        self.assertEqual(top_s[2], 1400)
        self.assertEqual(top_s[3], top_t[1])
        self.assertEqual(top_t[0], 100)
        self.assertEqual(top_t[2], 1400)
        self.assertEqual(top_t[3], 800)
        self.assertGreaterEqual(top_s[3] - top_s[1], wd.MIN_SIDEBAR_H)
        self.assertGreaterEqual(top_t[3] - top_t[1], wd.MIN_TERM_H)

        back_t, back_s = wd.compute_layout_switch_rects(top_t, top_s, work, target_layout='right')
        self.assertEqual(back_t[0], 100)
        self.assertEqual(back_t[1], 100)
        self.assertEqual(back_t[3], 800)
        self.assertEqual(back_t[2], back_s[0])
        self.assertEqual(back_s[2], 1400)
        self.assertEqual(back_s[1], 100)
        self.assertEqual(back_s[3], 800)

    def test_solve_dock_step_top_move_and_seam_resize(self):
        prev_s = (100, 80, 1200, 380)
        prev_t = (100, 380, 1200, 900)

        # Pure move of terminal -> sidebar follows flush above
        cur_t = (180, 440, 1280, 960)
        new_t, new_s = wd.solve_dock_step(prev_t, cur_t, prev_s, prev_s, layout='top')
        self.assertIsNone(new_t)
        self.assertEqual(new_s, (180, 140, 1280, 440))

        # Pure move of sidebar -> terminal follows flush below
        cur_s = (50, 40, 1150, 340)
        new_t, new_s = wd.solve_dock_step(prev_t, prev_t, prev_s, cur_s, layout='top')
        self.assertIsNone(new_s)
        self.assertEqual(new_t, (50, 340, 1150, 860))

        # Drag terminal top seam upward -> sidebar outer top stays fixed at 80
        cur_t_seam = (100, 320, 1200, 900)
        new_t, new_s = wd.solve_dock_step(prev_t, cur_t_seam, prev_s, prev_s, layout='top')
        self.assertIsNone(new_t)
        self.assertEqual(new_s, (100, 80, 1200, 320))

        # Drag sidebar bottom seam downward -> terminal outer bottom stays fixed at 900
        cur_s_seam = (100, 80, 1200, 460)
        new_t, new_s = wd.solve_dock_step(prev_t, prev_t, prev_s, cur_s_seam, layout='top')
        self.assertIsNone(new_s)
        self.assertEqual(new_t, (100, 460, 1200, 900))

    def test_solve_dock_step_right_regression(self):
        prev_t = (100, 100, 900, 800)
        prev_s = (900, 100, 1360, 800)
        cur_t = (140, 130, 940, 830)
        new_t, new_s = wd.solve_dock_step(prev_t, cur_t, prev_s, prev_s, layout='right')
        self.assertIsNone(new_t)
        self.assertEqual(new_s, (940, 130, 1400, 830))


class TestAskQuestionParsing(unittest.TestCase):
    def _write_jsonl(self, path: pathlib.Path, records: list):
        lines = [json.dumps(r, ensure_ascii=False) for r in records]
        path.write_text('\n'.join(lines) + '\n', encoding='utf-8')

    def test_pending_and_completed_ask_question_states(self):
        with tempfile.TemporaryDirectory() as td:
            tp = pathlib.Path(td) / 'transcript_full.jsonl'
            records = [
                {
                    'step_index': 1,
                    'type': 'USER_INPUT',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:00:00Z',
                    'content': '<USER_REQUEST>\nStart quiz\n</USER_REQUEST>',
                },
                {
                    'step_index': 2,
                    'type': 'PLANNER_RESPONSE',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:00:05Z',
                    'content': 'Intro text before question.',
                    'tool_calls': [
                        {'name': 'write_file', 'args': {'Path': 'notes.md'}},
                        {
                            'name': 'ask_question',
                            'args': {
                                'questions': [
                                    {
                                        'question': 'Choose transform $X(s)$?',
                                        'options': ['(Recommended) Option A', 'Option B'],
                                        'is_multi_select': False,
                                    },
                                    {
                                        'question': 'Select all that apply',
                                        'options': ['Alpha', 'Beta', 'Gamma'],
                                        'is_multi_select': True,
                                    },
                                ]
                            },
                        },
                    ],
                },
                {
                    'step_index': 3,
                    'type': 'GENERIC',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:00:06Z',
                    'content': 'Created At: 2026-11-30T09:00:06+08:00\nCompleted At: 2026-11-30T09:00:07+08:00\nCreated file.',
                },
                {
                    'step_index': 4,
                    'type': 'GENERIC',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:00:07Z',
                    'content': (
                        'Created At: 2026-11-30T09:00:07+08:00\n'
                        'Completed At: 2026-11-30T09:01:00+08:00\n'
                        'A1: (Recommended) Option A\n'
                        'A2: Alpha, Gamma\n'
                        'extra detail line'
                    ),
                },
                {
                    'step_index': 5,
                    'type': 'PLANNER_RESPONSE',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:01:05Z',
                    'content': '',
                    'tool_calls': [
                        {
                            'name': 'ask_question',
                            'args': {
                                'questions': [
                                    {
                                        'question': 'Live pending question?',
                                        'options': ['Yes', 'No'],
                                        'is_multi_select': False,
                                    }
                                ]
                            },
                        },
                        {'name': 'write_file', 'args': {'Path': 'log.md'}},
                    ],
                },
                {
                    'step_index': 6,
                    'type': 'GENERIC',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:01:06Z',
                    'content': 'Created At: 2026-11-30T09:01:06+08:00\nCompleted At: 2026-11-30T09:01:07+08:00\nCreated file.',
                },
            ]
            self._write_jsonl(tp, records)
            msgs = tw.parse_transcript(tp)

            roles = [m['role'] for m in msgs]
            self.assertEqual(roles, ['user', 'assistant', 'question', 'question'])

            q_done = msgs[2]
            self.assertTrue(q_done['completed'])
            self.assertEqual(len(q_done['questions']), 2)
            self.assertEqual(q_done['questions'][0]['answer'], '(Recommended) Option A')
            self.assertEqual(q_done['questions'][1]['answer'], 'Alpha, Gamma\nextra detail line')
            self.assertTrue(q_done['questions'][1]['is_multi_select'])

            q_pending = msgs[3]
            self.assertFalse(q_pending['completed'])
            self.assertEqual(q_pending['questions'][0]['question'], 'Live pending question?')
            self.assertEqual(q_pending['questions'][0]['answer'], '')


class TestSidebarServerLayoutAndQA(unittest.TestCase):
    def test_layout_api_and_question_transition(self):
        with tempfile.TemporaryDirectory() as td:
            brain_dir = pathlib.Path(td)
            conv_id = '11111111-2222-3333-4444-555555555555'
            logs_dir = brain_dir / conv_id / '.system_generated' / 'logs'
            logs_dir.mkdir(parents=True, exist_ok=True)
            tpath = logs_dir / 'transcript_full.jsonl'
            tpath.write_text(
                json.dumps({
                    'step_index': 1,
                    'type': 'PLANNER_RESPONSE',
                    'status': 'DONE',
                    'created_at': '2026-11-30T01:00:00Z',
                    'tool_calls': [{
                        'name': 'ask_question',
                        'args': {
                            'questions': [{
                                'question': 'Pick one?',
                                'options': ['First', 'Second'],
                                'is_multi_select': False,
                            }]
                        },
                    }],
                }) + '\n',
                encoding='utf-8',
            )

            state = ss.SidebarState(brain_dir, conv_id=conv_id, enable_clipboard=False, enable_qa_sync=False)
            server_ref = {}
            docker = wd.WindowDocker()
            docker.enabled = False
            server_ref['docker'] = docker
            srv = ss.ThreadingServer(('127.0.0.1', 0), ss.make_handler(state, server_ref))
            server_ref['server'] = srv
            port = srv.server_address[1]
            base = f'http://127.0.0.1:{port}'
            th = threading.Thread(target=srv.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
            th.start()
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            try:
                # 1. Check index.html has layout switch buttons to the left of pin button
                html = opener.open(base + '/').read().decode('utf-8')
                idx_right = html.index('id="btnLayoutRight"')
                idx_top = html.index('id="btnLayoutTop"')
                idx_pin = html.index('id="btnPin"')
                self.assertLess(idx_right, idx_top)
                self.assertLess(idx_top, idx_pin)

                # 1b. Check styles.css prevents flex-column squashing on .card.question
                css = opener.open(base + '/static/styles.css').read().decode('utf-8')
                self.assertIn('.card.question {\n  flex: 0 0 auto;', css.replace('\r\n', '\n'))

                # 2. Default layout is right, question is pending
                snap = json.loads(opener.open(base + '/api/snapshot').read().decode('utf-8'))
                self.assertEqual(snap['layout'], 'right')
                self.assertEqual(len(snap['messages']), 1)
                self.assertEqual(snap['messages'][0]['role'], 'question')
                self.assertFalse(snap['messages'][0]['completed'])

                # 3. Switch layout to top, then back to right, and reject invalid layout
                req_top = urllib.request.Request(
                    base + '/api/layout',
                    data=json.dumps({'layout': 'top'}).encode('utf-8'),
                    headers={'Content-Type': 'application/json'},
                    method='POST',
                )
                res_top = json.loads(opener.open(req_top).read().decode('utf-8'))
                self.assertTrue(res_top['ok'])
                self.assertEqual(res_top['layout'], 'top')
                self.assertEqual(docker.layout, 'top')

                req_bad = urllib.request.Request(
                    base + '/api/layout',
                    data=json.dumps({'layout': 'bottom'}).encode('utf-8'),
                    headers={'Content-Type': 'application/json'},
                    method='POST',
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    opener.open(req_bad)
                self.assertEqual(ctx.exception.code, 400)

                req_right = urllib.request.Request(
                    base + '/api/layout',
                    data=json.dumps({'layout': 'right'}).encode('utf-8'),
                    headers={'Content-Type': 'application/json'},
                    method='POST',
                )
                res_right = json.loads(opener.open(req_right).read().decode('utf-8'))
                self.assertEqual(res_right['layout'], 'right')

                # 4. Append completed answer and verify transition to completed=True
                with tpath.open('a', encoding='utf-8') as f:
                    f.write(json.dumps({
                        'step_index': 2,
                        'type': 'GENERIC',
                        'status': 'DONE',
                        'created_at': '2026-11-30T01:00:10Z',
                        'content': 'Created At: 2026-11-30T09:00:10+08:00\nCompleted At: 2026-11-30T09:00:20+08:00\nA1: Second',
                    }) + '\n')
                state.refresh(force=True)
                snap2 = json.loads(opener.open(base + '/api/snapshot').read().decode('utf-8'))
                self.assertTrue(snap2['messages'][0]['completed'])
                self.assertEqual(snap2['messages'][0]['questions'][0]['answer'], 'Second')
            finally:
                ss.trigger_shutdown(state, server_ref)
                th.join(timeout=2.0)
                srv.server_close()


class TestConsoleQASync(unittest.TestCase):
    def test_parse_single_and_writein_and_multiselect_focus(self):
        qmsg = {
            'id': 'q-99-0',
            'questions': [
                {'question': 'Q1', 'options': ['Opt A', 'Opt B'], 'is_multi_select': False},
                {'question': 'Q2', 'options': ['M1', 'M2', 'M3'], 'is_multi_select': True},
            ],
        }

        lines_q1_opt2 = [
            'Question 1/2: Q1',
            '  1. Opt A',
            '> 2. Opt B',
            '  3. Write-in...',
            '  ↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review',
        ]
        res1 = cqs.parse_console_qa_lines(lines_q1_opt2, qmsg)
        self.assertEqual(res1['qa_id'], 'q-99-0')
        self.assertEqual(res1['active_question'], 1)
        self.assertEqual(res1['focused_option'], 2)
        self.assertFalse(res1['is_write_in'])
        self.assertEqual(res1['checked_options'], [])

        lines_q1_writein = [
            'Question 1/2: Q1',
            '  1. Opt A',
            '  2. Opt B',
            '> 3. Write-in...',
            '  ↑/↓ Navigate · → Next · enter Write-in · esc Skip · ctrl+r Review',
        ]
        res_w = cqs.parse_console_qa_lines(lines_q1_writein, qmsg)
        self.assertEqual(res_w['focused_option'], 3)
        self.assertTrue(res_w['is_write_in'])

        lines_q2_multi = [
            'Question 2/2: Q2',
            '  [x] 1. M1',
            '> [ ] 2. M2',
            '  [✓] 3. M3',
            '  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip',
        ]
        res2 = cqs.parse_console_qa_lines(lines_q2_multi, qmsg)
        self.assertEqual(res2['active_question'], 2)
        self.assertEqual(res2['focused_option'], 2)
        self.assertEqual(res2['checked_options'], [1, 3])

        self.assertIsNone(cqs.parse_console_qa_lines(['Running command... 3s', '> '], qmsg))

    def test_resolve_agy_pid_from_registry(self):
        with tempfile.TemporaryDirectory() as td:
            reg_dir = pathlib.Path(td)
            cid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
            (reg_dir / f'conv_{cid}.json').write_text(
                json.dumps({'conversation_id': cid, 'agy_pid': 4242}),
                encoding='utf-8',
            )
            pid = cqs.resolve_agy_pid(cid, reg_dir, fallback_pid=9999, alive_fn=lambda p: p == 4242)
            self.assertEqual(pid, 4242)
            pid_fb = cqs.resolve_agy_pid(cid, reg_dir, fallback_pid=9999, alive_fn=lambda p: p == 9999)
            self.assertEqual(pid_fb, 9999)


if __name__ == '__main__':
    unittest.main(verbosity=2)
