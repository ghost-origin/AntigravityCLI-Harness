import ctypes
import os
import shutil
import subprocess


class _MEMORYSTATUSEX(ctypes.Structure):
    _fields_ = [
        ('dwLength', ctypes.c_uint32),
        ('dwMemoryLoad', ctypes.c_uint32),
        ('ullTotalPhys', ctypes.c_uint64),
        ('ullAvailPhys', ctypes.c_uint64),
        ('ullTotalPageFile', ctypes.c_uint64),
        ('ullAvailPageFile', ctypes.c_uint64),
        ('ullTotalVirtual', ctypes.c_uint64),
        ('ullAvailVirtual', ctypes.c_uint64),
        ('ullAvailExtendedVirtual', ctypes.c_uint64),
    ]


class _NvmlUtilization(ctypes.Structure):
    _fields_ = [('gpu', ctypes.c_uint), ('memory', ctypes.c_uint)]


class _NvmlMemory(ctypes.Structure):
    _fields_ = [
        ('total', ctypes.c_uint64),
        ('free', ctypes.c_uint64),
        ('used', ctypes.c_uint64),
    ]


class SystemMonitor:
    """Lightweight Windows RAM + NVIDIA GPU (NVML ctypes with nvidia-smi fallback) monitor."""

    def __init__(self):
        self._nvml = None
        self._nvml_handle = None
        self._gpu_name = ''
        self._nvidia_smi = ''
        self._init_gpu()

    def _init_gpu(self):
        if os.name == 'nt':
            nvml_candidates = [
                'nvml.dll',
                os.path.join(os.environ.get('SystemRoot', r'C:\Windows'), 'System32', 'nvml.dll'),
            ]
            for dll_path in nvml_candidates:
                try:
                    nvml = ctypes.WinDLL(dll_path)
                    if nvml.nvmlInit_v2() == 0:
                        handle = ctypes.c_void_p()
                        if nvml.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(handle)) == 0:
                            self._nvml = nvml
                            self._nvml_handle = handle
                            name_buf = ctypes.create_string_buffer(128)
                            try:
                                if nvml.nvmlDeviceGetName(handle, name_buf, 128) == 0:
                                    self._gpu_name = name_buf.value.decode('utf-8', errors='replace')
                            except Exception:
                                pass
                            return
                except Exception:
                    continue
        self._nvidia_smi = shutil.which('nvidia-smi') or ''

    def _read_ram(self) -> dict:
        if os.name != 'nt':
            return {'ram_pct': None, 'ram_used_gb': 0.0, 'ram_total_gb': 0.0}
        try:
            m = _MEMORYSTATUSEX()
            m.dwLength = ctypes.sizeof(m)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(m)):
                total_gb = round(m.ullTotalPhys / (1024 ** 3), 1)
                used_gb = round((m.ullTotalPhys - m.ullAvailPhys) / (1024 ** 3), 1)
                return {
                    'ram_pct': int(m.dwMemoryLoad),
                    'ram_used_gb': used_gb,
                    'ram_total_gb': total_gb,
                }
        except Exception:
            pass
        return {'ram_pct': None, 'ram_used_gb': 0.0, 'ram_total_gb': 0.0}

    def _read_gpu(self) -> dict:
        if self._nvml and self._nvml_handle:
            try:
                util = _NvmlUtilization()
                mem = _NvmlMemory()
                r1 = self._nvml.nvmlDeviceGetUtilizationRates(self._nvml_handle, ctypes.byref(util))
                r2 = self._nvml.nvmlDeviceGetMemoryInfo(self._nvml_handle, ctypes.byref(mem))
                if r1 == 0 and r2 == 0 and mem.total > 0:
                    vram_pct = int(round((mem.used / mem.total) * 100.0))
                    return {
                        'gpu_available': True,
                        'gpu_name': self._gpu_name,
                        'gpu_pct': int(util.gpu),
                        'vram_pct': max(0, min(100, vram_pct)),
                        'vram_used_gb': round(mem.used / (1024 ** 3), 1),
                        'vram_total_gb': round(mem.total / (1024 ** 3), 1),
                    }
            except Exception:
                pass

        if self._nvidia_smi:
            try:
                flags = 0x08000000 if os.name == 'nt' else 0
                res = subprocess.run(
                    [self._nvidia_smi, '--query-gpu=utilization.gpu,memory.used,memory.total,name', '--format=csv,noheader,nounits'],
                    capture_output=True, text=True, timeout=2, creationflags=flags,
                )
                if res.returncode == 0 and res.stdout.strip():
                    parts = [p.strip() for p in res.stdout.strip().splitlines()[0].split(',')]
                    if len(parts) >= 3:
                        gpu_pct = int(float(parts[0]))
                        used_mb = float(parts[1])
                        total_mb = float(parts[2])
                        vram_pct = int(round((used_mb / total_mb) * 100.0)) if total_mb > 0 else 0
                        return {
                            'gpu_available': True,
                            'gpu_name': parts[3] if len(parts) >= 4 else self._gpu_name,
                            'gpu_pct': max(0, min(100, gpu_pct)),
                            'vram_pct': max(0, min(100, vram_pct)),
                            'vram_used_gb': round(used_mb / 1024.0, 1),
                            'vram_total_gb': round(total_mb / 1024.0, 1),
                        }
            except Exception:
                pass

        return {'gpu_available': False, 'gpu_name': '', 'gpu_pct': None, 'vram_pct': None, 'vram_used_gb': 0.0, 'vram_total_gb': 0.0}

    def sample(self) -> dict:
        out = {}
        out.update(self._read_ram())
        out.update(self._read_gpu())
        return out

    def close(self):
        if self._nvml:
            try:
                self._nvml.nvmlShutdown()
            except Exception:
                pass
            self._nvml = None
            self._nvml_handle = None
