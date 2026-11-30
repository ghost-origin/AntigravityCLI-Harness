import ctypes
import ctypes.wintypes as wt
import hashlib
import json
import mimetypes
import os
import pathlib
import re
import struct
import sys
import urllib.parse

_REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
_CFG_DIR = _REPO_ROOT / 'Config'
if str(_CFG_DIR) not in sys.path:
    sys.path.insert(0, str(_CFG_DIR))
try:
    import config_loader as _cfg_loader
    _HARNESS_CFG = _cfg_loader.load_config(str(_REPO_ROOT))
except Exception:
    _HARNESS_CFG = {}

IMAGE_EXTS = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.svg'}
USER_REQ_RE = re.compile(r'<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>', re.DOTALL)
STRIP_TAGS_RE = re.compile(
    r'<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|SYSTEM_MESSAGE)>.*?</\1>',
    re.DOTALL,
)
UPLOADED_IMG_RE = re.compile(r'^\s*-\s+([A-Za-z]:[^\r\n]+?\.(?:png|jpe?g|gif|webp|bmp|svg))\s*$', re.IGNORECASE | re.MULTILINE)
PBTXT_TITLE_RE = re.compile(r'title\s*:\s*"((?:\\.|[^"\\])*)"')
QA_META_LINE_RE = re.compile(r'^(?:Created At|Completed At)\s*:')
QA_ANSWER_LINE_RE = re.compile(r'^A(\d+)\s*:\s*(.*)$')


def _unescape_pbtxt(val: str) -> str:
    try:
        return json.loads('"' + val + '"')
    except Exception:
        return val


def _uri_to_local_dir(uri: str) -> str:
    if not uri:
        return ''
    norm = uri.strip()
    if norm.lower().startswith('file:///'):
        norm = urllib.parse.unquote(norm[8:])
    elif norm.lower().startswith('file://'):
        norm = urllib.parse.unquote(norm[7:])
    return norm.replace('\\', '/').rstrip('/')


def _load_conv_metadata_map(brain_dir: pathlib.Path) -> dict:
    app_dir = brain_dir.parent
    meta_map = {}

    cfg_cache = _HARNESS_CFG.get('antigravity', {}).get('conversation_cache_file', '')
    cache_file = pathlib.Path(cfg_cache) if cfg_cache else (app_dir / 'cache' / 'conversation_metadata.json')
    try:
        if cache_file.is_file():
            raw = json.loads(cache_file.read_text(encoding='utf-8', errors='replace'))
            convs = raw.get('conversations') if isinstance(raw, dict) else {}
            if isinstance(convs, dict):
                for cid, entry in convs.items():
                    if not isinstance(entry, dict):
                        continue
                    summ = entry.get('summary') if isinstance(entry.get('summary'), dict) else {}
                    uris = summ.get('WorkspaceURIs') or []
                    ws = _uri_to_local_dir(str(uris[0])) if uris else ''
                    meta_map[cid] = {
                        'title': str(summ.get('Title') or '').strip(),
                        'preview': str(summ.get('Preview') or '').strip(),
                        'workspace': ws,
                    }
    except Exception:
        pass

    cfg_ann = _HARNESS_CFG.get('antigravity', {}).get('annotations_dir', '')
    ann_dir = pathlib.Path(cfg_ann) if cfg_ann else (app_dir / 'annotations')
    try:
        if ann_dir.is_dir():
            for pb in ann_dir.glob('*.pbtxt'):
                cid = pb.stem
                try:
                    txt = pb.read_text(encoding='utf-8', errors='replace')
                    m = PBTXT_TITLE_RE.search(txt)
                    if m:
                        title = _unescape_pbtxt(m.group(1)).strip()
                        if title:
                            meta_map.setdefault(cid, {})['title'] = title
                except OSError:
                    continue
    except OSError:
        pass

    return meta_map


def _first_user_preview(tpath: pathlib.Path) -> str:
    try:
        with tpath.open('r', encoding='utf-8', errors='replace') as f:
            for _ in range(30):
                line = f.readline()
                if not line:
                    break
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if rec.get('type') == 'USER_INPUT':
                    cleaned = clean_user_content(str(rec.get('content', '')))
                    cleaned = ' '.join(cleaned.split())
                    if cleaned:
                        return cleaned[:60]
    except OSError:
        pass
    return ''


def default_brain_dir() -> pathlib.Path:
    env_dir = os.environ.get('AGY_BRAIN_DIR', '').strip()
    if env_dir:
        return pathlib.Path(env_dir)
    cfg_dir = _HARNESS_CFG.get('antigravity', {}).get('brain_dir', '')
    if cfg_dir:
        return pathlib.Path(cfg_dir)
    return pathlib.Path(os.path.expanduser('~')) / '.gemini' / 'antigravity-cli' / 'brain'


