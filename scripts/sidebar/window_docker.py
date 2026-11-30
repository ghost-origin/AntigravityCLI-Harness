import ctypes
import ctypes.wintypes as wt
import os
import threading
import time

MIN_TERM_W = 360
MIN_SIDEBAR_W = 280
MIN_HEIGHT = 240
MIN_TERM_H = 220
MIN_SIDEBAR_H = 180
DEFAULT_RIGHT_RATIO = 0.38
DEFAULT_TOP_RATIO = 0.40
VALID_LAYOUTS = ('right', 'top')
EPS = 2


class RECT(ctypes.Structure):
    _fields_ = [('left', wt.LONG), ('top', wt.LONG), ('right', wt.LONG), ('bottom', wt.LONG)]


class MONITORINFO(ctypes.Structure):
    _fields_ = [
        ('cbSize', wt.DWORD),
        ('rcMonitor', RECT),
        ('rcWork', RECT),
        ('dwFlags', wt.DWORD),
    ]


def _setup_win32():
    user32 = ctypes.windll.user32
    dwmapi = ctypes.windll.dwmapi
    dpi_ok = False
    try:
        user32.SetProcessDpiAwarenessContext.argtypes = [ctypes.c_void_p]
        user32.SetProcessDpiAwarenessContext.restype = wt.BOOL
        dpi_ok = bool(user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4)))
    except Exception:
        dpi_ok = False
    if not dpi_ok:
        try:
            shcore = ctypes.windll.shcore
            shcore.SetProcessDpiAwareness.argtypes = [ctypes.c_int]
            shcore.SetProcessDpiAwareness.restype = ctypes.c_long
            dpi_ok = (shcore.SetProcessDpiAwareness(2) == 0)
        except Exception:
            dpi_ok = False
    if not dpi_ok:
        try:
            user32.SetProcessDPIAware()
        except Exception:
            pass
    user32.GetDpiForWindow.argtypes = [wt.HWND]
    user32.GetDpiForWindow.restype = wt.UINT
    user32.IsWindow.argtypes = [wt.HWND]
    user32.IsWindow.restype = wt.BOOL
    user32.IsWindowVisible.argtypes = [wt.HWND]
    user32.IsWindowVisible.restype = wt.BOOL
    user32.IsZoomed.argtypes = [wt.HWND]
    user32.IsZoomed.restype = wt.BOOL
    user32.IsIconic.argtypes = [wt.HWND]
    user32.IsIconic.restype = wt.BOOL
    user32.ShowWindow.argtypes = [wt.HWND, ctypes.c_int]
    user32.ShowWindow.restype = wt.BOOL
    user32.GetWindowRect.argtypes = [wt.HWND, ctypes.POINTER(RECT)]
    user32.GetWindowRect.restype = wt.BOOL
    user32.SetWindowPos.argtypes = [wt.HWND, wt.HWND, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wt.UINT]
    user32.SetWindowPos.restype = wt.BOOL
    user32.GetForegroundWindow.argtypes = []
    user32.GetForegroundWindow.restype = wt.HWND
    user32.SetForegroundWindow.argtypes = [wt.HWND]
    user32.SetForegroundWindow.restype = wt.BOOL
    user32.GetWindowTextW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int
    user32.GetAsyncKeyState.argtypes = [ctypes.c_int]
    user32.GetAsyncKeyState.restype = ctypes.c_short
    user32.MonitorFromWindow.argtypes = [wt.HWND, wt.DWORD]
    user32.MonitorFromWindow.restype = wt.HMONITOR
    user32.GetMonitorInfoW.argtypes = [wt.HMONITOR, ctypes.POINTER(MONITORINFO)]
    user32.GetMonitorInfoW.restype = wt.BOOL
    user32.PostMessageW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
    user32.PostMessageW.restype = wt.BOOL
    dwmapi.DwmGetWindowAttribute.argtypes = [wt.HWND, wt.DWORD, ctypes.c_void_p, wt.DWORD]
    dwmapi.DwmGetWindowAttribute.restype = ctypes.c_long
    return user32, dwmapi


