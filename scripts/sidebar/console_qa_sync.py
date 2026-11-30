import ctypes
import ctypes.wintypes as wt
import json
import os
import pathlib
import re

QUESTION_HEADER_RE = re.compile(r'^\s*Question(?:\s+(\d+)\s*/\s*(\d+))?\s*:', re.IGNORECASE)
OPTION_LINE_RE = re.compile(
    r'^\s*(?P<ptr>[>❯›])?\s*'
    r'(?:(?:\[(?P<chk1>[ xX✓✔*●◉])\]|(?P<box1>[☐☑✓✔●○◉◯]))\s*)?'
    r'(?P<num>\d+)\.\s*'
    r'(?:(?:\[(?P<chk2>[ xX✓✔*●◉])\]|(?P<box2>[☐☑✓✔●○◉◯]))\s*)?'
    r'(?P<text>.*)$'
)
UNICODE_OPT_RE = re.compile(
    r'^\s*(?P<ptr>[>❯›])?\s*(?P<box>[☐☑✓✔●○◉◯])\s*(?:(?P<num>\d+)\.\s*)?(?P<text>.*)$'
)
FOOTER_HINT_RE = re.compile(r'(?:Navigate|Select|Write-in|Skip|Review|Toggle)', re.IGNORECASE)
CHECKED_GLYPHS = {'x', 'X', '✓', '✔', '*', '●', '◉', '☑'}


class COORD(ctypes.Structure):
    _fields_ = [('X', wt.SHORT), ('Y', wt.SHORT)]


class SMALL_RECT(ctypes.Structure):
    _fields_ = [('Left', wt.SHORT), ('Top', wt.SHORT), ('Right', wt.SHORT), ('Bottom', wt.SHORT)]


class CONSOLE_SCREEN_BUFFER_INFO(ctypes.Structure):
    _fields_ = [
        ('dwSize', COORD),
        ('dwCursorPosition', COORD),
        ('wAttributes', wt.WORD),
        ('srWindow', SMALL_RECT),
        ('dwMaximumWindowSize', COORD),
    ]


def _setup_kernel32():
    k32 = ctypes.windll.kernel32
    k32.FreeConsole.argtypes = []
    k32.FreeConsole.restype = wt.BOOL
    k32.AttachConsole.argtypes = [wt.DWORD]
    k32.AttachConsole.restype = wt.BOOL
    k32.SetConsoleCtrlHandler.argtypes = [ctypes.c_void_p, wt.BOOL]
    k32.SetConsoleCtrlHandler.restype = wt.BOOL
    k32.CreateFileW.argtypes = [
        wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, wt.HANDLE,
    ]
    k32.CreateFileW.restype = wt.HANDLE
    k32.CloseHandle.argtypes = [wt.HANDLE]
    k32.CloseHandle.restype = wt.BOOL
    k32.GetConsoleScreenBufferInfo.argtypes = [wt.HANDLE, ctypes.POINTER(CONSOLE_SCREEN_BUFFER_INFO)]
    k32.GetConsoleScreenBufferInfo.restype = wt.BOOL
    k32.ReadConsoleOutputCharacterW.argtypes = [
        wt.HANDLE, wt.LPWSTR, wt.DWORD, COORD, ctypes.POINTER(wt.DWORD),
    ]
    k32.ReadConsoleOutputCharacterW.restype = wt.BOOL
    return k32


def parse_console_qa_lines(lines: list, question_msg: dict):
    """Parse agy live CONOUT$ lines for active ask_question cursor/checkbox state."""
    if not lines or not isinstance(question_msg, dict):
        return None
    questions = question_msg.get('questions') or []
    if not questions:
        return None

    clean_lines = [str(ln).rstrip() for ln in lines if str(ln).strip()]
    if not clean_lines:
        return None

    # Find the last Question header in the visible screen buffer
    header_idx = -1
    active_q = 1
    total_q = len(questions)
    for i in range(len(clean_lines) - 1, -1, -1):
        m = QUESTION_HEADER_RE.match(clean_lines[i])
        if m:
            header_idx = i
            if m.group(1):
                active_q = int(m.group(1))
            if m.group(2):
                total_q = int(m.group(2))
            break

    # Find footer hint line near bottom to bound the option block
    footer_idx = len(clean_lines)
    search_start = max(0, header_idx)
    for i in range(len(clean_lines) - 1, search_start - 1, -1):
        if FOOTER_HINT_RE.search(clean_lines[i]) and ('·' in clean_lines[i] or '↑' in clean_lines[i] or 'esc' in clean_lines[i].lower()):
            footer_idx = i
            break

    if header_idx < 0 and footer_idx == len(clean_lines):
        return None

    block_start = header_idx + 1 if header_idx >= 0 else max(0, footer_idx - 20)
    block_lines = clean_lines[block_start:footer_idx]

    q_pos = max(0, min(active_q - 1, len(questions) - 1))
    num_defined_opts = len((questions[q_pos].get('options') or []))

    focused_option = 0
    is_write_in = False
    checked_options = []
    seen_option_lines = 0
    seq_num = 0

    for line in block_lines:
        m = OPTION_LINE_RE.match(line)
        if m:
            seen_option_lines += 1
            num = int(m.group('num'))
            ptr = bool(m.group('ptr'))
            chk = (m.group('chk1') or m.group('box1') or m.group('chk2') or m.group('box2') or '').strip()
            text = (m.group('text') or '').strip()
            if chk in CHECKED_GLYPHS:
                if num not in checked_options:
                    checked_options.append(num)
            if ptr:
                focused_option = num
                if num > num_defined_opts or text.lower().startswith('write-in'):
                    is_write_in = True
            continue

        um = UNICODE_OPT_RE.match(line)
        if um:
            seen_option_lines += 1
            seq_num += 1
            num = int(um.group('num')) if um.group('num') else seq_num
            ptr = bool(um.group('ptr'))
            box = um.group('box') or ''
            text = (um.group('text') or '').strip()
            if box in CHECKED_GLYPHS:
                if num not in checked_options:
                    checked_options.append(num)
            if ptr:
                focused_option = num
                if num > num_defined_opts or text.lower().startswith('write-in'):
                    is_write_in = True

    if seen_option_lines == 0 and header_idx < 0:
        return None

    return {
        'qa_id': str(question_msg.get('id') or ''),
        'active_question': active_q,
        'total_questions': total_q,
        'focused_option': focused_option,
        'is_write_in': is_write_in,
        'checked_options': sorted(checked_options),
    }