def find_transcript_for_conv(conv_dir: pathlib.Path):
    try:
        logs = conv_dir / '.system_generated' / 'logs'
        full_p = logs / 'transcript_full.jsonl'
        if full_p.is_file():
            return full_p
        compact_p = logs / 'transcript.jsonl'
        if compact_p.is_file():
            return compact_p
    except OSError:
        return None
    return None


def list_conversations(brain_dir: pathlib.Path, limit: int = 20) -> list:
    try:
        if not brain_dir.is_dir():
            return []
        entries = list(brain_dir.iterdir())
    except OSError:
        return []
    meta_map = _load_conv_metadata_map(brain_dir)
    items = []
    for child in entries:
        try:
            if not child.is_dir():
                continue
            tpath = find_transcript_for_conv(child)
            if not tpath:
                continue
            st = tpath.stat()
            cid = child.name
            meta = meta_map.get(cid, {})
            title = meta.get('title') or meta.get('preview') or ''
            ws = meta.get('workspace') or ''
            ws_name = pathlib.Path(ws).name if ws else ''
            items.append({
                'id': cid,
                'title': title,
                'workspace': ws,
                'workspace_name': ws_name,
                'path': str(tpath),
                'mtime': st.st_mtime,
                'size': st.st_size,
            })
        except OSError:
            continue
    items.sort(key=lambda x: x['mtime'], reverse=True)
    top = items[:limit]
    for it in top:
        if not it['title']:
            it['title'] = _first_user_preview(pathlib.Path(it['path'])) or it['id'][:8]
    return top


def clean_user_content(raw: str) -> str:
    if not raw:
        return ''
    m = USER_REQ_RE.search(raw)
    if m:
        return m.group(1).strip()
    cleaned = STRIP_TAGS_RE.sub('', raw).strip()
    return cleaned


def extract_media_items(rec: dict, raw_content: str) -> list:
    seen = set()
    out = []

    def add_uri(uri: str, mime: str = ''):
        if not uri:
            return
        norm = uri.replace('\\', '/')
        if norm.lower().startswith('file:///'):
            norm = urllib.parse.unquote(norm[8:])
        key = norm.lower()
        if key in seen:
            return
        ext = pathlib.Path(norm).suffix.lower()
        if ext and ext not in IMAGE_EXTS:
            return
        seen.add(key)
        if not mime:
            mime = mimetypes.guess_type(norm)[0] or 'image/png'
        out.append({
            'uri': norm,
            'name': pathlib.Path(norm).name,
            'mime_type': mime,
            'url': '/api/media?path=' + urllib.parse.quote(norm, safe=''),
        })

    for item in rec.get('media') or []:
        if isinstance(item, dict):
            add_uri(str(item.get('uri', '')), str(item.get('mime_type', '')))

    for m in UPLOADED_IMG_RE.finditer(raw_content or ''):
        add_uri(m.group(1).strip())

    return out


def _strip_qa_meta(raw_content: str) -> str:
    body_lines = []
    in_header = True
    for line in (raw_content or '').splitlines():
        if in_header and (not line.strip() or QA_META_LINE_RE.match(line.strip())):
            continue
        in_header = False
        body_lines.append(line)
    return '\n'.join(body_lines).strip()


def parse_ask_question_answers(raw_content: str):
    """Parse A1:/A2:... answers from an ask_question GENERIC result record."""
    body = _strip_qa_meta(raw_content)
    if not body:
        return {}, ''
    answers = {}
    cur_idx = None
    cur_lines = []
    for line in body.splitlines():
        m = QA_ANSWER_LINE_RE.match(line)
        if m:
            if cur_idx is not None:
                answers[cur_idx] = '\n'.join(cur_lines).strip()
            cur_idx = int(m.group(1))
            cur_lines = [m.group(2)]
        elif cur_idx is not None:
            cur_lines.append(line)
    if cur_idx is not None:
        answers[cur_idx] = '\n'.join(cur_lines).strip()
    if answers:
        return answers, body
    return {}, body


def _looks_like_qa_result(rec: dict) -> bool:
    if not isinstance(rec, dict) or rec.get('type') != 'GENERIC':
        return False
    body = _strip_qa_meta(str(rec.get('content', '')))
    if not body:
        return False
    first_line = body.splitlines()[0].strip()
    return bool(QA_ANSWER_LINE_RE.match(first_line))