def normalize_layout(layout: str) -> str:
    val = str(layout or 'right').strip().lower()
    return val if val in VALID_LAYOUTS else 'right'


def compute_initial_rects(term_vis, work_area, is_zoomed, ratio=DEFAULT_RIGHT_RATIO, layout='right', top_ratio=DEFAULT_TOP_RATIO):
    """Compute initial visible rects (term_rect, sidebar_rect) without enlarging a floating terminal."""
    layout = normalize_layout(layout)
    wl, wt_, wr, wb = work_area
    ww, wh = wr - wl, wb - wt_

    if layout == 'top':
        tratio = max(0.25, min(0.60, float(top_ratio)))
        if is_zoomed:
            sh = max(MIN_SIDEBAR_H, int(round(wh * tratio)))
            th = max(MIN_TERM_H, wh - sh)
            sh = max(MIN_SIDEBAR_H, wh - th)
            return (wl, wt_ + sh, wr, wb), (wl, wt_, wr, wt_ + sh)

        tl, tt, tr, tb = term_vis
        tw = max(MIN_TERM_W, tr - tl)
        th = max(MIN_TERM_H, tb - tt)
        tl = max(wl, min(tl, wr - tw))
        tr = min(wr, tl + tw)

        desired_sh = int(round(th * (tratio / (1.0 - tratio))))
        sh = max(MIN_SIDEBAR_H, min(desired_sh, int(round(wh * 0.48)), 520))

        if tt - sh >= wt_:
            return (tl, tt, tr, tt + th), (tl, tt - sh, tr, tt)

        if th + sh <= wh:
            new_st = wt_
            new_sb = new_st + sh
            return (tl, new_sb, tr, new_sb + th), (tl, new_st, tr, new_sb)

        avail_sh = max(MIN_SIDEBAR_H, int(round(wh * tratio)))
        new_th = max(MIN_TERM_H, wh - avail_sh)
        avail_sh = max(MIN_SIDEBAR_H, wh - new_th)
        return (tl, wt_ + avail_sh, tr, wb), (tl, wt_, tr, wt_ + avail_sh)

    ratio = max(0.25, min(0.55, float(ratio)))

    if is_zoomed:
        sw = max(MIN_SIDEBAR_W, int(round(ww * ratio)))
        tw = max(MIN_TERM_W, ww - sw)
        return (wl, wt_, wl + tw, wb), (wl + tw, wt_, wr, wb)

    tl, tt, tr, tb = term_vis
    tw = max(MIN_TERM_W, tr - tl)
    th = max(MIN_HEIGHT, tb - tt)

    # Sidebar adapts to terminal height and proportional width without enlarging terminal
    desired_sw = int(round(tw * (ratio / (1.0 - ratio))))
    sw = max(360, min(desired_sw, int(round(ww * 0.45)), 760))

    if tr + sw <= wr:
        return (tl, tt, tr, tb), (tr, tt, tr + sw, tb)

    # If overflowing right edge, shift the unified pair left while preserving terminal size
    if tw + sw <= ww:
        new_tl = max(wl, wr - tw - sw)
        new_tr = new_tl + tw
        return (new_tl, tt, new_tr, tb), (new_tr, tt, new_tr + sw, tb)

    # Terminal itself is nearly full monitor width: keep its left/top/height and fit sidebar inside screen
    avail_sw = max(MIN_SIDEBAR_W, int(round(ww * ratio)))
    new_tw = max(MIN_TERM_W, ww - avail_sw)
    return (wl, tt, wl + new_tw, tb), (wl + new_tw, tt, wr, tb)


