param(
    [Parameter(Mandatory = $true)][int]$ProcessId,
    [int]$MaxLines = 80
)

$ErrorActionPreference = 'Stop'

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;

public class ConsoleScreenReader {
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

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetConsoleScreenBufferInfo(IntPtr hConsoleOutput, out CONSOLE_SCREEN_BUFFER_INFO lpInfo);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool ReadConsoleOutputCharacterW(IntPtr hConsoleOutput, [Out] StringBuilder lpCharacter,
        uint nLength, COORD dwReadCoord, out uint lpNumberOfCharsRead);

    [StructLayout(LayoutKind.Sequential)]
    public struct COORD { public short X; public short Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct SMALL_RECT { public short Left; public short Top; public short Right; public short Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct CONSOLE_SCREEN_BUFFER_INFO {
        public COORD dwSize;
        public COORD dwCursorPosition;
        public ushort wAttributes;
        public SMALL_RECT srWindow;
        public COORD dwMaximumWindowSize;
    }

    public static string Capture(uint pid, int maxLines) {
        LastStage = 0;
        LastError = 0;
        FreeConsole();
        if (!AttachConsole(pid)) {
            LastStage = 1;
            LastError = Marshal.GetLastWin32Error();
            return null;
        }
        IntPtr handle = CreateFileW("CONOUT$", 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (handle == IntPtr.Zero || handle == (IntPtr)(-1)) {
            LastStage = 2;
            LastError = Marshal.GetLastWin32Error();
            FreeConsole();
            return null;
        }
        CONSOLE_SCREEN_BUFFER_INFO info;
        if (!GetConsoleScreenBufferInfo(handle, out info)) {
            LastStage = 3;
            LastError = Marshal.GetLastWin32Error();
            CloseHandle(handle);
            FreeConsole();
            return null;
        }
        int bottom = Math.Min((int)info.dwSize.Y - 1, Math.Max((int)info.srWindow.Bottom, (int)info.dwCursorPosition.Y));
        int top = Math.Max(0, (int)info.srWindow.Top);
        if (maxLines > 0 && (bottom - top + 1) > maxLines) {
            top = bottom - maxLines + 1;
        }
        int width = Math.Max(1, (int)info.dwSize.X);
        StringBuilder sb = new StringBuilder();
        for (int y = top; y <= bottom; y++) {
            StringBuilder row = new StringBuilder(width);
            COORD coord = new COORD { X = 0, Y = (short)y };
            uint read = 0;
            if (ReadConsoleOutputCharacterW(handle, row, (uint)width, coord, out read)) {
                string line = row.ToString(0, (int)read).TrimEnd();
                if (line.Length > 0) sb.AppendLine(line);
            }
        }
        CloseHandle(handle);
        FreeConsole();
        return sb.ToString();
    }
}
"@

$text = [ConsoleScreenReader]::Capture([uint32]$ProcessId, $MaxLines)
if ($null -eq $text) {
    Write-Error ('CONOUT$ capture failed stage=' + [ConsoleScreenReader]::LastStage + ' err=' + [ConsoleScreenReader]::LastError)
    exit 1
}
Write-Output $text
exit 0