def _match_ask_question_result(tc_idx: int, total_tcs: int, generic_recs: list, used_indices: set):
    # 1. Exact positional match if it looks like Q&A output or all tool results are present
    if tc_idx < len(generic_recs) and tc_idx not in used_indices:
        cand = generic_recs[tc_idx]
        if _looks_like_qa_result(cand) or len(generic_recs) >= total_tcs:
            used_indices.add(tc_idx)
            return cand
    # 2. Otherwise search any unmatched GENERIC record in this turn that has A1:... output
    for gi, cand in enumerate(generic_recs):
        if gi in used_indices:
            continue
        if _looks_like_qa_result(cand):
            used_indices.add(gi)
            return cand
    # 3. If still unmatched and there is an in-flight/non-DONE GENERIC at tc_idx
    if tc_idx < len(generic_recs) and tc_idx not in used_indices:
        cand = generic_recs[tc_idx]
        if str(cand.get('status', '')).upper() != 'DONE':
            used_indices.add(tc_idx)
            return cand
    return None


def parse_transcript(tpath: pathlib.Path) -> list:
    if not tpath or not tpath.is_file():
        return []
    messages = []
    try:
        text = tpath.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return []

    records = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(rec, dict):
            records.append(rec)

    turn_types = {'PLANNER_RESPONSE', 'USER_INPUT', 'CHECKPOINT'}

    for idx, rec in enumerate(records):
        rtype = rec.get('type', '')
        step = rec.get('step_index', len(messages))
        created = rec.get('created_at', '')

        if rtype == 'USER_INPUT':
            raw = str(rec.get('content', ''))
            media = extract_media_items(rec, raw)
            cleaned = clean_user_content(raw)
            if not cleaned and not media:
                continue
            messages.append({
                'id': f'u-{step}',
                'step_index': step,
                'role': 'user',
                'created_at': created,
                'content': cleaned,
                'media': media,
            })
        elif rtype == 'PLANNER_RESPONSE':
            content = str(rec.get('content', '')).strip()
            if content:
                messages.append({
                    'id': f'a-{step}',
                    'step_index': step,
                    'role': 'assistant',
                    'created_at': created,
                    'model': str(rec.get('model', '')),
                    'content': content,
                    'media': [],
                })

            tcs = rec.get('tool_calls') or []
            if not isinstance(tcs, list):
                continue
            aq_calls = [
                (tc_idx, tc)
                for tc_idx, tc in enumerate(tcs)
                if isinstance(tc, dict) and tc.get('name') == 'ask_question'
            ]
            if not aq_calls:
                continue

            generic_recs = []
            j = idx + 1
            while j < len(records) and records[j].get('type') == 'GENERIC':
                generic_recs.append(records[j])
                j += 1

            has_subsequent_turn = any(
                r.get('type') in turn_types for r in records[idx + 1:]
            )
            used_generic = set()

            for tc_idx, tc in aq_calls:
                args = tc.get('args') if isinstance(tc.get('args'), dict) else {}
                raw_qs = args.get('questions') if isinstance(args.get('questions'), list) else []
                questions = []
                for q in raw_qs:
                    if not isinstance(q, dict):
                        continue
                    q_text = str(q.get('question') or '').strip()
                    raw_opts = q.get('options') if isinstance(q.get('options'), list) else []
                    opts = [str(o).strip() for o in raw_opts if str(o).strip()]
                    if not q_text and not opts:
                        continue
                    questions.append({
                        'question': q_text,
                        'options': opts,
                        'is_multi_select': bool(q.get('is_multi_select', False)),
                        'answer': '',
                    })
                if not questions:
                    continue

                res_rec = _match_ask_question_result(tc_idx, len(tcs), generic_recs, used_generic)
                answers_map = {}
                answer_raw = ''
                completed = False
                if res_rec is not None:
                    res_status = str(res_rec.get('status', '')).upper()
                    res_content = str(res_rec.get('content', ''))
                    answers_map, answer_raw = parse_ask_question_answers(res_content)
                    has_completed_ts = ('Completed At:' in res_content)
                    completed = (res_status == 'DONE') or bool(answers_map) or has_completed_ts or has_subsequent_turn
                else:
                    completed = has_subsequent_turn

                for q_i, q_item in enumerate(questions, start=1):
                    if q_i in answers_map:
                        q_item['answer'] = answers_map[q_i]

                messages.append({
                    'id': f'q-{step}-{tc_idx}',
                    'step_index': step,
                    'role': 'question',
                    'created_at': created,
                    'model': str(rec.get('model', '')),
                    'questions': questions,
                    'completed': completed,
                    'answer_raw': '' if answers_map else answer_raw,
                    'content': '',
                    'media': [],
                })
    return messages


