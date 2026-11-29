param(
    [Parameter(Mandatory = $true)][int]$ProcessId,
    [string]$Text = '',
    [string]$TextBase64 = '',
    [string]$LogFile = '',
    [int]$EnterCount = 1,
    [int]$CharDelayMs = 0,
    [int]$EnterDelayMs = 180,
    [string]$AltKey = '',
    [int]$AltDelayMs = 150,
    [switch]$Escape
)

$ErrorActionPreference = 'Continue'

if ($TextBase64) {
    $Text = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($TextBase64))
}
$altChar = [char]0
if ($AltKey) {
    $trimmedAlt = $AltKey.Trim()
    if ($trimmedAlt.Length -ne 1) {
        Write-Error '-AltKey must be a single character (for example "m").'
        exit 1
    }
    $altChar = $trimmedAlt[0]
}
if (-not $Text -and $EnterCount -le 0 -and $altChar -eq [char]0 -and -not $Escape) {
    Write-Error 'Either -Text, -TextBase64, -EnterCount > 0, -AltKey, or -Escape must be provided.'
    exit 1
}

if (-not $LogFile) {
    $scriptsRoot = Split-Path $PSScriptRoot -Parent
    $repoRoot = Split-Path $scriptsRoot -Parent
    $LogFile = Join-Path $repoRoot 'logs\send_console_input.log'
}

Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class ConsoleInject {
    public static int LastStage = 0;
    public static int LastError = 0;

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FreeConsole();

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool AttachConsole(uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool WriteConsoleInputW(IntPtr hConsoleInput, INPUT_RECORD[] lpBuffer, uint nLength, out uint lpNumberOfEventsWritten);

    [DllImport("user32.dll")]
    public static extern uint MapVirtualKeyW(uint uCode, uint uMapType);

    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
    public struct INPUT_RECORD {
        [FieldOffset(0)] public ushort EventType;
        [FieldOffset(4)] public KEY_EVENT_RECORD KeyEvent;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct KEY_EVENT_RECORD {
        public int bKeyDown;
        public ushort wRepeatCount;
        public ushort wVirtualKeyCode;
        public ushort wVirtualScanCode;
        public char UnicodeChar;
        public uint dwControlKeyState;
    }

    static INPUT_RECORD Make(char c, bool down) {
        INPUT_RECORD r = new INPUT_RECORD();
        r.EventType = 1;
        r.KeyEvent.bKeyDown = down ? 1 : 0;
        r.KeyEvent.wRepeatCount = 1;
        r.KeyEvent.wVirtualKeyCode = (c == '\r') ? (ushort)0x0D : (ushort)0;
        r.KeyEvent.wVirtualScanCode = 0;
        r.KeyEvent.UnicodeChar = c;
        r.KeyEvent.dwControlKeyState = 0;
        return r;
    }

    static INPUT_RECORD MakeRaw(bool down, ushort vk, ushort scan, char ch, uint ctrlState) {
        INPUT_RECORD r = new INPUT_RECORD();
        r.EventType = 1;
        r.KeyEvent.bKeyDown = down ? 1 : 0;
        r.KeyEvent.wRepeatCount = 1;
        r.KeyEvent.wVirtualKeyCode = vk;
        r.KeyEvent.wVirtualScanCode = scan;
        r.KeyEvent.UnicodeChar = ch;
        r.KeyEvent.dwControlKeyState = ctrlState;
        return r;
    }

    static bool WriteAltCombo(IntPtr handle, char altKey) {
        char lower = char.ToLowerInvariant(altKey);
        char upper = char.ToUpperInvariant(altKey);
        ushort vk = (upper >= 'A' && upper <= 'Z') || (upper >= '0' && upper <= '9') ? (ushort)upper : (ushort)0;
        ushort scan = 0;
        if (vk != 0) {
            try { scan = (ushort)MapVirtualKeyW(vk, 0); } catch { scan = 0; }
            if (scan == 0 && vk == 0x4D) scan = 0x32;
        }
        const uint LEFT_ALT_PRESSED = 0x0002;
        INPUT_RECORD[] seq = new INPUT_RECORD[] {
            MakeRaw(true,  0x12, 0x38, '\0',  LEFT_ALT_PRESSED),
            MakeRaw(true,  vk,   scan, lower, LEFT_ALT_PRESSED),
            MakeRaw(false, vk,   scan, lower, LEFT_ALT_PRESSED),
            MakeRaw(false, 0x12, 0x38, '\0',  0)
        };
        uint written;
        return WriteConsoleInputW(handle, seq, (uint)seq.Length, out written);
    }

    public static bool Send(uint pid, string text, int enterCount, int charDelayMs, int enterDelayMs, char altKey, int altDelayMs, bool sendEscape) {
        LastStage = 0;
        LastError = 0;
        FreeConsole();
        if (!AttachConsole(pid)) {
            LastStage = 1;
            LastError = Marshal.GetLastWin32Error();
            return false;
        }
        IntPtr handle = CreateFileW("CONIN$", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (handle == IntPtr.Zero || handle == (IntPtr)(-1)) {
            LastStage = 2;
            LastError = Marshal.GetLastWin32Error();
            FreeConsole();
            return false;
        }
        bool ok = true;
        uint written;
        bool hadPriorInput = (text.Length > 0 || enterCount > 0);
        if (hadPriorInput) {
            if (charDelayMs <= 0 && enterCount <= 1) {
                List<INPUT_RECORD> records = new List<INPUT_RECORD>();
                foreach (char c in text) {
                    records.Add(Make(c, true));
                    records.Add(Make(c, false));
                }
                if (enterCount == 1) {
                    records.Add(Make('\r', true));
                    records.Add(Make('\r', false));
                }
                ok = WriteConsoleInputW(handle, records.ToArray(), (uint)records.Count, out written);
            }
            else {
                foreach (char c in text) {
                    INPUT_RECORD[] pair = new INPUT_RECORD[] { Make(c, true), Make(c, false) };
                    ok = WriteConsoleInputW(handle, pair, 2, out written);
                    if (!ok) break;
                    if (charDelayMs > 0) System.Threading.Thread.Sleep(charDelayMs);
                }
                for (int i = 0; ok && i < enterCount; i++) {
                    if (enterDelayMs > 0) System.Threading.Thread.Sleep(enterDelayMs);
                    INPUT_RECORD[] cr = new INPUT_RECORD[] { Make('\r', true), Make('\r', false) };
                    ok = WriteConsoleInputW(handle, cr, 2, out written);
                }
            }
        }
        if (ok && altKey != '\0') {
            if (hadPriorInput && altDelayMs > 0) System.Threading.Thread.Sleep(altDelayMs);
            ok = WriteAltCombo(handle, altKey);
            hadPriorInput = true;
        }
        if (ok && sendEscape) {
            if (hadPriorInput && altDelayMs > 0) System.Threading.Thread.Sleep(altDelayMs);
            INPUT_RECORD[] esc = new INPUT_RECORD[] {
                MakeRaw(true,  0x1B, 0x01, '\x1b', 0),
                MakeRaw(false, 0x1B, 0x01, '\x1b', 0)
            };
            ok = WriteConsoleInputW(handle, esc, (uint)esc.Length, out written);
        }
        if (!ok) {
            LastStage = 3;
            LastError = Marshal.GetLastWin32Error();
        }
        CloseHandle(handle);
        FreeConsole();
        return ok;
    }
}
"@

$result = [ConsoleInject]::Send([uint32]$ProcessId, $Text, $EnterCount, $CharDelayMs, $EnterDelayMs, $altChar, $AltDelayMs, [bool]$Escape)
$altLabel = if ($altChar -ne [char]0) { [string]$altChar } else { '' }
$escLabel = if ($Escape) { '1' } else { '0' }
$line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' pid=' + $ProcessId + ' ok=' + $result +
    ' stage=' + [ConsoleInject]::LastStage + ' err=' + [ConsoleInject]::LastError +
    ' enters=' + $EnterCount + ' alt=' + $altLabel + ' esc=' + $escLabel + ' text=' + $Text
$dir = Split-Path $LogFile -Parent
try {
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
} catch {}
if (-not $result) {
    exit 1
}
exit 0