def resolve_agy_pid(conv_id: str, watchdog_reg_dir: pathlib.Path, fallback_pid: int = 0, alive_fn=None) -> int:
    """Resolve the live agy process PID bound to conv_id via watchdog/hook registry."""
    def _is_alive(pid: int) -> bool:
        if pid <= 0:
            return False
        if alive_fn is not None:
            return bool(alive_fn(pid))
        return True

    if conv_id and watchdog_reg_dir and watchdog_reg_dir.is_dir():
        conv_file = watchdog_reg_dir / f'conv_{conv_id}.json'
        if conv_file.is_file():
            try:
                rec = json.loads(conv_file.read_text(encoding='utf-8', errors='replace'))
                pid = int(rec.get('agy_pid') or 0)
                if _is_alive(pid):
                    return pid
            except Exception:
                pass
        try:
            for wf in sorted(watchdog_reg_dir.glob('wd_*.json'), key=lambda p: p.stat().st_mtime, reverse=True):
                try:
                    rec = json.loads(wf.read_text(encoding='utf-8', errors='replace'))
                except Exception:
                    continue
                if str(rec.get('conversation_id') or '') != conv_id:
                    continue
                for key in ('agy_pid', 'parent_pid'):
                    pid = int(rec.get(key) or 0)
                    if _is_alive(pid):
                        return pid
        except OSError:
            pass

    if _is_alive(fallback_pid):
        return int(fallback_pid)
    return 0


class ConsoleQASync:
    """Low-overhead Windows CONOUT$ reader for live ask_question focus highlighting."""

    INVALID_HANDLE = wt.HANDLE(-1).value

    def __init__(self, watchdog_reg_dir: pathlib.Path, fallback_pid: int = 0, alive_fn=None):
        self.enabled = (os.name == 'nt')
        self.watchdog_reg_dir = watchdog_reg_dir
        self.fallback_pid = int(fallback_pid or 0)
        self.alive_fn = alive_fn
        self._k32 = _setup_kernel32() if self.enabled else None
        self._detached = False

    def read_visible_lines(self, pid: int, max_lines: int = 50):
        if not self.enabled or pid <= 0:
            return None
        k32 = self._k32
        try:
            if not self._detached:
                k32.SetConsoleCtrlHandler(None, True)
                k32.FreeConsole()
                self._detached = True
            else:
                k32.FreeConsole()
            if not k32.AttachConsole(pid):
                return None
            handle = k32.CreateFileW('CONOUT$', 0x80000000, 3, None, 3, 0, None)
            if not handle or handle == self.INVALID_HANDLE or handle == -1:
                k32.FreeConsole()
                return None
            try:
                info = CONSOLE_SCREEN_BUFFER_INFO()
                if not k32.GetConsoleScreenBufferInfo(handle, ctypes.byref(info)):
                    return None
                top = max(0, int(info.srWindow.Top))
                bottom = min(int(info.dwSize.Y) - 1, max(int(info.srWindow.Bottom), int(info.dwCursorPosition.Y)))
                if max_lines > 0 and (bottom - top + 1) > max_lines:
                    top = bottom - max_lines + 1
                width = max(1, int(info.dwSize.X))
                out = []
                for y in range(top, bottom + 1):
                    buf = ctypes.create_unicode_buffer(width + 1)
                    nread = wt.DWORD(0)
                    if k32.ReadConsoleOutputCharacterW(handle, buf, width, COORD(0, y), ctypes.byref(nread)):
                        line = buf.value[:nread.value].rstrip()
                        if line:
                            out.append(line)
                return out
            finally:
                k32.CloseHandle(handle)
                k32.FreeConsole()
        except Exception:
            try:
                k32.FreeConsole()
            except Exception:
                pass
            return None

    def poll(self, conv_id: str, question_msg: dict):
        if not self.enabled or not question_msg:
            return None
        pid = resolve_agy_pid(conv_id, self.watchdog_reg_dir, fallback_pid=self.fallback_pid, alive_fn=self.alive_fn)
        if pid <= 0:
            return None
        lines = self.read_visible_lines(pid)
        if not lines:
            return None
        return parse_console_qa_lines(lines, question_msg)