def _dib_to_bmp(dib: bytes):
    if len(dib) < 40:
        return None
    bi_size = struct.unpack_from('<I', dib, 0)[0]
    if bi_size < 40 or bi_size > len(dib):
        return None
    bit_count = struct.unpack_from('<H', dib, 14)[0]
    compression = struct.unpack_from('<I', dib, 16)[0]
    clr_used = struct.unpack_from('<I', dib, 32)[0]
    palette_entries = clr_used if clr_used > 0 else ((1 << bit_count) if bit_count <= 8 else 0)
    extra_masks = 12 if (bi_size == 40 and compression == 3) else 0
    offset = 14 + bi_size + extra_masks + palette_entries * 4
    file_size = 14 + len(dib)
    header = struct.pack('<2sIHHI', b'BM', file_size, 0, 0, offset)
    return header + dib


class ClipboardImageWatcher:
    """Zero-dependency Windows clipboard image monitor via Win32 ctypes."""

    CF_DIB = 8
    CF_HDROP = 15

    def __init__(self):
        self.enabled = (os.name == 'nt')
        self.last_seq = -1
        self.image_bytes = b''
        self.image_mime = 'image/bmp'
        self.image_name = ''
        self.image_hash = ''
        if self.enabled:
            self._user32 = ctypes.windll.user32
            self._kernel32 = ctypes.windll.kernel32
            self._shell32 = ctypes.windll.shell32
            self._kernel32.GlobalLock.argtypes = [wt.HGLOBAL]
            self._kernel32.GlobalLock.restype = ctypes.c_void_p
            self._kernel32.GlobalUnlock.argtypes = [wt.HGLOBAL]
            self._kernel32.GlobalSize.argtypes = [wt.HGLOBAL]
            self._kernel32.GlobalSize.restype = ctypes.c_size_t
            self._user32.GetClipboardData.argtypes = [wt.UINT]
            self._user32.GetClipboardData.restype = wt.HGLOBAL
            self._shell32.DragQueryFileW.argtypes = [wt.HANDLE, wt.UINT, wt.LPWSTR, wt.UINT]
            self._shell32.DragQueryFileW.restype = wt.UINT
            self.last_seq = int(self._user32.GetClipboardSequenceNumber())

    def poll(self) -> bool:
        if not self.enabled:
            return False
        seq = int(self._user32.GetClipboardSequenceNumber())
        if seq == self.last_seq:
            return False
        self.last_seq = seq
        has_dib = bool(self._user32.IsClipboardFormatAvailable(self.CF_DIB))
        has_drop = bool(self._user32.IsClipboardFormatAvailable(self.CF_HDROP))
        if not has_dib and not has_drop:
            return False
        if not self._user32.OpenClipboard(None):
            return False
        try:
            if has_dib:
                handle = self._user32.GetClipboardData(self.CF_DIB)
                if handle:
                    size = self._kernel32.GlobalSize(handle)
                    ptr = self._kernel32.GlobalLock(handle)
                    if ptr and size > 40:
                        try:
                            dib = ctypes.string_at(ptr, size)
                        finally:
                            self._kernel32.GlobalUnlock(handle)
                        bmp = _dib_to_bmp(dib)
                        if bmp:
                            return self._store(bmp, 'image/bmp', 'clipboard.bmp')
            if has_drop:
                handle = self._user32.GetClipboardData(self.CF_HDROP)
                if handle:
                    count = self._shell32.DragQueryFileW(handle, 0xFFFFFFFF, None, 0)
                    for i in range(min(count, 5)):
                        buf = ctypes.create_unicode_buffer(1024)
                        self._shell32.DragQueryFileW(handle, i, buf, 1024)
                        fp = pathlib.Path(buf.value)
                        if fp.is_file() and fp.suffix.lower() in IMAGE_EXTS:
                            data = fp.read_bytes()
                            mime = mimetypes.guess_type(str(fp))[0] or 'image/png'
                            return self._store(data, mime, fp.name)
        except Exception:
            return False
        finally:
            self._user32.CloseClipboard()
        return False

    def _store(self, data: bytes, mime: str, name: str) -> bool:
        digest = hashlib.sha1(data).hexdigest()[:12]
        if digest == self.image_hash:
            return False
        self.image_bytes = data
        self.image_mime = mime
        self.image_name = name
        self.image_hash = digest
        return True

    def clear(self):
        self.image_bytes = b''
        self.image_hash = ''
        self.image_name = ''

    def meta(self) -> dict:
        if not self.image_bytes:
            return {'has_image': False, 'hash': ''}
        return {
            'has_image': True,
            'hash': self.image_hash,
            'name': self.image_name,
            'mime': self.image_mime,
            'url': f'/api/clipboard/image?v={self.image_hash}',
        }