def compute_layout_switch_rects(cur_t, cur_s, work_area, target_layout, right_ratio=DEFAULT_RIGHT_RATIO, top_ratio=DEFAULT_TOP_RATIO):
    """Reflow the fused pair between 'right' and 'top' layouts inside their shared bounding box."""
    target = normalize_layout(target_layout)
    wl, wt_, wr, wb = work_area
    ww, wh = max(1, wr - wl), max(1, wb - wt_)

    box_l = min(cur_t[0], cur_s[0])
    box_t = min(cur_t[1], cur_s[1])
    box_r = max(cur_t[2], cur_s[2])
    box_b = max(cur_t[3], cur_s[3])

    box_w = min(ww, max(1, box_r - box_l))
    box_h = min(wh, max(1, box_b - box_t))

    if target == 'top':
        min_pair_h = min(wh, MIN_SIDEBAR_H + MIN_TERM_H)
        box_w = min(ww, max(box_w, MIN_TERM_W))
        box_h = min(wh, max(box_h, min_pair_h))
        box_l = max(wl, min(box_l, wr - box_w))
        box_t = max(wt_, min(box_t, wb - box_h))
        box_r = box_l + box_w
        box_b = box_t + box_h

        tratio = max(0.25, min(0.60, float(top_ratio)))
        sh = int(round(box_h * tratio))
        sh = max(MIN_SIDEBAR_H, min(sh, box_h - MIN_TERM_H))
        if sh < 1:
            sh = max(1, box_h // 2)
        split_y = box_t + sh
        new_s = (box_l, box_t, box_r, split_y)
        new_t = (box_l, split_y, box_r, box_b)
        return new_t, new_s

    min_pair_w = min(ww, MIN_TERM_W + MIN_SIDEBAR_W)
    box_w = min(ww, max(box_w, min_pair_w))
    box_h = min(wh, max(box_h, MIN_HEIGHT))
    box_l = max(wl, min(box_l, wr - box_w))
    box_t = max(wt_, min(box_t, wb - box_h))
    box_r = box_l + box_w
    box_b = box_t + box_h

    rratio = max(0.25, min(0.55, float(right_ratio)))
    sw = int(round(box_w * rratio))
    sw = max(MIN_SIDEBAR_W, min(sw, box_w - MIN_TERM_W))
    if sw < 1:
        sw = max(1, box_w // 3)
    split_x = box_r - sw
    new_t = (box_l, box_t, split_x, box_b)
    new_s = (split_x, box_t, box_r, box_b)
    return new_t, new_s


def solve_dock_step(prev_t, cur_t, prev_s, cur_s, layout='right'):
    """Given previous and current visible rects (L,T,R,B), return (new_t, new_s) or (None, None)."""
    layout = normalize_layout(layout)
    t_changed = any(abs(cur_t[i] - prev_t[i]) > EPS for i in range(4))
    s_changed = any(abs(cur_s[i] - prev_s[i]) > EPS for i in range(4))
    if not t_changed and not s_changed:
        return None, None

    if layout == 'top':
        if t_changed and s_changed:
            ctl, ctt, ctr, ctb = cur_t
            sh = max(MIN_SIDEBAR_H, cur_s[3] - cur_s[1])
            new_s = (ctl, ctt - sh, ctr, ctt)
            if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
                return None, None
            return None, new_s

        if t_changed:
            ptl, ptt, ptr, ptb = prev_t
            ctl, ctt, ctr, ctb = cur_t
            psl, pst, psr, psb = prev_s

            dL = ctl - ptl
            dT = ctt - ptt
            dR = ctr - ptr
            dB = ctb - ptb

            # Pure move of terminal -> anchor sidebar directly above terminal
            if abs(dL - dR) <= EPS and abs(dT - dB) <= EPS:
                sh = max(MIN_SIDEBAR_H, psb - pst)
                new_s = (ctl, ctt - sh, ctr, ctt)
                if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
                    return None, None
                return None, new_s

            # Resize of terminal: keep outer top edge (pst) FIXED when dragging the horizontal seam
            new_sb = ctt
            new_st = pst
            if new_sb - new_st < MIN_SIDEBAR_H:
                new_st = new_sb - MIN_SIDEBAR_H
            new_s = (ctl, new_st, ctr, new_sb)
            if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
                return None, None
            return None, new_s

        # Sidebar changed in top layout
        ptl, ptt, ptr, ptb = prev_t
        psl, pst, psr, psb = prev_s
        csl, cst, csr, csb = cur_s

        dL = csl - psl
        dT = cst - pst
        dR = csr - psr
        dB = csb - psb

        # Pure move of sidebar -> anchor terminal directly below sidebar
        if abs(dL - dR) <= EPS and abs(dT - dB) <= EPS:
            th = max(MIN_TERM_H, ptb - ptt)
            new_t = (csl, csb, csr, csb + th)
            if all(abs(new_t[i] - cur_t[i]) <= EPS for i in range(4)):
                return None, None
            return new_t, None

        # Resize of sidebar: keep outer bottom edge (ptb) FIXED when dragging the horizontal seam
        new_tt = csb
        new_tb = ptb
        if new_tb - new_tt < MIN_TERM_H:
            new_tb = new_tt + MIN_TERM_H
        new_t = (csl, new_tt, csr, new_tb)
        if all(abs(new_t[i] - cur_t[i]) <= EPS for i in range(4)):
            return None, None
        return new_t, None

    # Default 'right' layout
    # Simultaneous change (e.g., streaming resolution/DPI change or monitor transfer):
    # re-anchor sidebar cleanly flush to terminal's new visible rect.
    if t_changed and s_changed:
        ctl, ctt, ctr, ctb = cur_t
        sw = max(MIN_SIDEBAR_W, cur_s[2] - cur_s[0])
        new_s = (ctr, ctt, ctr + sw, ctb)
        if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
            return None, None
        return None, new_s

    if t_changed:
        ptl, ptt, ptr, ptb = prev_t
        ctl, ctt, ctr, ctb = cur_t
        psl, pst, psr, psb = prev_s

        dL = ctl - ptl
        dT = ctt - ptt
        dR = ctr - ptr
        dB = ctb - ptb

        # Pure move of terminal -> anchor sidebar directly to terminal's exact right/top/bottom
        # (absolute invariant prevents any accumulated drift or post-streaming offset).
        if abs(dL - dR) <= EPS and abs(dT - dB) <= EPS:
            sw = max(MIN_SIDEBAR_W, psr - psl)
            new_s = (ctr, ctt, ctr + sw, ctb)
            if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
                return None, None
            return None, new_s

        # Resize of terminal: keep outer right edge (psr) FIXED when dragging the seam (dR != 0)
        new_sl = ctr
        new_sr = psr
        if new_sr - new_sl < MIN_SIDEBAR_W:
            new_sr = new_sl + MIN_SIDEBAR_W
        new_s = (new_sl, ctt, new_sr, ctb)
        if all(abs(new_s[i] - cur_s[i]) <= EPS for i in range(4)):
            return None, None
        return None, new_s

    # Sidebar changed
    ptl, ptt, ptr, ptb = prev_t
    psl, pst, psr, psb = prev_s
    csl, cst, csr, csb = cur_s

    dL = csl - psl
    dT = cst - pst
    dR = csr - psr
    dB = csb - psb

    # Pure move of sidebar -> anchor terminal directly to sidebar's exact left/top/bottom
    if abs(dL - dR) <= EPS and abs(dT - dB) <= EPS:
        tw = max(MIN_TERM_W, ptr - ptl)
        new_t = (csl - tw, cst, csl, csb)
        if all(abs(new_t[i] - cur_t[i]) <= EPS for i in range(4)):
            return None, None
        return new_t, None

    # Resize of sidebar: keep outer left edge (ptl) FIXED when dragging the seam (dL != 0)
    new_tl = ptl
    new_tr = csl
    if new_tr - new_tl < MIN_TERM_W:
        new_tl = new_tr - MIN_TERM_W
    new_t = (new_tl, cst, new_tr, csb)
    if all(abs(new_t[i] - cur_t[i]) <= EPS for i in range(4)):
        return None, None
    return new_t, None


class WindowDocker:
    """Fuses Windows Terminal and the Edge sidebar into a single seamless window."""

    SWP_NOZORDER = 0x0004
    SWP_NOACTIVATE = 0x0010
    SWP_NOMOVE = 0x0002
    SWP_NOSIZE = 0x0001
    WM_CLOSE = 0x0010
    HWND_TOPMOST = ctypes.c_void_p(-1)
    HWND_NOTOPMOST = ctypes.c_void_p(-2)
    DWMWA_EXTENDED_FRAME_BOUNDS = 9

    def __init__(self, on_edge_closed=None, on_term_title_changed=None):
        self.enabled = (os.name == 'nt')
        self.on_edge_closed = on_edge_closed
        self.on_term_title_changed = on_term_title_changed
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = None
        self.term_hwnd = 0
        self.edge_hwnd = 0
        self.topmost = False
        self.layout = 'right'
        self.right_ratio = DEFAULT_RIGHT_RATIO
        self.top_ratio = DEFAULT_TOP_RATIO
        self._layout_gen = 0
        self._pending_reflow = False
        self.prev_t = None
        self.prev_s = None
        self.last_fg = 0
        self.last_t_min = False
        self.last_e_min = False
        self.last_term_title = ''
        self.last_display_sig = None
        if self.enabled:
            self.u32, self.dwm = _setup_win32()

    def _remember_ratio(self, rect_t, rect_s, layout):
        if not rect_t or not rect_s:
            return
        if layout == 'right':
            tw = max(0, rect_t[2] - rect_t[0])
            sw = max(0, rect_s[2] - rect_s[0])
            total = tw + sw
            if total > 0:
                self.right_ratio = max(0.25, min(0.55, sw / float(total)))
        elif layout == 'top':
            th = max(0, rect_t[3] - rect_t[1])
            sh = max(0, rect_s[3] - rect_s[1])
            total = th + sh
            if total > 0:
                self.top_ratio = max(0.25, min(0.60, sh / float(total)))

    def set_layout(self, layout: str) -> str:
        target = normalize_layout(layout)
        with self._lock:
            prev_layout = self.layout
            th = self.term_hwnd
            eh = self.edge_hwnd
            is_top = self.topmost
            if target == prev_layout:
                return self.layout

            self.layout = target
            self._layout_gen += 1

            if (
                self.enabled
                and th
                and eh
                and self.u32.IsWindow(th)
                and self.u32.IsWindow(eh)
            ):
                t_min = bool(self.u32.IsIconic(th))
                e_min = bool(self.u32.IsIconic(eh))
                if not t_min and not e_min:
                    if self.u32.IsZoomed(th):
                        self.u32.ShowWindow(th, 9)
                    if self.u32.IsZoomed(eh):
                        self.u32.ShowWindow(eh, 9)
                    cur_t = self._vis_rect(th)
                    cur_s = self._vis_rect(eh)
                    if cur_t and cur_s:
                        self._remember_ratio(cur_t, cur_s, prev_layout)
                        work = self._monitor_work(th)
                        new_t, new_s = compute_layout_switch_rects(
                            cur_t,
                            cur_s,
                            work,
                            target_layout=target,
                            right_ratio=self.right_ratio,
                            top_ratio=self.top_ratio,
                        )
                        self._set_vis_rect(th, new_t)
                        self._set_vis_rect(eh, new_s)
                        if is_top:
                            self._apply_topmost_hwnd(th, True)
                            self._apply_topmost_hwnd(eh, True)
                        self.prev_t = self._vis_rect(th) or new_t
                        self.prev_s = self._vis_rect(eh) or new_s
                        self.last_display_sig = self._display_sig(th, eh)
                        self._pending_reflow = False
                else:
                    self._pending_reflow = True
            return self.layout

    def _apply_topmost_hwnd(self, hwnd, enabled: bool):
        if not self.enabled or not hwnd or not self.u32.IsWindow(hwnd):
            return
        z = self.HWND_TOPMOST if enabled else self.HWND_NOTOPMOST
        self.u32.SetWindowPos(hwnd, z, 0, 0, 0, 0, self.SWP_NOMOVE | self.SWP_NOSIZE | self.SWP_NOACTIVATE)

    def set_topmost(self, enabled: bool) -> bool:
        with self._lock:
            self.topmost = bool(enabled)
            th = self.term_hwnd
            eh = self.edge_hwnd
        if self.enabled:
            if th and not self.u32.IsIconic(th):
                self._apply_topmost_hwnd(th, self.topmost)
            if eh and not self.u32.IsIconic(eh):
                self._apply_topmost_hwnd(eh, self.topmost)
        return self.topmost

    def _display_sig(self, th, eh):
        if not self.enabled:
            return None
        try:
            tdpi = int(self.u32.GetDpiForWindow(th))
            edpi = int(self.u32.GetDpiForWindow(eh))
        except Exception:
            tdpi, edpi = 0, 0
        return (self._monitor_work(th), tdpi, edpi)

    def _window_title(self, hwnd) -> str:
        if not self.enabled or not hwnd:
            return ''
        buf = ctypes.create_unicode_buffer(512)
        n = self.u32.GetWindowTextW(hwnd, buf, 512)
        return buf.value[:n] if n > 0 else ''

    def focus_terminal(self):
        with self._lock:
            th = self.term_hwnd
        if self.enabled and th and self.u32.IsWindow(th):
            if self.u32.IsIconic(th):
                self.u32.ShowWindow(th, 9)
            self.u32.SetForegroundWindow(th)
            return True
        return False

    def _raw_rect(self, hwnd):
        r = RECT()
        if not self.u32.GetWindowRect(hwnd, ctypes.byref(r)):
            return None
        return (r.left, r.top, r.right, r.bottom)

    def _vis_rect(self, hwnd):
        r = RECT()
        hr = self.dwm.DwmGetWindowAttribute(
            hwnd, self.DWMWA_EXTENDED_FRAME_BOUNDS, ctypes.byref(r), ctypes.sizeof(r)
        )
        if hr == 0:
            return (r.left, r.top, r.right, r.bottom)
        return self._raw_rect(hwnd)

    def _insets(self, hwnd):
        raw = self._raw_rect(hwnd)
        vis = self._vis_rect(hwnd)
        if not raw or not vis:
            return (0, 0, 0, 0)
        vals = (vis[0] - raw[0], vis[1] - raw[1], raw[2] - vis[2], raw[3] - vis[3])
        # Guard against transient DPI-transition mismatches where raw vs DWM diverge wildly
        if any(v < -4 or v > 32 for v in vals):
            return (0, 0, 0, 0)
        return vals

    def _set_vis_rect(self, hwnd, vrect):
        inL, inT, inR, inB = self._insets(hwnd)
        rl = vrect[0] - inL
        rt = vrect[1] - inT
        rw = (vrect[2] - vrect[0]) + inL + inR
        rh = (vrect[3] - vrect[1]) + inT + inB
        self.u32.SetWindowPos(hwnd, 0, rl, rt, rw, rh, self.SWP_NOZORDER | self.SWP_NOACTIVATE)

    def _monitor_work(self, hwnd):
        mon = self.u32.MonitorFromWindow(hwnd, 2)
        mi = MONITORINFO()
        mi.cbSize = ctypes.sizeof(MONITORINFO)
        if self.u32.GetMonitorInfoW(mon, ctypes.byref(mi)):
            w = mi.rcWork
            return (w.left, w.top, w.right, w.bottom)
        return (0, 0, 1920, 1040)

    def attach(self, term_hwnd: int, edge_hwnd: int, ratio: float = DEFAULT_RIGHT_RATIO, layout: str = 'right'):
        if not self.enabled or not term_hwnd or not edge_hwnd:
            return False
        if not self.u32.IsWindow(term_hwnd) or not self.u32.IsWindow(edge_hwnd):
            return False

        with self._lock:
            self.term_hwnd = int(term_hwnd)
            self.edge_hwnd = int(edge_hwnd)
            self.layout = normalize_layout(layout)
            self.right_ratio = max(0.25, min(0.55, float(ratio)))
            self._layout_gen += 1
            self._pending_reflow = False
            is_zoomed = bool(self.u32.IsZoomed(self.term_hwnd))
            work = self._monitor_work(self.term_hwnd)
            t_vis = self._vis_rect(self.term_hwnd) or work

            new_t, new_s = compute_initial_rects(
                t_vis,
                work,
                is_zoomed,
                ratio=self.right_ratio,
                layout=self.layout,
                top_ratio=self.top_ratio,
            )
            if is_zoomed:
                self.u32.ShowWindow(self.term_hwnd, 9)
                self._set_vis_rect(self.term_hwnd, new_t)
            elif new_t != t_vis:
                self._set_vis_rect(self.term_hwnd, new_t)

            if self.u32.IsZoomed(self.edge_hwnd):
                self.u32.ShowWindow(self.edge_hwnd, 9)
            self._set_vis_rect(self.edge_hwnd, new_s)

            # Place sidebar right behind terminal in Z-order and keep terminal focused
            self.u32.SetWindowPos(
                self.edge_hwnd, self.term_hwnd, 0, 0, 0, 0,
                self.SWP_NOMOVE | self.SWP_NOSIZE | self.SWP_NOACTIVATE,
            )
            if self.topmost:
                self._apply_topmost_hwnd(self.term_hwnd, True)
                self._apply_topmost_hwnd(self.edge_hwnd, True)
            self.u32.SetForegroundWindow(self.term_hwnd)
            self.prev_t = self._vis_rect(self.term_hwnd)
            self.prev_s = self._vis_rect(self.edge_hwnd)
            self.last_t_min = bool(self.u32.IsIconic(self.term_hwnd))
            self.last_e_min = bool(self.u32.IsIconic(self.edge_hwnd))
            self.last_term_title = self._window_title(self.term_hwnd)
            self.last_display_sig = self._display_sig(self.term_hwnd, self.edge_hwnd)

        if not self._thread or not self._thread.is_alive():
            self._stop.clear()
            self._thread = threading.Thread(target=self._loop, daemon=True)
            self._thread.start()
        return True

    def close_sidebar_window(self) -> bool:
        with self._lock:
            eh = self.edge_hwnd
        if self.enabled and eh and self.u32.IsWindow(eh):
            try:
                return bool(self.u32.PostMessageW(eh, self.WM_CLOSE, 0, 0))
            except Exception:
                return False
        return False

    def stop(self, close_edge: bool = False):
        self._stop.set()
        with self._lock:
            was_top = self.topmost
            th = self.term_hwnd
            eh = self.edge_hwnd
            self.topmost = False
        if was_top and self.enabled:
            self._apply_topmost_hwnd(th, False)
            self._apply_topmost_hwnd(eh, False)
        if close_edge and self.enabled and eh and self.u32.IsWindow(eh):
            try:
                self.u32.PostMessageW(eh, self.WM_CLOSE, 0, 0)
            except Exception:
                pass

    def _loop(self):
        while not self._stop.is_set():
            with self._lock:
                th = self.term_hwnd
                eh = self.edge_hwnd
            if not th or not eh:
                time.sleep(0.1)
                continue
            if not self.u32.IsWindow(eh):
                if self.on_edge_closed:
                    self.on_edge_closed()
                break
            if not self.u32.IsWindow(th):
                time.sleep(0.2)
                continue

            if self.on_term_title_changed:
                cur_title = self._window_title(th)
                if cur_title and cur_title != self.last_term_title:
                    self.last_term_title = cur_title
                    try:
                        self.on_term_title_changed(cur_title)
                    except Exception:
                        pass

            t_min = bool(self.u32.IsIconic(th))
            e_min = bool(self.u32.IsIconic(eh))
            with self._lock:
                is_top = self.topmost

            # Allow independent minimize of either window while keeping the visible partner on top
            if t_min != self.last_t_min or e_min != self.last_e_min:
                was_either_min = self.last_t_min or self.last_e_min
                self.last_t_min = t_min
                self.last_e_min = e_min
                if is_top:
                    if not t_min:
                        self._apply_topmost_hwnd(th, True)
                    if not e_min:
                        self._apply_topmost_hwnd(eh, True)
                if was_either_min and not t_min and not e_min:
                    time.sleep(0.05)
                    with self._lock:
                        cur_t = self._vis_rect(th)
                        cur_s = self._vis_rect(eh)
                        if self._pending_reflow and cur_t and cur_s:
                            work = self._monitor_work(th)
                            new_t, new_s = compute_layout_switch_rects(
                                cur_t,
                                cur_s,
                                work,
                                target_layout=self.layout,
                                right_ratio=self.right_ratio,
                                top_ratio=self.top_ratio,
                            )
                            self._set_vis_rect(th, new_t)
                            self._set_vis_rect(eh, new_s)
                            self._pending_reflow = False
                            cur_t = self._vis_rect(th) or new_t
                            cur_s = self._vis_rect(eh) or new_s
                        self.prev_t = cur_t
                        self.prev_s = cur_s
                time.sleep(0.05)
                continue

            if t_min or e_min:
                if is_top:
                    if not t_min:
                        self._apply_topmost_hwnd(th, True)
                    if not e_min:
                        self._apply_topmost_hwnd(eh, True)
                time.sleep(0.1)
                continue

            # Auto re-anchor if display resolution or DPI changed (e.g., remote streaming)
            disp_sig = self._display_sig(th, eh)
            if self.last_display_sig is not None and disp_sig != self.last_display_sig:
                self.last_display_sig = disp_sig
                time.sleep(0.25)
                with self._lock:
                    cur_t = self._vis_rect(th)
                    cur_s = self._vis_rect(eh)
                    if cur_t and cur_s:
                        work = disp_sig[0]
                        if self.layout == 'top':
                            wh = work[3] - work[1]
                            sh = max(MIN_SIDEBAR_H, min(cur_s[3] - cur_s[1], int(round(wh * 0.60))))
                            new_st = cur_t[1] - sh
                            if new_st < work[1]:
                                new_t, new_s = compute_layout_switch_rects(
                                    cur_t, cur_s, work, target_layout='top',
                                    right_ratio=self.right_ratio, top_ratio=self.top_ratio,
                                )
                                self._set_vis_rect(th, new_t)
                                self._set_vis_rect(eh, new_s)
                            else:
                                new_s = (cur_t[0], new_st, cur_t[2], cur_t[1])
                                self._set_vis_rect(eh, new_s)
                        else:
                            ww = work[2] - work[0]
                            sw = max(MIN_SIDEBAR_W, min(cur_s[2] - cur_s[0], int(round(ww * 0.55))))
                            new_s = (cur_t[2], cur_t[1], cur_t[2] + sw, cur_t[3])
                            self._set_vis_rect(eh, new_s)
                        if self.topmost:
                            self._apply_topmost_hwnd(th, True)
                            self._apply_topmost_hwnd(eh, True)
                        self.prev_t = self._vis_rect(th) or cur_t
                        self.prev_s = self._vis_rect(eh) or cur_s
                continue

            # Keep Z-order paired when switching focus to either window
            fg = self.u32.GetForegroundWindow()
            if fg != self.last_fg:
                self.last_fg = fg
                if fg == th:
                    if is_top:
                        self._apply_topmost_hwnd(th, True)
                    self.u32.SetWindowPos(eh, th, 0, 0, 0, 0, self.SWP_NOMOVE | self.SWP_NOSIZE | self.SWP_NOACTIVATE)
                elif fg == eh:
                    if is_top:
                        self._apply_topmost_hwnd(eh, True)
                    self.u32.SetWindowPos(th, eh, 0, 0, 0, 0, self.SWP_NOMOVE | self.SWP_NOSIZE | self.SWP_NOACTIVATE)

            with self._lock:
                cur_layout = self.layout
                cur_t = self._vis_rect(th)
                cur_s = self._vis_rect(eh)
                if cur_t and cur_s and self.prev_t and self.prev_s:
                    new_t, new_s = solve_dock_step(self.prev_t, cur_t, self.prev_s, cur_s, layout=cur_layout)
                    if new_s is not None:
                        self._set_vis_rect(eh, new_s)
                        self.prev_t = cur_t
                        self.prev_s = self._vis_rect(eh) or new_s
                        self._remember_ratio(self.prev_t, self.prev_s, cur_layout)
                    elif new_t is not None:
                        self._set_vis_rect(th, new_t)
                        self.prev_t = self._vis_rect(th) or new_t
                        self.prev_s = cur_s
                        self._remember_ratio(self.prev_t, self.prev_s, cur_layout)
                    else:
                        self.prev_t = cur_t
                        self.prev_s = cur_s

            dragging = bool(self.u32.GetAsyncKeyState(0x01) & 0x8000)
            time.sleep(0.016 if dragging else 0.05)
